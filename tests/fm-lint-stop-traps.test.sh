#!/usr/bin/env bash
# Stop-trap lint owned by bin/fm-lint-stop-traps.sh, and the bash 5.2 close
# line it enforces (FM_TRAP_SUBST_CLOSE in bin/fm-trap-lib.sh).
#
# Bash 5.2 can run a pending trap while it parses a command substitution and
# parse the trap's text inside that open "$(", so a plain HUP, INT or TERM trap
# loses its signal. The lint fails such a trap in core bin/ scripts unless its
# text ends with the close line or it carries a `# trap-returns:` reason.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LINT_TRAPS="$ROOT/bin/fm-lint-stop-traps.sh"

# lint_fixture <name> <body>: write <body> as a script and lint it; sets
# LINT_OUT and LINT_RC.
lint_fixture() {
  local dir file
  dir=$(fm_test_tmproot "fm-lint-stop-traps-$1")
  file="$dir/$1.sh"
  printf '#!/usr/bin/env bash\n%s\n' "$2" > "$file"
  LINT_RC=0
  LINT_OUT=$("$LINT_TRAPS" "$file" 2>&1) || LINT_RC=$?
  LINT_FILE=$file
}

test_current_bin_scripts_pass() {
  local out rc
  rc=0
  out=$("$LINT_TRAPS" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "every stop trap in bin/ must survive bash 5.2 (exit $rc):"$'\n'"$out"
  pass "every HUP, INT and TERM trap in bin/ ends with the close line or names why it returns"
}

test_plain_stop_traps_fail() {
  local body line expected
  # shellcheck disable=SC2016 # The fixture is shell text, expanded only by the lint's reader.
  body='trap '\''exit 1'\'' HUP INT TERM
trap abandon TERM
trap "exit 143" SIGTERM
trap -- '\''exit 2'\'' 2
[ -n "${x:-}" ] && trap '\''exit 1'\'' INT
if true; then trap '\''exit 1'\'' HUP; fi
for s in INT TERM; do trap "kill -$s \$\$" "$s"; done
trap '\''n=1'\'' TERM # trap-returns:
trap '\''trap - INT TERM; exit 130'\'' INT
trap "exit 1\$FM_TRAP_SUBST_CLOSE" TERM
trap '\''n=1'\'' TERM; echo "# trap-returns: a string, not a comment"
case "${x:-}" in a) trap '\''exit 1'\'' TERM ;; esac
builtin trap '\''exit 1'\'' TERM
command trap '\''exit 1'\'' TERM
x=1 trap '\''exit 1'\'' TERM'
  lint_fixture plain "$body"
  [ "$LINT_RC" -eq 1 ] || fail "plain stop traps must fail the lint (exit $LINT_RC):"$'\n'"$LINT_OUT"
  for line in 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    expected="$LINT_FILE:$line: a stop trap must end its text"
    assert_contains "$LINT_OUT" "$expected" "the lint did not report the plain stop trap on line $line"
  done
  [ "$(printf '%s\n' "$LINT_OUT" | grep -c ': a stop trap must end its text')" -eq 15 ] \
    || fail "the lint reported other than the fifteen plain stop traps:"$'\n'"$LINT_OUT"
  pass "a plain, escaped-close or string-marked HUP, INT or TERM trap fails, in every spelling and command position"
}

test_safe_traps_pass() {
  local body
  # shellcheck disable=SC2016 # The fixture is shell text, expanded only by the lint's reader.
  body='trap "exit 143$FM_TRAP_SUBST_CLOSE" TERM
trap "handle HUP 129${FM_TRAP_SUBST_CLOSE}" HUP
trap '\''rm -f "$tmp"; exit 1'\''"$FM_TRAP_SUBST_CLOSE" HUP INT TERM
for s in INT TERM; do trap "kill -$s \$\$$FM_TRAP_SUBST_CLOSE" "$s"; done
trap - HUP INT TERM
[ -z "${x:-}" ] || trap - INT TERM
trap '\'''\'' HUP INT TERM
trap "" TERM
trap '\''rm -f "$tmp"'\'' EXIT
trap '\''n=1'\'' USR1
trap -p TERM
trap '\''pending=1'\'' TERM # trap-returns: sets a flag the loop reads
# trap-returns: forwards the signal to the child and keeps waiting
trap '\''kill -TERM "$child"'\'' TERM
# trap '\''exit 1'\'' TERM is a comment
echo "trap '\''exit 1'\'' TERM"'
  lint_fixture safe "$body"
  [ "$LINT_RC" -eq 0 ] || fail "safe traps must pass the lint (exit $LINT_RC):"$'\n'"$LINT_OUT"
  pass "close-line, reset, ignore, non-stop, printed and trap-returns traps pass"
}

test_multiline_trap_fails() {
  # shellcheck disable=SC2016 # The fixture is shell text.
  lint_fixture multiline 'trap '\''rm -f "$tmp"
exit 1'\'' TERM'
  [ "$LINT_RC" -eq 1 ] || fail "a trap spanning lines must fail the lint (exit $LINT_RC):"$'\n'"$LINT_OUT"
  assert_contains "$LINT_OUT" "$LINT_FILE:2: a trap command must sit on one line" \
    "the lint did not name the multi-line trap"
  # shellcheck disable=SC2016 # The fixture is shell text.
  lint_fixture continued 'trap '\''exit 1'\'' \
  TERM'
  [ "$LINT_RC" -eq 1 ] || fail "a backslash-continued trap must fail the lint (exit $LINT_RC):"$'\n'"$LINT_OUT"
  assert_contains "$LINT_OUT" "$LINT_FILE:2: a trap command must sit on one line" \
    "the lint did not name the backslash-continued trap"
  pass "a trap command spanning lines, quoted or continued, fails, because the lint cannot read its signals"
}

test_unreadable_path_is_a_usage_error() {
  local rc out
  rc=0
  out=$("$LINT_TRAPS" "$ROOT/bin/no-such-script.sh" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "an unreadable path must exit 2 (exit $rc): $out"
  assert_contains "$out" "not a readable file" "the lint did not name the unreadable path"
  pass "an unreadable path exits 2 rather than passing unchecked"
}

# The close line itself: a TERM that lands between two substitutions of one
# command must still run a trap that carries it. Bash 5.2 (the CI runner's)
# loses the signal without it; other bash versions never lose it.
test_close_line_keeps_a_term_inside_a_command_substitution() {
  local dir script rc out
  dir=$(fm_test_tmproot fm-lint-stop-traps-runtime)
  script="$dir/stop.sh"
  cat > "$script" <<SH
#!/usr/bin/env bash
set -u
. "$ROOT/bin/fm-trap-lib.sh"
trap 'echo stopped; exit 143'"\$FM_TRAP_SUBST_CLOSE" TERM
me=\$\$
x="\$(kill -TERM "\$me"; sleep 0.2)\$(echo second)"
echo "survived \$x"
exit 0
SH
  rc=0
  out=$("$BASH" "$script" 2>&1) || rc=$?
  [ "$rc" -eq 143 ] || fail "a TERM inside a command substitution must stop the script through its trap (bash $BASH_VERSION, exit $rc): $out"
  assert_contains "$out" "stopped" "the trap did not run"
  pass "a trap ending with FM_TRAP_SUBST_CLOSE stops on a TERM inside a command substitution (bash $BASH_VERSION)"
}

fm_test_run \
  test_current_bin_scripts_pass \
  test_plain_stop_traps_fail \
  test_safe_traps_pass \
  test_multiline_trap_fails \
  test_unreadable_path_is_a_usage_error \
  test_close_line_keeps_a_term_inside_a_command_substitution
