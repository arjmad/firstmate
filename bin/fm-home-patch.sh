#!/usr/bin/env bash
# fm-home-patch.sh - carry a ship's home-file half as one reviewed diff and
# apply it once the ship's work lands (audit a1-61).
#
# Usage:
#   fm-home-patch.sh add <task-id> <home-path> <edited-copy>
#   fm-home-patch.sh show <task-id> [--record]
#   fm-home-patch.sh apply <task-id> [--digest <digest> | --shown]
#   fm-home-patch.sh -h | --help
#
# A worker never edits its home's data/ or config/. When its change also needs
# one of those files changed, it writes the exact change to
# data/<task-id>/home-patch.md instead, and the landing step shows that diff
# and applies it, so the helm reviews one diff rather than re-deriving it.
#
# The file. Any Markdown prose, plus one or more fenced blocks whose opening
# fence is a column-0 run of three or more backticks or tildes followed by
# `diff`, closed by the same fence at column 0. Their contents, in order, are
# one unified diff whose paths are relative to the home, as `a/data/x` and
# `b/data/x`. A diff line never starts at column 0 with a fence, because every
# content line carries a leading space, `+` or `-`, so a fence inside the
# edited text cannot close the block early. An unclosed block is refused.
#
# add edits nothing in the home: it diffs the live <home-path> against
# <edited-copy>, a scratch copy the worker edited, and appends that diff as one
# block under a `diff --git` header, so emptying a file or filling an empty one
# stays a content edit. A block add wrote earlier for the same file is
# replaced, so a revised edit is one more add. When the patch is already
# applied (a task's later PR), add keeps it as data/<task-id>/home-patch.<digest>.md
# and starts a new patch, which needs its own review. It creates the file with a
# heading when absent, and it publishes the result only when show would not
# refuse it, then prints show's output. A symlink at the task directory or the
# patch file is refused. Run it once per file, against the live file, so each
# block's context is what the home holds now.
#
# What a patch may change. Only an existing regular file under the home's
# data/ or config/, reached through no symlink, and only its content: a path
# under state/, an absolute path, a `..` or `.` component, a quoted path, a
# binary hunk, and any create, delete, rename, copy or mode change are refused
# before anything is applied. Paths that carry authority are refused too:
# data/captain*.md (only the captain's own word writes his rulings), the
# project, secondmate and backlog records their own tools write, and config
# files naming an account, a permission, the launch environment, a merge
# posture or autoland, a forge host, a secret, token or credential, or the
# home's backlog backend (config/tasks-axi-backend). That
# list is defense in depth; the helm's review of the shown diff is the gate.
#
# show prints the patch's paths, its digest (the git blob id of its diff), the
# diff, and one verdict line:
#   home-patch: <id>: applies cleanly        (exit 0)
#   home-patch: <id>: already applied        (exit 3)
#   home-patch: <id>: none                   (exit 4; nothing else printed)
#   home-patch: <id>: refused: <why>         (exit 1)
#   home-patch: <id>: does not apply: <why>  (exit 1)
# show --record, for a caller whose output the helm reads before the merge,
# also writes data/<id>/home-patch.shown with the digest of a patch that
# applies cleanly. apply runs the same checks. With --digest it also refuses a
# patch whose digest is not the one given, so a caller applies exactly the diff
# it showed; --shown takes that digest from home-patch.shown and refuses when
# none was recorded, so a later step applies only what the helm saw.
# A patch that applies is applied by `git apply` to a staging copy of its files,
# so no home file changes unless every hunk applies. Each patched file is then
# built beside its target with the target's mode and published by rename, so
# no file is ever half written; a file that cannot be built (a read-only one)
# or that changed while the patch was applied changes nothing, and a failed
# rename restores the files already published.
# data/<id>/home-patch.applied records the applied digest; apply then prints
# `home-patch: <id>: applied to <paths>` and exits 0. An already applied patch,
# by that record or because its reverse diff applies, is a silent exit 3, so a
# re-run, a task's second PR and teardown after a merge-time apply are no-ops.
# A refused or drifted patch changes nothing, keeps the file, prints one
# `actionable:` line on stderr and exits 1. No patch is a silent exit 4. A usage
# error exits 2.
#
# The diff is read with the home as the root whether or not the home is a git
# checkout: GIT_CEILING_DIRECTORIES stops git from finding a repository above
# the home, so a home nested in another checkout is still its own root.
#
# Who runs it. bin/fm-pr-merge.sh prints show's output as note: lines before
# the forge merge (with --record under attended authority) and, after an
# attended merge is confirmed, runs apply with the digest it showed; under
# away or branch authority it leaves the patch pending, because nobody
# reviewed it. bin/fm-teardown.sh runs apply --shown for a patch still pending
# for a ship whose merge was recorded, when no away record exists and the main
# session is the actor, and files a noticed row for a patch it leaves
# unapplied. Neither caller's exit changes with it.
#
# Environment: FM_HOME selects the home (patch paths are relative to it);
# FM_DATA_OVERRIDE moves only where data/<task-id>/home-patch.md is read.
set -u

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

CMD=${1:-}
EXPECT_DIGEST=
SHOW_RECORD=false
USE_SHOWN=false
case "$CMD" in
  add) [ "$#" -eq 4 ] || { usage >&2; exit 2; } ;;
  show)
    if [ "$#" -eq 3 ] && [ "$3" = --record ]; then
      SHOW_RECORD=true
    elif [ "$#" -ne 2 ]; then
      usage >&2
      exit 2
    fi
    ;;
  apply)
    if [ "$#" -eq 4 ] && [ "$3" = --digest ] && [ -n "$4" ]; then
      EXPECT_DIGEST=$4
    elif [ "$#" -eq 3 ] && [ "$3" = --shown ]; then
      USE_SHOWN=true
    elif [ "$#" -ne 2 ]; then
      usage >&2
      exit 2
    fi
    ;;
  *) usage >&2; exit 2 ;;
esac
ID=$2
case "$ID" in
  ''|*[!A-Za-z0-9._-]*|.*) echo "error: invalid task id: $ID" >&2; exit 2 ;;
esac
HOME_ROOT=$(cd -P -- "$FM_HOME" 2>/dev/null && pwd -P) || {
  echo "error: home $FM_HOME is not a readable directory" >&2
  exit 2
}
PATCH="$DATA/$ID/home-patch.md"
APPLIED="$DATA/$ID/home-patch.applied"
SHOWN="$DATA/$ID/home-patch.shown"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-home-patch.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
DIFF="$WORK/patch.diff"

# git apply rooted at <dir>, finding no repository above it (see the header).
git_apply_in() {  # <dir> <git apply args...>
  local dir=$1
  shift
  (
    cd "$dir" || exit 1
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX
    GIT_CEILING_DIRECTORIES=$(dirname "$dir") git apply "$@"
  )
}

# Why <rel> may not be patched, on stdout; nothing when it may.
path_refusal() {  # <rel>
  local rel=$1 dir
  case "$rel" in
    '"'*) echo "a quoted path is not accepted: $rel"; return ;;
    /*) echo "an absolute path is outside the home: $rel"; return ;;
    data/captain*.md) echo "$rel holds the captain's own rulings"; return ;;
    data/projects.md|data/secondmates.md|data/backlog.md|config/*account*|config/*permission*|config/launch-env*|\
    config/*yolo*|config/*posture*|config/*autoland*|config/auto-land*|config/*hosts*|\
    config/*secret*|config/*token*|config/*credential*|config/tasks-axi-backend)
      echo "$rel carries authority only the captain's word or its own tool changes"
      return
      ;;
    data/?*|config/?*) ;;
    *) echo "$rel is not under data/ or config/"; return ;;
  esac
  case "/$rel/" in
    */../*|*/./*|*//*) echo "$rel has a . or .. component"; return ;;
  esac
  dir=$rel
  while [ "$dir" != "${dir%/*}" ]; do
    dir=${dir%/*}
    if [ -L "$HOME_ROOT/$dir" ]; then
      echo "$rel is reached through the symlink $dir"
      return
    fi
  done
  if [ -L "$HOME_ROOT/$rel" ] || [ ! -f "$HOME_ROOT/$rel" ]; then
    echo "$rel is not an existing regular file in the home"
  fi
}

# Writes the diff blocks of <file> to $DIFF. Fails on an unclosed block.
extract_diff() {  # <file>
  awk '
    fence == "" && /^(```+|~~~+)diff[ \t]*$/ {
      fence = $0; sub(/diff[ \t]*$/, "", fence); next
    }
    fence != "" {
      line = $0; sub(/[ \t]+$/, "", line)
      if (line == fence) { fence = ""; next }
      print; next
    }
    END { if (fence != "") exit 3 }
  ' "$1" >"$DIFF"
}

PATHS=
REL_PATHS=()
DIGEST=
VERDICT=
VERDICT_RC=
# Sets VERDICT, VERDICT_RC, PATHS, REL_PATHS and DIGEST for <file> (see the
# header's codes).
judge() {  # <file>
  local file=$1 rc=0 numstat summary added deleted rel why recorded
  PATHS=''
  DIGEST=''
  REL_PATHS=()
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    VERDICT=none VERDICT_RC=4
    return
  fi
  if [ -L "$file" ] || [ ! -f "$file" ]; then
    VERDICT="refused: $file is not a regular file" VERDICT_RC=1
    return
  fi
  extract_diff "$file" || rc=$?
  if [ "$rc" -ne 0 ]; then
    VERDICT="refused: a diff block in $file is never closed" VERDICT_RC=1
    return
  fi
  if ! grep -q . "$DIFF"; then
    VERDICT="refused: $file holds no \`\`\`diff block" VERDICT_RC=1
    return
  fi
  DIGEST=$(git hash-object "$DIFF") || DIGEST=
  if ! numstat=$(git_apply_in "$HOME_ROOT" --numstat "$DIFF" 2>&1); then
    VERDICT="refused: the diff does not parse: $(printf '%s' "$numstat" | head -n 1)" VERDICT_RC=1
    return
  fi
  summary=$(git_apply_in "$HOME_ROOT" --summary "$DIFF" 2>&1) || summary="unreadable summary"
  if [ -n "$summary" ]; then
    VERDICT="refused: it creates, deletes, renames or changes a mode: $(printf '%s' "$summary" | head -n 1 | sed 's/^ *//')" VERDICT_RC=1
    return
  fi
  while IFS="$(printf '\t')" read -r added deleted rel; do
    [ -n "$rel" ] || continue
    if [ "$added" = - ] || [ "$deleted" = - ]; then
      VERDICT="refused: $rel is a binary hunk" VERDICT_RC=1
      return
    fi
    why=$(path_refusal "$rel")
    if [ -n "$why" ]; then
      VERDICT="refused: $why" VERDICT_RC=1
      return
    fi
    REL_PATHS+=("$rel")
    PATHS="${PATHS:+$PATHS, }$rel"
  done <<EOF
$numstat
EOF
  recorded=$(sed -n 's/^digest=//p' "$APPLIED" 2>/dev/null | head -n 1)
  if [ -n "$DIGEST" ] && [ "$recorded" = "$DIGEST" ]; then
    VERDICT="already applied" VERDICT_RC=3
    return
  fi
  if why=$(git_apply_in "$HOME_ROOT" --check "$DIFF" 2>&1); then
    VERDICT="applies cleanly" VERDICT_RC=0
    return
  fi
  if git_apply_in "$HOME_ROOT" --check -R "$DIFF" >/dev/null 2>&1; then
    VERDICT="already applied" VERDICT_RC=3
    return
  fi
  VERDICT="does not apply: $(printf '%s' "$why" | grep -m 1 . | sed 's/^error: //')" VERDICT_RC=1
}

record_digest() {  # <record-file> <stamp-key>
  local tmp="$1.tmp.$$"
  [ -n "$DIGEST" ] || return 1
  printf '%s=%s\ndigest=%s\n' "$2" "$(date +%s)" "$DIGEST" >"$tmp" && mv -f -- "$tmp" "$1"
}

record_applied() {
  record_digest "$APPLIED" applied_at
}

print_judged() {
  [ -z "$PATHS" ] || printf 'home-patch: %s: data/%s/home-patch.md changes %s\n' "$ID" "$ID" "$PATHS"
  [ -z "$DIGEST" ] || printf 'home-patch: %s: digest %s\n' "$ID" "$DIGEST"
  [ ! -s "$DIFF" ] || cat "$DIFF"
  printf 'home-patch: %s: %s\n' "$ID" "$VERDICT"
}

do_show() {
  judge "$PATCH"
  if [ "$VERDICT_RC" -eq 4 ]; then
    printf 'home-patch: %s: none\n' "$ID"
    exit 4
  fi
  print_judged
  if [ "$SHOW_RECORD" = true ] && [ "$VERDICT_RC" -eq 0 ] && [ ! -L "$DATA/$ID" ]; then
    record_digest "$SHOWN" shown_at \
      || printf 'warning: could not record the shown digest in %s\n' "$SHOWN" >&2
  fi
  exit "$VERDICT_RC"
}

not_applied() {  # <why>
  local changed='nothing changed'
  case "$1" in *'could not restore'*) changed='some files changed, as it says' ;; esac
  printf 'actionable: home patch data/%s/home-patch.md was not applied (%s); %s - fix it or apply the change by hand, then run bin/fm-home-patch.sh show %s\n' \
    "$ID" "$1" "$changed" "$ID" >&2
  exit 1
}

# Writes <content> to a new file beside <rel> that carries <rel>'s own mode
# (cp -p), and prints its path. Nothing is left behind when it fails.
prepare_beside() {  # <rel> <content-file>
  local tmp="$HOME_ROOT/$1.fm-home-patch.$$"
  if { cp -p -- "$HOME_ROOT/$1" "$tmp" && cat -- "$2" >"$tmp"; } 2>/dev/null; then
    printf '%s\n' "$tmp"
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

# Applies $DIFF to a staging copy of its files, then builds each patched file
# beside its target with the target's mode and publishes it by rename, so no
# home file is ever half written. A file that cannot be prepared changes
# nothing; a rename that fails puts back every file already published, trying
# each one, and names any it could not restore.
apply_staged() {
  local stage="$WORK/stage" orig="$WORK/orig" rel out tmp i failed=''
  local tmps=() published=()
  for rel in "${REL_PATHS[@]}"; do
    mkdir -p -- "$stage/$(dirname "$rel")" "$orig/$(dirname "$rel")" \
      && cp -- "$HOME_ROOT/$rel" "$stage/$rel" && cp -- "$HOME_ROOT/$rel" "$orig/$rel" || return 1
  done
  if ! out=$(git_apply_in "$stage" "$DIFF" 2>&1); then
    printf '%s\n' "$out" | grep -m 1 . | sed 's/^error: //'
    return 1
  fi
  for rel in "${REL_PATHS[@]}"; do
    if ! tmp=$(prepare_beside "$rel" "$stage/$rel"); then
      rm -f -- "${tmps[@]+"${tmps[@]}"}"
      echo "could not prepare the new $rel beside it"
      return 1
    fi
    tmps+=("$tmp")
  done
  for i in "${!REL_PATHS[@]}"; do
    rel=${REL_PATHS[$i]}
    # A write another session made since the copy above would be lost.
    if cmp -s -- "$orig/$rel" "$HOME_ROOT/$rel" && mv -f -- "${tmps[$i]}" "$HOME_ROOT/$rel" 2>/dev/null; then
      published+=("$rel")
      continue
    fi
    rm -f -- "${tmps[@]+"${tmps[@]}"}"
    for rel in "${published[@]+"${published[@]}"}"; do
      if ! tmp=$(prepare_beside "$rel" "$orig/$rel") || ! mv -f -- "$tmp" "$HOME_ROOT/$rel" 2>/dev/null; then
        [ -z "${tmp:-}" ] || rm -f -- "$tmp"
        failed="${failed:+$failed, }$rel"
      fi
    done
    if [ -n "$failed" ]; then
      echo "could not publish ${REL_PATHS[$i]} (it may have changed while applying), and could not restore $failed, which now hold the patched text"
    else
      echo "could not publish ${REL_PATHS[$i]} (it may have changed while applying); every file published before it was restored"
    fi
    return 1
  done
}

do_apply() {
  local why
  judge "$PATCH"
  case "$VERDICT_RC" in
    4) exit 4 ;;
    1) not_applied "$VERDICT" ;;
  esac
  if [ "$USE_SHOWN" = true ]; then
    EXPECT_DIGEST=$(sed -n 's/^digest=//p' "$SHOWN" 2>/dev/null | head -n 1)
    [ -n "$EXPECT_DIGEST" ] || not_applied "no attended landing step showed it to the helm"
  fi
  if [ -n "$EXPECT_DIGEST" ] && [ "$DIGEST" != "$EXPECT_DIGEST" ]; then
    not_applied "it changed after it was shown: digest $DIGEST, shown $EXPECT_DIGEST"
  fi
  if [ "$VERDICT_RC" -eq 3 ]; then
    # A patch found applied by its reverse diff gets its record now.
    [ -f "$APPLIED" ] || record_applied || true
    exit 3
  fi
  why=$(apply_staged) || not_applied "${why:-git apply failed}"
  record_applied || printf 'warning: applied the home patch for %s but could not write %s\n' "$ID" "$APPLIED" >&2
  printf 'home-patch: %s: applied to %s\n' "$ID" "$PATHS"
  exit 0
}

do_add() {
  local rel=$3 edited=$4 why rc=0 candidate="$WORK/candidate.md" kept
  why=$(path_refusal "$rel")
  if [ -n "$why" ]; then
    echo "error: $why" >&2
    exit 2
  fi
  [ -f "$edited" ] || { echo "error: edited copy $edited is not a file" >&2; exit 2; }
  if [ -L "$DATA/$ID" ] || [ -L "$PATCH" ]; then
    echo "error: data/$ID or its home-patch.md is a symlink" >&2
    exit 2
  fi
  diff -u --label "a/$rel" --label "b/$rel" "$HOME_ROOT/$rel" "$edited" >"$WORK/add.diff" || rc=$?
  case "$rc" in
    0) echo "error: $edited does not differ from the home's $rel" >&2; exit 2 ;;
    1) ;;
    *) echo "error: could not diff $rel against $edited" >&2; exit 1 ;;
  esac
  # git apply skips a "Binary files differ" block silently, so add takes only
  # a text edit.
  if ! grep -q '^@@ ' "$WORK/add.diff"; then
    echo "error: $rel or $edited is not text, so add records no change" >&2
    exit 2
  fi
  judge "$PATCH"
  if [ "$VERDICT_RC" -eq 3 ]; then
    # The patch is in the home already, so this change starts a new one.
    kept="$DATA/$ID/home-patch.$(printf '%.12s' "$DIGEST").md"
    if [ -e "$kept" ] || ! mv -- "$PATCH" "$kept"; then
      echo "error: could not keep the applied patch as $kept, so nothing was written" >&2
      exit 1
    fi
    echo "home-patch: $ID: the applied patch is kept as data/$ID/${kept##*/}; this change starts a new one"
  fi
  if [ -e "$PATCH" ]; then
    # Drop the block add wrote earlier for this file; the new one replaces it.
    awk -v head="diff --git a/$rel b/$rel" '
      opened { opened = 0; if ($0 == head) { drop = 1; next }; print "```diff" }
      drop { if ($0 == "```") drop = 0; next }
      $0 == "```diff" { opened = 1; next }
      { print }
      END { if (opened) print "```diff" }
    ' "$PATCH" >"$candidate" || exit 1
  else
    printf '# Home patch for %s\n\nbin/fm-home-patch.sh applies this after the work lands.\n' "$ID" >"$candidate" || exit 1
  fi
  { printf '\n```diff\ndiff --git a/%s b/%s\n' "$rel" "$rel"; cat "$WORK/add.diff"; printf '```\n'; } >>"$candidate" || exit 1
  judge "$candidate"
  if [ "$VERDICT_RC" -eq 1 ]; then
    echo "error: the patch with this block would be refused, so nothing was written: $VERDICT" >&2
    exit 1
  fi
  mkdir -p -- "$DATA/$ID" && cp -- "$candidate" "$PATCH.tmp.$$" && mv -f -- "$PATCH.tmp.$$" "$PATCH" || exit 1
  print_judged
  exit "$VERDICT_RC"
}

case "$CMD" in
  add) do_add "$@" ;;
  show) do_show ;;
  apply) do_apply ;;
esac
