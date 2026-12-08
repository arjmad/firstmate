#!/usr/bin/env bash
# fm-lint-stop-traps.sh - owner of firstmate's stop-trap lint.
#
# Bash 5.2 loses a stop signal whose trap text cannot close an open "$(" (see
# FM_TRAP_SUBST_CLOSE in bin/fm-trap-lib.sh). This check fails every `trap`
# on HUP, INT or TERM (or SIGHUP, 1, 2, 15, or a signal word that expands a
# variable) whose action is neither a reset (`-`), an ignore (an empty
# string), nor text ending with "$FM_TRAP_SUBST_CLOSE". A handler that can
# return cannot carry that line, so it opts out with a `# trap-returns:
# <reason>` comment on the trap's own line or on the comment line directly
# above it. A trap command must sit on one line; one that spans lines fails.
# bin/fm-lint.sh runs this owner on the core bin/ and bin/backends/ scripts it
# selects, the same set its backend-purity check reads.
#
# Usage:
#   fm-lint-stop-traps.sh             check bin/*.sh and bin/backends/*.sh
#   fm-lint-stop-traps.sh <path>...   check exactly these files
#   fm-lint-stop-traps.sh --help
# Exit 0 when every stop trap passes, 1 with one `<path>:<line>: ...` finding
# per failing trap on stderr, 2 on a usage error or an unreadable path.
set -eu

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$SELF_DIR/fm-lint-stop-traps.sh"
ROOT="$(cd "$SELF_DIR/.." && pwd)"

case "${1:-}" in
  --help|-h)
    sed -n '2,20{s/^# \{0,1\}//;p;}' "$SELF"
    exit 0
    ;;
  --)
    shift
    ;;
  -*)
    printf 'fm-lint-stop-traps.sh: unknown option %s.\n' "$1" >&2
    exit 2
    ;;
esac

if [ "$#" -eq 0 ]; then
  shopt -s nullglob
  set -- "$ROOT"/bin/*.sh "$ROOT"/bin/backends/*.sh
  shopt -u nullglob
  [ "$#" -gt 0 ] || exit 0
fi
for path in "$@"; do
  [ -f "$path" ] && [ -r "$path" ] || {
    printf 'fm-lint-stop-traps.sh: not a readable file: %s\n' "$path" >&2
    exit 2
  }
done

findings=$(LC_ALL=C awk '
  # Reads one shell word starting at index i of s, quotes included, into WORD
  # and returns the index after it; returns 0 when a quote stays open.
  function read_word(s, i,    n, c, q, i0) {
    n = length(s)
    WORD = ""
    while (i <= n) {
      c = substr(s, i, 1)
      if (c ~ /[[:space:];&|()<>]/) break
      if (c == "\\") { WORD = WORD substr(s, i, 2); i += 2; continue }
      if (c == "'\''") {
        q = index(substr(s, i + 1), "'\''")
        if (q == 0) return 0
        WORD = WORD substr(s, i, q + 1); i += q + 1; continue
      }
      if (c == "\"") {
        i0 = i; i++
        while (i <= n) {
          c = substr(s, i, 1)
          if (c == "\\") { i += 2; continue }
          if (c == "\"") break
          i++
        }
        if (i > n) return 0
        WORD = WORD substr(s, i0, i - i0 + 1); i++; continue
      }
      WORD = WORD c; i++
    }
    return i
  }
  function unquoted(w) { gsub(/["'\'']/, "", w); return w }
  function is_stop(sig,    u) {
    if (sig ~ /[$`]/) return 1
    u = toupper(unquoted(sig)); sub(/^SIG/, "", u)
    return u ~ /^(HUP|INT|TERM|1|2|15)$/
  }
  function marked(comment) { return comment ~ /trap-returns:[[:space:]]*[^[:space:]]/ }
  function report(msg) { printf "%s:%d: %s\n", FILENAME, FNR, msg; bad = 1 }
  # Checks the trap command whose words start at index i; returns the index
  # where the command ends.
  function check_trap(s, i,    n, nw, w, k, action, stop, comment, c) {
    n = length(s); nw = 0; comment = ""
    if (substr(s, i) ~ /\\[[:space:]]*$/) { report("a trap command must sit on one line"); return n + 1 }
    while (i <= n) {
      while (i <= n && substr(s, i, 1) ~ /[[:space:]]/) i++
      if (i > n) break
      c = substr(s, i, 1)
      if (c == "#") { comment = substr(s, i); break }
      if (c ~ /[;&|()<>]/) break
      i = read_word(s, i)
      if (i == 0) { report("a trap command must sit on one line"); return n + 1 }
      w[++nw] = WORD
    }
    k = 1
    if (w[k] == "--") k++
    if (k > nw || (w[k] ~ /^-/ && w[k] != "-")) return i
    action = w[k]; stop = 0
    for (k = k + 1; k <= nw; k++) if (is_stop(w[k])) stop = 1
    if (!stop) return i
    if (action == "-" || unquoted(action) == "") return i
    if (action ~ /(^|[^\\])\$(FM_TRAP_SUBST_CLOSE|\{FM_TRAP_SUBST_CLOSE\})"$/) return i
    if (marked(comment) || marked(PREV_COMMENT)) return i
    report("a stop trap must end its text with \"$FM_TRAP_SUBST_CLOSE\", or carry a `# trap-returns: <reason>` comment when its handler can return")
    return i
  }
  FNR == 1 { PREV_COMMENT = "" }
  /^[[:space:]]*#/ { PREV_COMMENT = $0; next }
  {
    s = $0; n = length(s); i = 1; start = 1
    while (i <= n) {
      c = substr(s, i, 1)
      if (c ~ /[[:space:]]/) { i++; continue }
      if (start) {
        j = read_word(s, i)
        if (j == 0) break
        if (WORD == "trap") { i = check_trap(s, j); start = 0; continue }
        # Keywords, `builtin`/`command` and assignments come before the command name.
        if (WORD ~ /^(if|then|elif|else|while|until|do|!|\{|time|builtin|command)$/ || WORD ~ /^[A-Za-z_][A-Za-z0-9_]*=/) { i = j; continue }
        if (WORD == "") { start = (c ~ /[;&|(){]/); i++; continue }
        i = j; start = 0; continue
      }
      if (c == "#") break
      # A ")" ends a case pattern or a subshell; a command may follow either.
      if (c ~ /[;&|(){]/) { start = 1; i++; continue }
      j = read_word(s, i)
      if (j == 0) break
      i = (j > i) ? j : i + 1
    }
    PREV_COMMENT = ""
  }
  END { exit bad }
' "$@") && exit 0

printf '%s\n' "$findings" >&2
exit 1
