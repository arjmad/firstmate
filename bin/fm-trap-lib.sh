#!/usr/bin/env bash
# fm-trap-lib.sh - the bash 5.2 stop-trap close line, with no source-time side
# effects, so any script can load it before it installs a stop trap.
#
# Bash 5.2 can run a pending trap while it parses a command substitution and
# then parse the trap's text as the body of that open "$(": the action fails
# with "unexpected EOF while looking for matching `)'" and the signal is lost.
# Two "$(" expanded in one command are enough: the signal lands during the
# first, and the parse of the second runs the trap. A trap whose action always
# exits ends its text with this line, which closes that "$(" for bash 5.2;
# every other parse exits on the first line and never reads the second. A
# trap that can return must not carry it, because a normal parse would then
# read the ")" as a syntax error. Bash 3.2, 4.4 and 5.3 never had the bug.
# Append it to the trap's single-quoted text, as
# `trap 'rm -f "$tmp"; exit 143'"$FM_TRAP_SUBST_CLOSE" TERM`, so the text still
# expands when the trap runs and ShellCheck does not warn (SC2064); it sits in
# a variable because ShellCheck parses a literal trap's text.
# bin/fm-lint-stop-traps.sh fails a HUP, INT or TERM trap in bin/ that neither
# carries it nor names why its handler can return.
# shellcheck disable=SC2034 # Read by the scripts that install those traps.
FM_TRAP_SUBST_CLOSE=$'\n)'
