#!/usr/bin/env bash
# Behavior tests for bin/fm-procevent.sh retire-quiet-boards and the reconcile
# cadence that runs it: a Lavish board firstmate owns or adopted is retired
# after a quiet period with no round, or once an adopted board's backlog rows
# have all closed, while a worker-owned board and a board its task hosts again
# are kept, and a retired board's unread rounds stay captured.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-procevent-board-retire)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/lavish-state"
mkdir -p "$LAVISH_AXI_STATE_DIR"
unset FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE TASKS_AXI_FILE TASKS_AXI_BACKEND
unset FM_PROCEVENT_BOARD_QUIET_SECONDS FM_PROCEVENT_BOARD_SWEEP_SECONDS

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

DAY=86400
NOW=$(date +%s)
OLD=$((NOW - 15 * DAY))
RECENT=$((NOW - 2 * DAY))

# A listener that never returns on its own: a board this suite keeps registered
# may be launched by reconcile, and the home is reaped on exit.
BLOCKER="$TMP_ROOT/blocker.sh"
cat > "$BLOCKER" <<'SH'
#!/usr/bin/env bash
while [ ! -e "$1" ]; do
  [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ] || exit 75
  sleep 0.05
done
SH
chmod +x "$BLOCKER"

new_home() {  # <name> -> home path
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/state/procevent" "$home/state/procevent-inbox" "$home/config"
  chmod 700 "$home/state" "$home/state/procevent" "$home/state/procevent-inbox"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_test_track_procevent_home "$home"
  printf '%s\n' "$home"
}

pe() { FM_HOME="$1" "$ROOT/bin/fm-procevent.sh" "${@:2}"; }

axi() {  # <home> <tasks-axi args...>
  local home=$1
  shift
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" "$@" >/dev/null 2>&1 \
    || fail "tasks-axi $* failed in $home"
}

# Persisted registration fixtures in the record format bin/fm-procevent-lib.sh
# publishes; <extra> carries the owner line of a worker-owned or adopted board.
board() {  # <home> <source-id> <published-epoch> [extra-line]
  local home=$1 id=$2 at=$3 extra=${4-} rec="$1/state/procevent/$2.source"
  {
    printf 'adapter=lavish\n'
    [ -z "$extra" ] || printf '%s\n' "$extra"
    printf 'argc=2\nargv:\n%s\n%s\n' "$BLOCKER" "$home/never-$id"
  } > "$rec"
  chmod 600 "$rec"
  fm_touch_epoch "$at" "$rec"
}

# One captured round of a board, acknowledged unless asked otherwise.
round() {  # <home> <source-id> <sequence> <epoch> <silent|said> [unread]
  local result="$1/state/procevent-inbox/$2.$3.result"
  case "$5" in
    silent) printf 'session:\n  file: /a.html\n  status: browser_disconnected\n' > "$result" ;;
    said) printf 'session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n  "","ship it","","message",""\n' > "$result" ;;
  esac
  fm_touch_epoch "$4" "$result"
  [ "${6-}" = unread ] || : > "${result%.result}.handled"
}

registered() { [ -f "$1/state/procevent/$2.source" ]; }

# The shipped .tasks.toml names no archive (upstream #8949), so the key is
# added under [markdown] when absent and replaced when present.
archive_at() {  # <home> <archive path relative to the home>
  awk -v line="archive = \"$2\"" '
    /^archive = / { next }
    { print }
    /^\[markdown\]$/ { print line }
  ' "$1/.tasks.toml" > "$1/tasks.toml.new" || fail "cannot point the archive at $2"
  grep -qxF "archive = \"$2\"" "$1/tasks.toml.new" || fail "cannot point the archive at $2"
  mv "$1/tasks.toml.new" "$1/.tasks.toml" || fail "cannot point the archive at $2"
}

test_quiet_rule_and_kept_boards() {
  local home out rc
  home=$(new_home quiet)
  board "$home" lavish-quiet "$OLD"
  board "$home" lavish-fresh "$RECENT"
  board "$home" lavish-answered "$OLD"
  round "$home" lavish-answered 1 "$RECENT" said
  board "$home" lavish-only-silent "$OLD"
  round "$home" lavish-only-silent 1 "$RECENT" silent
  board "$home" lavish-unread "$OLD"
  round "$home" lavish-unread 1 "$OLD" said unread
  board "$home" lavish-worker "$OLD" 'kind=task-owned
owner_task=worker-a'
  board "$home" lavish-rehosted "$OLD" 'adopted_from=scout-live'
  printf 'window=x\n' > "$home/state/scout-live.meta"
  board "$home" lavish-relaunching "$OLD" 'adopted_from=scout-relaunching'
  printf 'working [at=1]: relaunched\n' > "$home/state/scout-relaunching.status"
  board "$home" lavish-rebuilt "$OLD"
  mkdir -p "$home/state/decision-bindings"
  printf 'schema=fm-decision-binding.v1\norigin=(any)\n' > "$home/state/decision-bindings/lavish-rebuilt.origin"
  fm_touch_epoch "$RECENT" "$home/state/decision-bindings/lavish-rebuilt.origin"

  out=$(pe "$home" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"

  registered "$home" lavish-quiet && fail "a board quiet for 15 days stayed registered"
  assert_contains "$out" "board-retired: lavish-quiet reason=quiet quiet_days=15" "the quiet board's retirement line"
  registered "$home" lavish-only-silent && fail "a board whose only recent round was silent stayed registered"
  assert_contains "$out" "board-retired: lavish-only-silent reason=quiet" "a silent round does not count as a round"
  registered "$home" lavish-fresh || fail "a board published two days ago was retired"
  registered "$home" lavish-answered || fail "a board answered two days ago was retired"
  registered "$home" lavish-unread && fail "a board whose only round is an unread one 15 days old stayed registered"
  [ -f "$home/state/procevent-inbox/lavish-unread.1.result" ] && [ ! -e "$home/state/procevent-inbox/lavish-unread.1.handled" ] \
    || fail "retiring a board touched its unread round"
  registered "$home" lavish-worker || fail "a worker-owned board was retired"
  registered "$home" lavish-rehosted || fail "an adopted board whose task is live again was retired"
  registered "$home" lavish-relaunching || fail "an adopted board whose task is being relaunched was retired"
  registered "$home" lavish-rebuilt || fail "a board whose binding was written again two days ago was retired"
  assert_grep "board-retired: lavish-quiet reason=quiet" "$home/state/procevent/board-retirements.log" "the durable retirement log"
  [ "$(printf '%s\n' "$out" | grep -c '^board-retired: ')" = 3 ] || fail "expected exactly three retirements, got: $out"

  FM_PROCEVENT_BOARD_QUIET_SECONDS=$DAY pe "$home" retire-quiet-boards >/dev/null \
    || fail "a one-day quiet setting failed"
  registered "$home" lavish-fresh && fail "the quiet period setting was not honored"
  rc=0
  FM_PROCEVENT_BOARD_QUIET_SECONDS=2w pe "$home" retire-quiet-boards >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "an unusable quiet setting"
  pass "quiet boards retire keeping their unread rounds, and hosted, rebuilt, answered, or worker-owned boards stay"
}

test_adopted_board_retires_when_its_rows_close() {
  local home out
  home=$(new_home adopted)
  board "$home" lavish-closed "$RECENT" 'adopted_from=scout-a'
  axi "$home" add call-a1 "first call" --body "Captain hold board: http://x/1

Board handed over from scout-a at 2026-11-01T00:00:00Z."
  axi "$home" add call-a2 "second call" --body "Board handed over from scout-a at 2026-11-01T00:00:00Z."
  board "$home" lavish-open "$RECENT" 'adopted_from=scout-b'
  axi "$home" add call-b1 "open call" --body "Board handed over from scout-b at 2026-11-01T00:00:00Z."
  board "$home" lavish-prefix "$RECENT" 'adopted_from=scout'
  board "$home" lavish-unlinked "$RECENT" 'adopted_from=scout-c'
  board "$home" lavish-long "$RECENT" 'adopted_from=scout-d'
  axi "$home" add call-d1 "closed call" --body "Board handed over from scout-d at 2026-11-01T00:00:00Z."
  axi "$home" "done" call-d1
  axi "$home" add call-d2 "long open call" --body "$(printf 'context %.0s' $(seq 1 120))
Board handed over from scout-d at 2026-11-01T00:00:00Z."

  out=$(pe "$home" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-closed || fail "an adopted board with open rows was retired"

  axi "$home" "done" call-a1
  out=$(pe "$home" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-closed || fail "an adopted board was retired while one of its rows is open"

  axi "$home" "done" call-a2
  out=$(pe "$home" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-closed && fail "an adopted board whose rows all closed stayed registered"
  assert_contains "$out" "board-retired: lavish-closed reason=row-closed quiet_days=2 adopted_from=scout-a" "the row-closed retirement line"
  registered "$home" lavish-open || fail "an adopted board with an open row was retired"
  registered "$home" lavish-prefix || fail "a task id that prefixes another task's id matched its rows"
  registered "$home" lavish-unlinked || fail "an adopted board with no linked row was retired before its quiet period"
  registered "$home" lavish-long || fail "an open row whose long body hides its handover line from list was missed"
  pass "an adopted board retires once every backlog row carrying it has closed"
}

# Done retention moves a closed row out of the backlog into the configured
# archive, so a carrying row the sweep must see can live there alone.
test_adopted_board_retires_when_its_rows_are_archived() {
  local home out unreadable
  home=$(new_home archived)
  board "$home" lavish-archived "$RECENT" 'adopted_from=scout-e'
  axi "$home" add call-e1 "archived call" --body "Board handed over from scout-e at 2026-11-01T00:00:00Z."
  board "$home" lavish-half "$RECENT" 'adopted_from=scout-f'
  axi "$home" add call-f1 "archived half" --body "Board handed over from scout-f at 2026-11-01T00:00:00Z."
  axi "$home" add call-f2 "open half" --body "Board handed over from scout-f at 2026-11-01T00:00:00Z."
  board "$home" lavish-nowhere "$RECENT" 'adopted_from=scout-g'
  axi "$home" "done" call-e1 --keep 0
  axi "$home" "done" call-f1 --keep 0
  assert_grep "Board handed over from scout-e at" "$home/data/done-archive.md" "the archived carrying row"
  assert_no_grep "scout-e" "$home/data/backlog.md" "the live backlog after retention"

  # A closed live row beside an archive that cannot be read is not the whole
  # picture. A directory where the archive should be is unreadable even to root.
  unreadable=$(new_home archive-unreadable)
  board "$unreadable" lavish-archived "$RECENT" 'adopted_from=scout-e'
  axi "$unreadable" add call-e2 "live closed call" --body "Board handed over from scout-e at 2026-11-01T00:00:00Z."
  axi "$unreadable" "done" call-e2
  mkdir "$unreadable/data/done-archive.md"

  out=$(pe "$home" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-archived && fail "an adopted board whose only carrying row is archived stayed registered"
  assert_contains "$out" "board-retired: lavish-archived reason=row-closed quiet_days=2 adopted_from=scout-e" "the archived row's retirement line"
  registered "$home" lavish-half || fail "an adopted board with an archived row and an open live row was retired"
  registered "$home" lavish-nowhere || fail "an adopted board with no carrying row in the backlog or archive was retired early"

  out=$(pe "$unreadable" retire-quiet-boards) || fail "retire-quiet-boards failed with an unreadable archive: $out"
  registered "$unreadable" lavish-archived || fail "an unreadable archive retired an adopted board early"
  rmdir "$unreadable/data/done-archive.md"
  # An archive whose directory cannot be searched cannot be told absent: a
  # regular file as its parent blocks even root, and a mode-000 one blocks others.
  : > "$unreadable/data/plain"
  archive_at "$unreadable" data/plain/done-archive.md
  out=$(pe "$unreadable" retire-quiet-boards) || fail "retire-quiet-boards failed with a file as the archive's parent: $out"
  registered "$unreadable" lavish-archived || fail "an archive under a regular file retired an adopted board early"
  mkdir "$unreadable/data/locked"
  cp "$home/data/done-archive.md" "$unreadable/data/locked/done-archive.md"
  archive_at "$unreadable" data/locked/done-archive.md
  chmod 000 "$unreadable/data/locked"
  if [ -x "$unreadable/data/locked" ]; then
    echo "skip: a mode-000 archive directory is still searchable here (root)"
  else
    out=$(pe "$unreadable" retire-quiet-boards) || fail "retire-quiet-boards failed with an unsearchable archive directory: $out"
    registered "$unreadable" lavish-archived || fail "an archive in an unsearchable directory retired an adopted board early"
  fi
  chmod 700 "$unreadable/data/locked"
  fm_test_tasks_toml "$unreadable/.tasks.toml"
  cp "$home/data/done-archive.md" "$unreadable/data/done-archive.md"
  out=$(pe "$unreadable" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"
  assert_contains "$out" "board-retired: lavish-archived reason=row-closed" "the same board once its archive reads"

  # An archive configured into a directory retention has not created yet is
  # absent, so the closed live row alone retires the board.
  board "$unreadable" lavish-archived "$RECENT" 'adopted_from=scout-e'
  archive_at "$unreadable" data/later/done-archive.md
  out=$(pe "$unreadable" retire-quiet-boards) || fail "retire-quiet-boards failed with a missing archive directory: $out"
  assert_contains "$out" "board-retired: lavish-archived reason=row-closed" "a board whose archive directory does not exist yet"
  pass "an adopted board retires once its carrying rows are closed in the backlog or the archive"
}

# A tasks-axi on PATH that logs each call to $AXI_LOG and runs the real one.
# $AXI_BREAK spoils what `list --json` returns, the way a failed, cut or
# partial read would.
bulk_read_shim() {  # <home>
  mkdir -p "$1/shim"
  cat > "$1/shim/tasks-axi" <<SH
#!/usr/bin/env bash
real='$(command -v tasks-axi)'
SH
  cat >> "$1/shim/tasks-axi" <<'SH'
printf '%s\n' "$*" >> "$AXI_LOG"
case "${AXI_BREAK:-}:$1:$*" in :*) exec "$real" "$@" ;; *:list:*--json*) ;; *) exec "$real" "$@" ;; esac
out=$("$real" "$@") || exit
case "$AXI_BREAK" in
  error) printf '%s\n' "$out"; exit 1 ;;
  empty) exit 0 ;;
  cut) printf '%s' "${out:0:$((${#out} - 40))}" ;;
  *)
    printf '%s\n' "$out" | node -e '
      const doc = JSON.parse(require("node:fs").readFileSync(0, "utf8")), how = process.argv[1];
      const last = doc.tasks[doc.tasks.length - 1];
      if (how === "short") doc.tasks.pop();
      else if (how === "capped") doc.total += 1;
      else if (how === "no-count") delete doc.count;
      else if (how === "body-object") last.body = {};
      else delete last[how.slice(3)];
      process.stdout.write(JSON.stringify(doc));' "$AXI_BREAK"
    ;;
esac
SH
  chmod +x "$1/shim/tasks-axi"
}

# Retire through the shim, leaving the calls it saw in <home>/axi.log.
bulk_retire() {  # <home> [what the read breaks]
  : > "$1/axi.log"
  AXI_LOG="$1/axi.log" AXI_BREAK="${2-}" PATH="$1/shim:$PATH" pe "$1" retire-quiet-boards
}

# A backlog written whole, so its size costs one file write: each carrying row
# plus <filler> closed rows that carry nothing, half of them with no body.
bulk_backlog() {  # <home> <filler> <x| > <id> <body> [<x| > <id> <body>]...
  local home=$1 filler=$2 open='' closed='' row i
  shift 2
  while [ "$#" -gt 0 ]; do
    row="- [$1] $2 - carrying row"$'\n'"$(printf '%s\n' "$3" | sed 's/^/  /')"$'\n'
    if [ "$1" = x ]; then closed+=$row; else open+=$row; fi
    shift 3
  done
  for ((i = 0; i < filler; i++)); do
    closed+="- [x] filler-$i - filler row"$'\n'
    [ $((i % 2)) -eq 0 ] || closed+="  A note."$'\n'
  done
  printf '## In flight\n\n## Queued\n%s\n## Done\n%s' "$open" "$closed" > "$home/data/backlog.md"
}

handed() { printf 'Board handed over from %s at 2026-11-01T00:00:00Z.' "$1"; }

# On Heimdall one lookup per row was over 1,000 calls and held the watcher past
# its heartbeat, so the number of backlog calls must not follow the row count.
test_handover_read_costs_the_same_at_any_backlog_size() {
  local home out filler few=
  home=$(new_home bulk-size)
  bulk_read_shim "$home"
  for filler in 3 60; do
    board "$home" lavish-size "$RECENT" 'adopted_from=scout-size'
    bulk_backlog "$home" "$filler" x call-size "$(handed scout-size)"
    out=$(bulk_retire "$home") || fail "retire-quiet-boards failed over $filler filler rows: $out"
    registered "$home" lavish-size && fail "a board whose row is closed stayed registered over $filler filler rows"
    [ -n "$few" ] || few=$(wc -l < "$home/axi.log")
  done
  [ "$few" -gt 0 ] || fail "the shim saw no backlog call"
  [ "$(wc -l < "$home/axi.log")" -eq "$few" ] \
    || fail "the backlog calls grew with the rows: $few over 3 filler rows, $(wc -l < "$home/axi.log") over 60"
  pass "the handover read makes the same number of backlog calls at any backlog size"
}

# The bulk read must retire exactly the boards a row-by-row `show --full` read
# would. Only the set of state and origin pairs matters: no caller reads order.
test_handover_read_matches_a_row_by_row_read() {
  local home out long id state origin pairs origins want got
  home=$(new_home bulk-parity)
  bulk_read_shim "$home"
  long=$(printf 'context "quoted" \\n back\\slash %.0s' $(seq 1 60))
  bulk_backlog "$home" 4 \
    x closed-1 "Captain hold board: http://x/1"$'\n\n'"$(handed scout-closed)" \
    x closed-2 "$(handed scout-closed)" \
    x mixed-1 "$(handed scout-mixed)" \
    ' ' mixed-2 "$(handed scout-mixed)" \
    x many "$(handed scout-line-a) $(handed scout-line-b)"$'\n'"$(handed scout-other)" \
    x long-closed "$long"$'\n'"$(handed scout-long-closed)" \
    x long-mixed-1 "$(handed scout-long-mixed)" \
    ' ' long-mixed-2 "$long"$'\n'"$(handed scout-long-mixed)" \
    x cut-line "Board handed over from scout-cut-line"$'\n'"at 2026-11-01T00:00:00Z."

  pairs=$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" list --limit 1000000 | sed -n 's/^  \([^ ,-][^,]*\),\([^,]*\),.*/\1 \2/p' \
    | while read -r id state; do
        FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" show "$id" --full </dev/null \
          | grep -o 'Board handed over from [A-Za-z0-9._-]* at ' | sed "s/^Board handed over from /$state /; s/ at \$//"
      done)
  [ "$(printf '%s\n' "$pairs" | wc -l)" -eq 10 ] || fail "the row-by-row read found other pairs than the fixture holds: $pairs"

  origins='scout-closed scout-mixed scout-line-a scout-line-b scout-other scout-long-closed scout-long-mixed scout-cut-line'
  for origin in $origins; do board "$home" "lavish-$origin" "$RECENT" "adopted_from=$origin"; done
  out=$(bulk_retire "$home") || fail "retire-quiet-boards failed: $out"
  want=$(for origin in $origins; do
    state=$(printf '%s\n' "$pairs" | awk -v o="$origin" '$2 == o { print $1 }' | sort -u)
    [ "$state" != "done" ] || printf '%s\n' "$origin"
  done)
  got=$(for origin in $origins; do registered "$home" "lavish-$origin" || printf '%s\n' "$origin"; done)
  [ "$got" = "$want" ] || fail "retired boards differ from the row-by-row read: got [$got], want [$want]"
  assert_contains "$got" "scout-long-closed" "a handover line past the list truncation point"
  assert_contains "$got" "scout-line-b" "the second handover line on one line of a body"
  assert_not_contains "$got" "scout-long-mixed" "an open row whose handover line is past the list truncation point"
  pass "the handover read retires the boards a row-by-row read would, long bodies and several lines included"
}

test_a_partial_bulk_read_retires_nothing() {
  local home out how
  home=$(new_home bulk-partial)
  bulk_read_shim "$home"
  board "$home" lavish-partial "$RECENT" 'adopted_from=scout-partial'
  bulk_backlog "$home" 2 x call-partial "$(handed scout-partial)"
  for how in error empty cut short capped no-count no-id no-state no-body body-object; do
    out=$(bulk_retire "$home" "$how") || fail "retire-quiet-boards failed on a '$how' read: $out"
    registered "$home" lavish-partial || fail "a '$how' bulk read retired a board on partial evidence"
  done
  out=$(bulk_retire "$home") || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-partial && fail "the same board stayed registered once the read was whole"
  pass "a failed, cut, short or malformed bulk read retires no board"
}

# A board's cards are the forms its artifact keys with data-lavish-question
# (fleet-html's decision-board contract). A card whose key names no settled
# call is still waiting on the captain, so closing the parent hold the board
# was handed into must not retire the board under it.
test_adopted_board_keeps_an_unanswered_card() {
  local home out artifact archive
  home=$(new_home unanswered-card)
  artifact="$home/board.html"
  printf '%s\n' '<form data-lavish-question="call-h1"></form>' \
    '<form class="ds-form" data-lavish-question="call-h1-capabilities"></form>' > "$artifact"
  printf 'adapter=lavish\nadopted_from=scout-h\nargc=3\nargv:\n%s\npoll\n%s\n' "$BLOCKER" "$artifact" \
    > "$home/state/procevent/lavish-cards.source"
  chmod 600 "$home/state/procevent/lavish-cards.source"
  fm_touch_epoch "$RECENT" "$home/state/procevent/lavish-cards.source"
  axi "$home" add call-h1 "parent call" --body "Board handed over from scout-h at 2026-11-01T00:00:00Z."
  axi "$home" "done" call-h1

  out=$(pe "$home" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-cards || fail "an adopted board was retired while one of its cards names no answered call"
  assert_not_contains "$out" "board-retired: lavish-cards" "a board with an unanswered card"

  # A checklist line naming the card under another archived row is not its row.
  axi "$home" add other-row "unrelated" --body "notes"
  axi "$home" "done" other-row --keep 0
  archive=$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" archive-path)
  printf '  - [x] call-h1-capabilities mentioned in passing\n' >> "$archive"
  out=$(pe "$home" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-cards || fail "an indented archive checklist line counted as the card's done row"

  # A row for the card that is still open is not an answer either.
  axi "$home" add call-h1-capabilities "second card" --body "The capabilities card."
  out=$(pe "$home" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-cards || fail "an adopted board was retired while a card's row was still open"

  axi "$home" "done" call-h1-capabilities --keep 0
  out=$(pe "$home" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-cards && fail "an adopted board whose every card is answered stayed registered"
  assert_contains "$out" "board-retired: lavish-cards reason=row-closed quiet_days=2 adopted_from=scout-h" \
    "the retirement once the second card's call is answered and archived"

  # A card answered with --release hands its row back open, and that is an answer.
  printf '%s\n' '<form data-lavish-question="call-r"></form>' > "$home/released.html"
  printf 'adapter=lavish\nadopted_from=scout-h\nargc=3\nargv:\n%s\npoll\n%s\n' "$BLOCKER" "$home/released.html" \
    > "$home/state/procevent/lavish-released.source"
  chmod 600 "$home/state/procevent/lavish-released.source"
  fm_touch_epoch "$RECENT" "$home/state/procevent/lavish-released.source"
  axi "$home" add call-r "released card" --body "The card."
  FM_HOME="$home" "$ROOT/bin/fm-captain-hold.sh" hold call-r --reason "Pick" --kind reversible \
    --options "Go|Stop" --recommend Go >/dev/null 2>&1 || fail "holding the released card's row failed"
  out=$(pe "$home" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-released || fail "an adopted board was retired while its card's call was still held"
  printf 'Arjun: Go, let the fleet do it\n' > "$home/release.txt"
  FM_HOME="$home" "$ROOT/bin/fm-captain-hold.sh" answer call-r --decision-file "$home/release.txt" --release \
    >/dev/null 2>&1 || fail "the released answer failed"
  out=$(pe "$home" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-released && fail "an adopted board whose card was answered with --release stayed registered"

  # An artifact that cannot be read cannot show its cards are answered.
  printf 'adapter=lavish\nadopted_from=scout-h\nargc=3\nargv:\n%s\npoll\n%s\n' "$BLOCKER" "$home/gone.html" \
    > "$home/state/procevent/lavish-gone.source"
  chmod 600 "$home/state/procevent/lavish-gone.source"
  fm_touch_epoch "$RECENT" "$home/state/procevent/lavish-gone.source"
  out=$(pe "$home" retire-quiet-boards) || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-gone || fail "an adopted board whose artifact cannot be read was retired on its rows"
  pass "an adopted board stays while any of its cards is unanswered, and retires once every card is"
}

test_reconcile_runs_the_sweep_on_its_cadence() {
  local home out
  home=$(new_home cadence)
  board "$home" lavish-first "$OLD"
  out=$(pe "$home" reconcile) || fail "reconcile failed: $out"
  assert_contains "$out" "board-retired: lavish-first reason=quiet" "reconcile's first sweep"
  assert_contains "$out" "stopped=1" "a retired board counts as stopped"
  registered "$home" lavish-first && fail "reconcile left the quiet board registered"

  board "$home" lavish-second "$OLD"
  out=$(pe "$home" reconcile) || fail "reconcile failed: $out"
  assert_not_contains "$out" "board-retired:" "a sweep inside the cadence"
  registered "$home" lavish-second || fail "reconcile swept again inside its cadence"

  out=$(FM_PROCEVENT_BOARD_SWEEP_SECONDS=x FM_PROCEVENT_BOARD_QUIET_SECONDS=1 pe "$home" reconcile) \
    || fail "reconcile failed with an unusable sweep setting: $out"
  registered "$home" lavish-second || fail "an unusable sweep setting still swept"

  out=$(FM_PROCEVENT_BOARD_SWEEP_SECONDS=0 pe "$home" reconcile) || fail "reconcile failed: $out"
  assert_contains "$out" "board-retired: lavish-second reason=quiet" "a zero cadence sweeps every cycle"
  registered "$home" lavish-second && fail "reconcile left the second quiet board registered"
  pass "reconcile sweeps quiet boards at most once per cadence"
}

test_conditional_retire_matches_owned_boards() {
  local home rc
  home=$(new_home owned-match)
  board "$home" lavish-adopted "$RECENT" 'adopted_from=scout-a'
  rc=0
  pe "$home" retire lavish-adopted --if-matches lavish -- "$BLOCKER" "$home/never-lavish-adopted" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a plain match against an adopted board"
  rc=0
  pe "$home" retire lavish-adopted --if-matches lavish --adopted-from scout-b -- "$BLOCKER" "$home/never-lavish-adopted" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "an adopted match naming another task"
  registered "$home" lavish-adopted || fail "a mismatched conditional retire dropped the adopted board"
  pe "$home" retire lavish-adopted --if-matches lavish --adopted-from scout-a -- "$BLOCKER" "$home/never-lavish-adopted" >/dev/null \
    || fail "an exact adopted match did not retire the adopted board"
  registered "$home" lavish-adopted && fail "an exact adopted match left the board registered"

  board "$home" lavish-worker "$RECENT" 'kind=task-owned
owner_task=worker-a'
  rc=0
  pe "$home" retire lavish-worker --if-matches lavish --adopted-from worker-a -- "$BLOCKER" "$home/never-lavish-worker" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "an adopted match against a task-owned board"
  rc=0
  pe "$home" retire lavish-worker --if-matches lavish --owner-task worker-b -- "$BLOCKER" "$home/never-lavish-worker" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a task-owned match naming another task"
  registered "$home" lavish-worker || fail "a mismatched conditional retire dropped the task-owned board"
  pe "$home" retire lavish-worker --if-matches lavish --owner-task worker-a -- "$BLOCKER" "$home/never-lavish-worker" >/dev/null \
    || fail "an exact task-owned match did not retire the task-owned board"
  registered "$home" lavish-worker && fail "an exact task-owned match left the board registered"
  pass "a conditional retire matches adopted and task-owned boards exactly"
}

# A board re-armed after the sweep read it must survive the sweep. The sweep
# calls its own bin directory's fm-procevent.sh to retire, so a copy of bin/
# whose fm-procevent.sh replaces the registration just before passing a retire
# through lands the re-arm inside that window.
test_sweep_leaves_a_board_rearmed_mid_sweep() {
  local home bin out reg
  home=$(new_home rearm)
  bin="$TMP_ROOT/rearm-bin"
  cp -R "$ROOT/bin" "$bin"
  mv "$bin/fm-procevent.sh" "$bin/fm-procevent-real.sh"
  cat > "$bin/fm-procevent.sh" <<'SH'
#!/usr/bin/env bash
dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ "${1-}" = retire ] && [ -f "$FM_HOME/rearm/${2-}.source" ]; then
  mv -f -- "$FM_HOME/rearm/$2.source" "$FM_HOME/state/procevent/$2.source"
fi
exec "$dir/fm-procevent-real.sh" "$@"
SH
  chmod +x "$bin/fm-procevent.sh"
  reg="$home/state/procevent"
  mkdir -p "$home/rearm"
  board "$home" lavish-adopted "$OLD" 'adopted_from=scout-a'
  board "$home" lavish-plain "$OLD"
  # The re-armed records: the same boards listening on a new link.
  for id in lavish-adopted lavish-plain; do
    sed 's/never-/moved-/' "$reg/$id.source" > "$home/rearm/$id.source"
    chmod 600 "$home/rearm/$id.source"
  done

  out=$(FM_HOME="$home" "$bin/fm-procevent-real.sh" retire-quiet-boards 2>&1) \
    || fail "retire-quiet-boards failed: $out"
  registered "$home" lavish-adopted || fail "the sweep retired an adopted board re-armed after its read"
  assert_grep "moved-lavish-adopted" "$reg/lavish-adopted.source" "the re-armed adopted board's registration"
  registered "$home" lavish-plain || fail "the sweep retired a plain board re-armed after its read"
  assert_grep "moved-lavish-plain" "$reg/lavish-plain.source" "the re-armed plain board's registration"
  assert_not_contains "$out" "board-retired:" "a sweep over re-armed boards"
  assert_not_contains "$out" "board-retire-failed" "a sweep refused by a re-arm"
  assert_not_contains "$(cat "$reg/board-retirements.log" 2>/dev/null)" "board-retire-failed" "the retirement log after a re-arm"
  pass "the sweep leaves a board re-armed between its read and its retire"
}

test_argv_lines_are_not_header_fields() {
  local home out id rec
  home=$(new_home argv-header)
  for id in lavish-argv-adopted lavish-argv-kind; do
    rec="$home/state/procevent/$id.source"
    case "$id" in
      lavish-argv-adopted) printf 'adapter=lavish\nargc=2\nargv:\n%s\nadopted_from=scout-z\n' "$BLOCKER" > "$rec" ;;
      lavish-argv-kind) printf 'adapter=lavish\nargc=3\nargv:\n%s\nkind=task-owned\nowner_task=scout-z\n' "$BLOCKER" > "$rec" ;;
    esac
    chmod 600 "$rec"
    fm_touch_epoch "$OLD" "$rec"
  done
  out=$(pe "$home" retire-quiet-boards 2>&1) || fail "retire-quiet-boards failed: $out"
  assert_contains "$out" "board-retired: lavish-argv-adopted reason=quiet quiet_days=15" "a plain board with an adopted_from= argv line"
  assert_not_contains "$out" "adopted_from=scout-z" "a plain board's retirement line"
  assert_contains "$out" "board-retired: lavish-argv-kind reason=quiet" "a plain board with a kind= argv line"
  registered "$home" lavish-argv-adopted && fail "the sweep left a plain board whose argv looks like an adopted header"
  registered "$home" lavish-argv-kind && fail "the sweep left a plain board whose argv looks like a task-owned header"
  pass "argv lines never read as a record's owner header"
}

# A retired board's Lavish session is ended too, so it stops counting as open;
# a failed end or a missing lavish-axi only warns and never undoes the retire.
# The board's saved session, in the store format bin/fm-procevent-lavish.sh
# reads, on a non-default port so the end must use the board's own server.
lavish_board() {  # <home> <source-id> <artifact> [session-status]
  local rec="$1/state/procevent/$2.source"
  : > "$3"
  perl -MJSON::PP -MCwd=realpath -e '
    my ($path, $artifact, $key, $status) = @ARGV;
    my $state = { sessions => {} };
    if (-f $path) { open my $in, "<", $path or die $!; local $/; $state = decode_json(<$in>); }
    $state->{sessions}{$key} = { key => $key, file => realpath($artifact), status => $status,
      url => "http://127.0.0.1:24999/session/0123456789abcdef" };
    open my $out, ">", $path or die $!;
    print $out encode_json($state);
  ' "$LAVISH_AXI_STATE_DIR/state.json" "$3" "$2" "${4:-open}"
  printf 'adapter=lavish\nargc=3\nargv:\n%s\npoll\n%s\n' "$BLOCKER" "$3" > "$rec"
  chmod 600 "$rec"
  fm_touch_epoch "$OLD" "$rec"
}

test_retired_board_session_is_ended() {
  local home bin out rc
  home=$(new_home board-end)
  bin=$(fm_fakebin "$TMP_ROOT/board-end-bin")
  cat > "$bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
printf '%s port=%s\n' "$*" "${LAVISH_AXI_PORT-}" >> "${0%/*}/calls"
case "${2-}" in *fails.html) echo "server said no" >&2; exit 1 ;; esac
SH
  chmod +x "$bin/lavish-axi"
  lavish_board "$home" lavish-end-ok "$home/ok.html"
  lavish_board "$home" lavish-end-bad "$home/fails.html"
  board "$home" lavish-end-other "$OLD"
  lavish_board "$home" lavish-end-done "$home/done.html" ended
  out=$(PATH="$bin:$PATH" pe "$home" retire-quiet-boards 2>&1) || fail "retire-quiet-boards failed: $out"
  assert_contains "$out" "board-ended: lavish-end-ok" "the ended board's line"
  assert_contains "$out" "warning: board-end-failed: lavish-end-bad reason=server said no" "a failed end's warning"
  registered "$home" lavish-end-bad && fail "a failed end undid the retirement"
  assert_contains "$out" "board-retired: lavish-end-other" "a non-poll listener still retires"
  assert_grep "end $home/ok.html port=24999" "$bin/calls" "lavish-axi end got the board's artifact on its own server"
  assert_not_contains "$(cat "$bin/calls")" "never-lavish-end-other" "a listener with no poll artifact was ended"
  assert_not_contains "$(cat "$bin/calls")" "done.html" "an already-ended session was ended again"
  assert_contains "$out" "board-ended: lavish-end-done" "an already-ended session counts as ended"
  assert_grep "board-ended: lavish-end-ok" "$home/state/procevent/board-retirements.log" "the durable end log"
  assert_grep "board-end-failed: lavish-end-bad" "$home/state/procevent/board-retirements.log" "the durable end-failure log"

  home=$(new_home board-end-missing)
  lavish_board "$home" lavish-end-none "$home/none.html"
  # The PATH without any directory that holds a lavish-axi.
  local dir nolavish=''
  local IFS=:
  for dir in $PATH; do
    [ -e "$dir/lavish-axi" ] || nolavish=${nolavish:+$nolavish:}$dir
  done
  unset IFS
  rc=0
  out=$(PATH="$nolavish" pe "$home" retire-quiet-boards 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "a missing lavish-axi failed the sweep ($rc): $out"
  assert_contains "$out" "board-retired: lavish-end-none" "the board retires without lavish-axi"
  assert_contains "$out" "warning: board-end-failed: lavish-end-none reason=lavish-axi-missing" "the missing lavish-axi warning"
  pass "a retired board's Lavish session is ended, and a failed or impossible end only warns"
}

# The end budget opens at the first end, so a slow scan before it cannot spend
# it. A `date` that jumps an hour once the sweep logs its first retirement
# stands in for a scan and retire slower than the whole budget.
test_end_budget_starts_at_the_first_end() {
  local home bin real out
  home=$(new_home end-budget)
  bin=$(fm_fakebin "$TMP_ROOT/end-budget-bin")
  real=$(command -v date) || fail "no date on PATH"
  cat > "$bin/date" <<SH
#!/usr/bin/env bash
if [ "\$*" = +%s ] && [ -e "${bin%/*}/jumped" ]; then
  printf '%s\n' "\$(( \$('$real' +%s) + 3600 ))"
  exit 0
fi
[ "\${1-}" != -u ] || : > "${bin%/*}/jumped"
exec '$real' "\$@"
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/lavish-axi"
  chmod +x "$bin/date" "$bin/lavish-axi"
  lavish_board "$home" lavish-slow-scan "$home/slow.html"
  out=$(PATH="$bin:$PATH" pe "$home" retire-quiet-boards 2>&1) || fail "retire-quiet-boards failed: $out"
  [ -e "$TMP_ROOT/end-budget-bin/jumped" ] || fail "the clock never jumped, so this case proves nothing"
  assert_contains "$out" "board-ended: lavish-slow-scan" "an end after a scan longer than the budget"
  assert_not_contains "$out" "budget" "an end after a scan longer than the budget"
  pass "the end budget opens at the first end, not at the start of the sweep"
}

# A failed end is kept and retried by the next sweep before it scans: a later
# success, a board armed again since, and a failure that keeps failing each
# clear it, the last after a bounded number of attempts.
test_failed_end_is_retried_by_the_next_sweep() {
  local home bin out pending calls
  home=$(new_home end-retry)
  bin=$(fm_fakebin "$TMP_ROOT/end-retry-bin")
  cat > "$bin/lavish-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${0%/*}/calls"
case "${2-}" in *always.html) echo "still down" >&2; exit 1 ;; esac
[ ! -e "${0%/*}/down" ] || { echo "server down" >&2; exit 1; }
SH
  chmod +x "$bin/lavish-axi"
  : > "$bin/down"
  pending="$home/state/procevent/board-pending-ends"
  lavish_board "$home" lavish-retry-ok "$home/retry.html"
  lavish_board "$home" lavish-retry-rearmed "$home/rearmed.html"
  lavish_board "$home" lavish-retry-always "$home/always.html"
  lavish_board "$home" lavish-retry-reretired "$home/reretired.html"
  out=$(PATH="$bin:$PATH" pe "$home" retire-quiet-boards 2>&1) || fail "retire-quiet-boards failed: $out"
  assert_contains "$out" "warning: board-end-failed: lavish-retry-ok reason=server down retry=next-sweep" "a failed end's warning"
  [ -f "$pending/lavish-retry-ok" ] || fail "a failed end was not kept for the next sweep"
  pe "$home" retire lavish-retry-ok >/dev/null 2>&1 || fail "retiring a board already retired failed"
  [ -f "$pending/lavish-retry-ok" ] || fail "retiring a board already retired dropped its owed end"
  [ -f "$pending/lavish-retry-rearmed" ] || fail "a failed end was not kept for the next sweep"

  # The server is back, and one board was armed again on a new session.
  rm -f "$bin/down"
  lavish_board "$home" lavish-retry-rearmed "$home/rearmed.html"
  fm_touch_epoch "$RECENT" "$home/state/procevent/lavish-retry-rearmed.source"
  # Another was armed again and then retired by hand: its kept end is stale.
  [ -f "$pending/lavish-retry-reretired" ] || fail "a failed end was not kept for the next sweep"
  lavish_board "$home" lavish-retry-reretired "$home/reretired.html"
  pe "$home" retire lavish-retry-reretired >/dev/null || fail "a plain retire of a board armed again failed"
  : > "$bin/calls"
  out=$(PATH="$bin:$PATH" pe "$home" retire-quiet-boards 2>&1) || fail "retire-quiet-boards failed: $out"
  assert_contains "$out" "board-ended: lavish-retry-ok" "the next sweep's retry"
  [ ! -e "$pending/lavish-retry-ok" ] || fail "an ended board stayed pending"
  [ ! -e "$pending/lavish-retry-rearmed" ] || fail "a board armed again stayed pending"
  [ ! -e "$pending/lavish-retry-reretired" ] || fail "a board armed again and retired kept its stale end"
  assert_not_contains "$(cat "$bin/calls")" "reretired.html" "a board armed again and retired by hand was ended by a stale retry"
  assert_not_contains "$(cat "$bin/calls")" "rearmed.html" "a board armed again was ended"
  registered "$home" lavish-retry-rearmed || fail "the retry dropped a board armed again"
  assert_contains "$out" "warning: board-end-failed: lavish-retry-always reason=still down retry=next-sweep" "a second failed attempt"

  out=$(PATH="$bin:$PATH" pe "$home" retire-quiet-boards 2>&1) || fail "retire-quiet-boards failed: $out"
  assert_contains "$out" "warning: board-end-failed: lavish-retry-always reason=still down retry=none attempts=3" "the last attempt's warning"
  [ ! -e "$pending/lavish-retry-always" ] || fail "an end that kept failing stayed pending past its last attempt"
  : > "$bin/calls"
  out=$(PATH="$bin:$PATH" pe "$home" retire-quiet-boards 2>&1) || fail "retire-quiet-boards failed: $out"
  [ ! -s "$bin/calls" ] || fail "a sweep after the last attempt ended something: $(cat "$bin/calls")"
  calls=$(grep -c 'board-end-failed: lavish-retry-always' "$home/state/procevent/board-retirements.log")
  [ "$calls" -eq 3 ] || fail "expected 3 logged attempts for an end that kept failing, got $calls"
  pass "a failed end is retried by the next sweep until it ends, is armed again, or runs out of attempts"
}

test_quiet_rule_and_kept_boards
test_retired_board_session_is_ended
test_end_budget_starts_at_the_first_end
test_failed_end_is_retried_by_the_next_sweep
test_adopted_board_retires_when_its_rows_close
test_adopted_board_retires_when_its_rows_are_archived
test_handover_read_costs_the_same_at_any_backlog_size
test_handover_read_matches_a_row_by_row_read
test_a_partial_bulk_read_retires_nothing
test_adopted_board_keeps_an_unanswered_card
test_conditional_retire_matches_owned_boards
test_sweep_leaves_a_board_rearmed_mid_sweep
test_argv_lines_are_not_header_fields
test_reconcile_runs_the_sweep_on_its_cadence
