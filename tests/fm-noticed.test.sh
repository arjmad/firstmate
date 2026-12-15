#!/usr/bin/env bash
# Behavior tests for bin/fm-noticed.sh: a noticed problem is the fleet's own
# work unless --call names the captain call it needs, an idea or a --call item
# waits in intake, which never dispatches and is no captain call, a duplicate attaches evidence instead of
# filing twice, a finished task's lines are collected, every unseen item waits for the Monday
# triage, and the wake drain shows only an urgent (--now) item, until it is marked shown.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

NOTICED="$ROOT/bin/fm-noticed.sh"
TMP_ROOT=$(fm_test_tmproot fm-noticed)

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

noticed() {  # <home> <args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_NOTICED_NOW=${FM_NOTICED_NOW:-2026-10-27} "$NOTICED" "$@"
}

tasks() {  # <home> <tasks-axi args...>
  local home=$1
  shift
  FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" "$@"
}

# A fixture's close or lift of a row that may be held for the captain, made
# the way the script that owns his calls makes it; the wrapper refuses one
# from any other caller.
owner_tasks() {  # <home> <tasks-axi args...>
  FM_TASKS_AXI_CALLER=fm-captain-hold tasks "$@"
}

# legacy_call <home> <slug> <call> <title>: a noticed row held for the captain
# as filings before the intake lane held it, through bin/fm-captain-hold.sh.
legacy_call() {
  local home=$1
  tasks "$home" add "noticed-$2" "$4" --kind noticed --body "Noticed 2026-10-20 by t1: $4" >/dev/null || return 1
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" hold "noticed-$2" --kind reversible --reason "Noticed by t1 on 2026-10-20 (call: $3): $4" >/dev/null
}

run_drain() {  # <home>
  local home=$1
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-wake-drain.sh" 2>/dev/null
}

test_a_call_item_waits_in_intake_and_never_dispatches() {
  local home out show
  home=$(make_home file)
  out=$(noticed "$home" file noticed canary-red --title "Packet canary red twice" \
    --why "the Monday packet may be wrong" --from fix-labels-1027 --repo business --call ruling) \
    || fail "file refused a valid item: $out"
  assert_equals "filed: noticed-canary-red" "$out" "file did not report the new item"
  show=$(tasks "$home" show noticed-canary-red --full)
  assert_contains "$show" "kind: noticed" "the item is not tagged noticed"
  assert_contains "$show" "held: yes" "the item is not held out of dispatch"
  assert_contains "$show" "hold_kind: external" "the item is not in intake"
  assert_contains "$show" 'hold_reason: "intake: waits for the Monday triage, call: ruling"' \
    "the intake hold does not name the call it needs"
  assert_contains "$show" "Owner: fleet" "the intake item is not the fleet's"
  assert_contains "$show" "Why it may matter: the Monday packet may be wrong" "the why was not kept"
  assert_contains "$(tasks "$home" ready)" "ready: 0" "a noticed item became dispatchable"
  assert_equals "noticed-canary-red	noticed	Packet canary red twice" "$(noticed "$home" unseen)" \
    "the noticed item is not on the unseen list"
  pass "a noticed problem filed --call waits in intake, never dispatches, and waits to be shown"
}

test_a_duplicate_attaches_evidence() {
  local home out show long
  home=$(make_home duplicate)
  long="packet may be wrong: $(printf 'evidence %.0s' $(seq 1 80))end-of-first-why"
  noticed "$home" file noticed canary-red --title "Packet canary red" --why "$long" \
    --from t1 --call ruling >/dev/null || fail "first file failed"
  out=$(noticed "$home" file noticed canary-red --title "Packet canary red again" --why "still red" \
    --from t2 --evidence "canary run 10-27 exit 2") || fail "second file failed: $out"
  assert_equals "matched: noticed-canary-red" "$out" "a duplicate was not matched"
  show=$(tasks "$home" show noticed-canary-red --full)
  assert_contains "$show" "Seen again 2026-10-27 by t2: canary run 10-27 exit 2" "the new evidence was not attached"
  assert_contains "$(printf '%s\n' "$show" | grep '^  body: ')" "end-of-first-why" \
    "attaching evidence cut the earlier body short"
  assert_equals 1 "$(noticed "$home" unseen | wc -l | tr -d ' ')" "a duplicate was listed twice"
  pass "a duplicate attaches its evidence to the open item"
}

test_closed_items_come_back_or_stay_answered() {
  local home out
  home=$(make_home closed)
  noticed "$home" file noticed printer-down --title "Printer offline" --why "labels stall" --from t1 --call ruling >/dev/null
  noticed "$home" shown noticed-printer-down >/dev/null
  owner_tasks "$home" "done" noticed-printer-down >/dev/null || fail "could not close the fixture"
  out=$(noticed "$home" file noticed printer-down --title "Printer offline again" --why "labels stall" --from t2 --call ruling)
  assert_equals "reopened: noticed-printer-down" "$out" "a recurring problem was not reopened"
  assert_contains "$(tasks "$home" show noticed-printer-down)" "held: yes" "the reopened item is not held"
  assert_contains "$(noticed "$home" unseen)" "noticed-printer-down" "the reopened item is not shown again"

  noticed "$home" file idea bundle-slow --title "Bundle slow movers" --why "frees cash" --from t1 >/dev/null
  owner_tasks "$home" "done" idea-bundle-slow >/dev/null || fail "could not close the idea fixture"
  out=$(noticed "$home" file idea bundle-slow --title "Bundle slow movers" --why "frees cash" --from t3)
  assert_equals "skipped: idea-bundle-slow (answered earlier)" "$out" "an answered idea was asked again"

  # Done retention archives closed rows out of the backlog; both rules hold after it.
  noticed "$home" file noticed printer-down --title "Printer offline" --why "labels stall" --from t4 >/dev/null
  owner_tasks "$home" "done" noticed-printer-down >/dev/null || fail "could not close the fixture again"
  printf '%s\n' 'backend = "markdown"' '[markdown]' 'path = "data/backlog.md"' \
    'archive = "data/done-archive.md"' 'done_keep = 0' > "$home/.tasks.toml"
  tasks "$home" prune >/dev/null || fail "could not archive the closed fixtures"
  tasks "$home" show idea-bundle-slow >/dev/null 2>&1 && fail "the fixture was not archived"
  out=$(noticed "$home" file idea bundle-slow --title "Bundle slow movers" --why "frees cash" --from t5)
  assert_equals "skipped: idea-bundle-slow (answered earlier)" "$out" "an archived answered idea was asked again"
  out=$(noticed "$home" file noticed printer-down --title "Printer offline" --why "labels stall" --from t6)
  assert_equals "reopened: noticed-printer-down" "$out" "an archived recurring problem was not brought back"
  assert_contains "$(tasks "$home" show noticed-printer-down --full)" "its record is in the Done archive" \
    "the refiled problem does not point at its archived record"
  pass "a fixed problem that recurs comes back, and an answered idea is never re-asked, archived or not"
}

test_refusals() {
  local home
  home=$(make_home refusals)
  noticed "$home" file idea x --title a --why b --from nova >/dev/null 2>&1 \
    && fail "a Nova item was filed into this backlog"
  noticed "$home" file idea x --title a --why b --from "Nova (Sapna)" >/dev/null 2>&1 \
    && fail "a Nova item with a longer name was filed"
  noticed "$home" file idea x --title a --why b --from sapna-mail-1027 >/dev/null 2>&1 \
    && fail "a Sapna task's item was filed"
  noticed "$home" file other x --title a --why b >/dev/null 2>&1 && fail "an unknown kind was accepted"
  noticed "$home" file idea Bad_Slug --title a --why b >/dev/null 2>&1 && fail "a bad slug was accepted"
  noticed "$home" file idea ok --title a --why '' >/dev/null 2>&1 && fail "an empty why was accepted"
  noticed "$home" file noticed ok --title a --why b --call later >/dev/null 2>&1 && fail "an unknown call kind was accepted"
  noticed "$home" file noticed ok --title a --why b --call >/dev/null 2>&1 && fail "an empty call kind was accepted"
  noticed "$home" file idea ok --title a --why b --call ruling >/dev/null 2>&1 && fail "an idea took --call"
  noticed "$home" file noticed ok --title a --why b --call ruling --routine >/dev/null 2>&1 \
    && fail "--call was accepted beside --routine"
  assert_equals "" "$(tasks "$home" list --kind idea --fields created | grep -E '^  idea-' || true)" \
    "a refused call left a row"
  assert_equals "" "$(tasks "$home" list --kind noticed --fields created | grep -E '^  noticed-' || true)" \
    "a refused --call left a row"
  pass "Nova items, unknown kinds, bad slugs, empty reasons and bad --call uses are refused"
}

test_a_kind_prefixed_slug_is_refused() {
  local home before
  home=$(make_home prefixed)
  noticed "$home" file noticed refund-reads-paid --title "Refund reads paid" --why "b" --from t1 >/dev/null \
    || fail "the first filing failed"
  before=$(tasks "$home" show noticed-refund-reads-paid --full)
  noticed "$home" file noticed noticed-refund-reads-paid --title "Refund reads paid" --why "b" --from t2 \
    >/dev/null 2> "$home/prefixed.err" && fail "a slug carrying its kind prefix was filed"
  assert_grep "file noticed refund-reads-paid" "$home/prefixed.err" "the refusal does not show the slug to file"
  noticed "$home" file idea idea-faster-sweep --title "Faster sweep" --why "b" --from t2 \
    >/dev/null 2>&1 && fail "an idea slug carrying its kind prefix was filed"
  noticed "$home" file noticed idea-faster-sweep --title "Faster sweep" --why "b" --from t2 \
    >/dev/null 2>&1 && fail "a slug carrying the other kind's prefix was filed"
  tasks "$home" show noticed-noticed-refund-reads-paid >/dev/null 2>&1 && fail "a doubled id was written"
  tasks "$home" show idea-idea-faster-sweep >/dev/null 2>&1 && fail "a doubled idea id was written"
  assert_equals "$before" "$(tasks "$home" show noticed-refund-reads-paid --full)" "a refused filing changed the row"
  # A row doubled before the guard still takes its sightings while open.
  tasks "$home" add noticed-noticed-old-double "Old doubled row" --kind noticed >/dev/null \
    || fail "the doubled fixture row could not be added"
  assert_equals "matched: noticed-noticed-old-double" \
    "$(noticed "$home" file noticed noticed-old-double --title "Old doubled row" --why "b" --from t3 2>&1)" \
    "an open doubled row did not take its new sighting"
  pass "a slug that already carries a kind prefix is refused with the slug to use, and no row changes"
}

test_a_firstmate_ship_on_the_nova_repo_files_under_its_own_id() {
  local home out
  home=$(make_home nova-ship)
  # A firstmate worker's launch brief marks the id as this home's own task.
  mkdir -p "$home/data/audit-1126-nova-3"
  printf '# brief\n' > "$home/data/audit-1126-nova-3/launch-brief.md"
  out=$(noticed "$home" file noticed reach-checks --title "Reach checks copy scripts" --why "b" \
    --from audit-1126-nova-3 2>&1) || fail "a firstmate ship on the nova repo was refused: $out"
  assert_equals "filed: noticed-reach-checks" "$out" "the ship's item was not filed"
  assert_contains "$(tasks "$home" show noticed-reach-checks --full)" "by audit-1126-nova-3" \
    "the item lost its true source"
  # A task id need not be lowercase kebab.
  mkdir -p "$home/data/Audit_nova.4"
  printf '# brief\n' > "$home/data/Audit_nova.4/launch-brief.md"
  out=$(noticed "$home" file noticed reach-two --title "Reach two" --why "b" --from Audit_nova.4 2>&1) \
    || fail "a firstmate ship with a non-kebab id was refused: $out"
  # The id alone, with no launch brief of this home behind it, is still Sapna's side.
  mkdir -p "$home/data/sapna-mail-1027"
  noticed "$home" file noticed mail-x --title a --why b --from sapna-mail-1027 >/dev/null 2>&1 \
    && fail "a Sapna task with no firstmate launch brief was filed"
  noticed "$home" file noticed nova-x --title a --why b --from nova >/dev/null 2>&1 \
    && fail "Nova itself was let file"
  pass "a firstmate ship whose id names nova files under its own id, and Sapna's agents are still refused"
}

test_collect_reads_the_report_then_notes() {
  local home out
  home=$(make_home collect)
  mkdir -p "$home/data/scout-1" "$home/data/scout-2" "$home/data/ship-1" "$home/data/quiet-1"
  printf '# Report\n\n## Noticed and ideas\n- Noticed: none\n- **Idea:** cache the fee table weekly\n' \
    > "$home/data/scout-1/report.md"
  printf 'Noticed: a quoted research note\nIdea: an idea jotted mid-task\n' > "$home/data/scout-1/notes.md"
  out=$(noticed "$home" collect scout-1 --scout)
  assert_equals "filed: idea-left-by-scout-1 (the Idea line in scout-1/report.md)" "$out" \
    "the report's none did not settle Noticed, or its idea was not the one filed"
  # A scout whose report leaves no closing line files nothing from its mid-task notes.
  printf '# Report\n\nNothing stood out.\n' > "$home/data/scout-2/report.md"
  printf 'Noticed: a quoted research note\nIdea: an idea jotted mid-task\n' > "$home/data/scout-2/notes.md"
  assert_equals "" "$(noticed "$home" collect scout-2 --scout)" "a scout's mid-task notes were filed"
  tasks "$home" show idea-left-by-scout-1 --full | grep -q 'cache the fee table weekly' \
    || fail "the filed idea does not carry the report's line"
  # A ship's closing lines are in its notes, even beside a report it wrote.
  printf '# Report\n\nDropped, no PR.\n' > "$home/data/ship-1/report.md"
  printf 'Noticed: jotted early\nIdea: one\nwork notes\nNoticed: Thor printer offline, labels stall\nIdea: two\n' \
    > "$home/data/ship-1/notes.md"
  out=$(noticed "$home" collect ship-1)
  assert_equals "recorded: noticed-left-by-ship-1 (the Noticed line in ship-1/notes.md)
filed: idea-left-by-ship-1 (the Idea line in ship-1/notes.md)" "$out" "the end-of-task lines were not the ones collected"
  noticed "$home" sightings | grep -q 'Thor printer offline, labels stall' \
    || fail "the recorded sighting does not carry the last noticed line"
  out=$(noticed "$home" collect ship-1)
  assert_equals "recorded: noticed-left-by-ship-1 (the Noticed line in ship-1/notes.md)
matched: idea-left-by-ship-1 (the Idea line in ship-1/notes.md)" "$out" \
    "a second collect of the same task filed a second row"
  # A task id that itself starts noticed- still files under one prefix.
  mkdir -p "$home/data/noticed-Fix_2.x"
  printf 'Noticed: the drain double-prints\n' > "$home/data/noticed-Fix_2.x/notes.md"
  out=$(noticed "$home" collect noticed-Fix_2.x)
  assert_equals "recorded: noticed-left-by-noticed-fix-2-x (the Noticed line in noticed-Fix_2.x/notes.md)" "$out" \
    "a task id starting noticed- was not recorded under its left-by slug"
  assert_equals "" "$(noticed "$home" collect quiet-1)" "a task with nothing left printed something"
  noticed "$home" collect .. >/dev/null 2>&1 && fail "collect read outside the task's own records"
  pass "collect records the end-of-task noticed line and files the idea line once each, and a report's none settles its label"
}

# Two collected rows once could not be spawned: a task working a collected row
# left its own Noticed line, and the nested id passed fm-spawn's 64 characters.
test_collect_ids_stay_spawnable_and_name_a_repo() {
  local home out id nested long tab=$'\t'
  home=$(make_home collect-ids)
  nested=noticed-left-by-noticed-left-by-noticed-supervision-host-suites-ci-flake
  long=noticed-skills-mattpocock-refresh-hardcoded-nixos-path
  for id in "$nested" "$long" noticed-left-by-ship-1; do
    mkdir -p "$home/data/$id"
    printf 'Noticed: %s saw a second problem\n' "$id" > "$home/data/$id/notes.md"
  done
  out=$(noticed "$home" collect "$nested") || fail "collect refused a nested task id: $out"
  id=$(printf '%s' "$out" | sed -E 's/^recorded: ([^ ]+) .*/\1/')
  case "$id" in noticed-left-by-noticed-supervision-host-suites-ci-flake-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *) fail "a nested task id was not stripped to one left-by and a hash: $out" ;; esac
  bash -c '. "$1/bin/fm-pr-lib.sh" && fm_task_id_creation_valid "$2"' _ "$ROOT" "$id" \
    || fail "the nested row's id $id is not a spawnable task id"
  assert_equals "recorded: $id (the Noticed line in $nested/notes.md)" "$(noticed "$home" collect "$nested")" \
    "a second collect of the nested task did not find the same sighting"
  out=$(noticed "$home" collect "$long") || fail "collect refused a long task id: $out"
  id=$(printf '%s' "$out" | sed -E 's/^recorded: ([^ ]+) .*/\1/')
  assert_equals 64 "${#id}" "a long task id was not capped at 64 characters: $id"
  bash -c '. "$1/bin/fm-pr-lib.sh" && fm_task_id_creation_valid "$2"' _ "$ROOT" "$id" \
    || fail "the long row's id $id is not a spawnable task id"
  # A task working a collected row files beside it, never into it.
  out=$(noticed "$home" collect noticed-left-by-ship-1)
  case "$out" in "recorded: noticed-left-by-ship-1-"*) ;; *) fail "a nested short id folded into its parent row: $out" ;; esac
  # The repo a line names wins over the task's project, and the token leaves the line.
  mkdir -p "$home/data/ship-2"
  printf 'Noticed: [repo=business] shelf cover reads long\nIdea: tidy the board\n' > "$home/data/ship-2/notes.md"
  noticed "$home" collect ship-2 --repo apps >/dev/null || fail "collect with --repo failed"
  noticed "$home" sightings | grep -qxF "noticed-left-by-ship-2${tab}2026-10-27${tab}ship-2${tab}data/ship-2/notes.md${tab}shelf cover reads long${tab}business" \
    || fail "the Noticed line's sighting does not carry the repo it named, without the token: $(noticed "$home" sightings)"
  assert_contains "$(tasks "$home" show idea-left-by-ship-2 --full)" "repo: apps" \
    "a line naming no repo did not take the task's project"
  # A project a row's repo cannot name still files its lines, with no repo.
  mkdir -p "$home/data/ship-3"
  printf 'Noticed: the site build is slow\n' > "$home/data/ship-3/notes.md"
  noticed "$home" collect ship-3 --repo .github >/dev/null || fail "collect refused a dot-named project"
  noticed "$home" sightings | grep -qxF "noticed-left-by-ship-3${tab}2026-10-27${tab}ship-3${tab}data/ship-3/notes.md${tab}the site build is slow${tab}" \
    || fail "the dot-named project's line was not recorded with no repo: $(noticed "$home" sightings)"
  # A line naming a repo the field cannot carry has none, and the token goes.
  mkdir -p "$home/data/ship-4"
  printf 'Noticed: [repo=.github] the badge is stale\n' > "$home/data/ship-4/notes.md"
  noticed "$home" collect ship-4 --repo apps >/dev/null || fail "collect refused a line naming a dot repo"
  noticed "$home" sightings | grep -qxF "noticed-left-by-ship-4${tab}2026-10-27${tab}ship-4${tab}data/ship-4/notes.md${tab}the badge is stale${tab}" \
    || fail "a line naming an unusable repo was not recorded with none and without the token: $(noticed "$home" sightings)"
  # A collected row's similar hint searches every repo: an apps task can file
  # an idea an open firstmate row already names.
  noticed "$home" file idea review-gate-retry --title "retry fm-code-review.sh" --why "x" --from t1 \
    --repo firstmate --evidence "bin/fm-code-review.sh:40" >/dev/null 2>&1 || fail "could not file the firstmate row"
  mkdir -p "$home/data/lp-slice"
  printf 'Idea: make bin/fm-code-review.sh retry once\n' > "$home/data/lp-slice/notes.md"
  noticed "$home" collect lp-slice --repo apps > /dev/null 2> "$home/collect-hint.err" || fail "the apps collect failed"
  assert_grep "similar: idea-review-gate-retry also names bin/fm-code-review.sh" "$home/collect-hint.err" \
    "a collected row's hint did not search the other repo"
  pass "collect ids stay spawnable, never fold into the row the task worked, and carry a repo"
}

# A line collect cannot file is printed unfiled, with the exit status saying
# so, so the teardown that called it can warn instead of losing it.
test_collect_names_a_line_it_could_not_file() {
  local home out rc=0
  home=$(make_home collect-unfiled)
  mkdir -p "$home/data/ship-1"
  printf 'Noticed: Thor printer offline\n' > "$home/data/ship-1/notes.md"
  mkdir -p "$home/state/noticed"
  : > "$home/state/noticed/sightings.tsv"
  chmod a-w "$home/data/backlog.md" "$home/data" "$home/state/noticed/sightings.tsv"
  out=$(noticed "$home" collect ship-1 --repo apps 2>/dev/null) || rc=$?
  chmod u+w "$home/data" "$home/data/backlog.md" "$home/state/noticed/sightings.tsv"
  expect_code 1 "$rc" "collect did not report the line it could not file"
  assert_equals "unfiled: Noticed: [repo=apps] Thor printer offline (ship-1/notes.md)" "$out" \
    "the line collect could not file was not printed with its repo"
  pass "collect prints a line it could not file and exits 1"
}

# A collected Noticed line is recorded once as a first sighting; filing its
# slug again (firstmate's match of a second sighting) files the row, which
# carries the first sighting, and a row that exists takes later collects.
test_a_noticed_line_is_a_row_on_its_second_sighting() {
  local home out tab=$'\t'
  home=$(make_home second-sighting)
  mkdir -p "$home/data/ship-1" "$home/data/ship-3"
  printf 'Noticed: Thor printer offline\n' > "$home/data/ship-1/notes.md"
  out=$(noticed "$home" collect ship-1 --repo apps)
  assert_equals "recorded: noticed-left-by-ship-1 (the Noticed line in ship-1/notes.md)" "$out" \
    "a first sighting was not recorded"
  tasks "$home" show noticed-left-by-ship-1 >/dev/null 2>&1 && fail "a first sighting became a backlog row"
  noticed "$home" collect ship-1 --repo apps >/dev/null
  assert_equals "noticed-left-by-ship-1${tab}2026-10-27${tab}ship-1${tab}data/ship-1/notes.md${tab}Thor printer offline${tab}apps" \
    "$(noticed "$home" sightings)" "the sightings list is not the one recorded sighting"
  out=$(noticed "$home" file noticed left-by-ship-1 --title "Thor printer offline" --why "labels stall again" \
    --from ship-2 --evidence data/ship-2/notes.md)
  assert_equals "filed: noticed-left-by-ship-1" "$out" "the second sighting did not file the row"
  out=$(tasks "$home" show noticed-left-by-ship-1 --full)
  case "$out" in
    *"First seen 2026-10-27 by ship-1: Thor printer offline (data/ship-1/notes.md)"*) ;;
    *) fail "the row does not carry its first sighting: $out" ;;
  esac
  case "$out" in *"held: yes"*) fail "a second sighting was held for the captain: $out" ;; esac
  assert_contains "$out" "repo: apps" "the second sighting did not take the repo its first one recorded"
  assert_equals "" "$(noticed "$home" sightings)" "the filed sighting was not dropped from the list"
  out=$(noticed "$home" collect ship-1)
  assert_equals "matched: noticed-left-by-ship-1 (the Noticed line in ship-1/notes.md)" "$out" \
    "a collect after the row exists did not match it"
  printf 'Noticed: the drain double-prints\n' > "$home/data/ship-3/notes.md"
  noticed "$home" collect ship-3 >/dev/null
  assert_equals "dropped: noticed-left-by-ship-3
absent: noticed-left-by-ship-9" "$(noticed "$home" sightings --drop noticed-left-by-ship-3 noticed-left-by-ship-9)" \
    "sightings --drop did not forget the named sighting"
  assert_equals "" "$(noticed "$home" sightings)" "a dropped sighting is still listed"
  pass "a collected noticed line is a first sighting until its slug is filed again, which files the row carrying it"
}

# An idea collect added but could not put in intake is named, since an unheld
# idea is work anything could dispatch without his word.
test_collect_names_an_idea_it_added_but_could_not_hold() {
  local home out rc=0 bin
  home=$(make_home collect-unheld)
  bin="$ROOT/bin"
  fake_tasks_axi "$home" hold
  mkdir -p "$home/data/ship-1"
  printf 'Idea: cache the fee table weekly\n' > "$home/data/ship-1/notes.md"
  out=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_NOTICED_NOW=2026-10-27 "$bin/fm-noticed.sh" collect ship-1 2>/dev/null) || rc=$?
  expect_code 1 "$rc" "collect did not report the idea it could not hold"
  assert_equals "unfiled: Idea: cache the fee table weekly (ship-1/notes.md)" \
    "$out" "the idea whose hold failed was not printed as unfiled"
  tasks "$home" show idea-left-by-ship-1 >/dev/null 2>&1 \
    && fail "the idea row whose hold failed was left open and unheld"
  # A row file could not take back again is named, since an unheld idea is
  # work anything could dispatch without his word.
  fake_tasks_axi "$home" hold rm
  rc=0
  out=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_NOTICED_NOW=2026-10-27 "$bin/fm-noticed.sh" collect ship-1 2>/dev/null) || rc=$?
  expect_code 1 "$rc" "collect did not report the idea it could not hold or take back"
  assert_equals "unfiled: Idea: cache the fee table weekly (ship-1/notes.md; idea-left-by-ship-1 was added but not put in intake: file it again before anything dispatches)" \
    "$out" "the unheld idea row was not named"
  pass "collect takes back an idea row it added but could not hold, and names one it could not take back"
}

# fake_tasks_axi <home> <verb>...: tasks-axi fails each named verb, except a
# help read, and runs every other call for real.
fake_tasks_axi() {
  local home=$1 real
  shift
  real=$(PATH=${PATH#"$home/fakebin:"} command -v tasks-axi)
  {
    printf '#!/usr/bin/env bash\n'
    # shellcheck disable=SC2016 # positional params expand in the fake's own shell.
    printf 'case " $* " in *" --help "*) ;; *) case "$1" in %s) echo "fake: $1 failed" >&2; exit 1 ;; esac ;; esac\n' "$(IFS='|'; printf '%s' "$*")"
    printf 'exec %q "$@"\n' "$real"
  } > "$home/fakebin/tasks-axi"
  chmod +x "$home/fakebin/tasks-axi"
}

# A hold that fails after the add leaves no open, unheld (dispatchable) idea:
# the row is taken back, and a later filing starts fresh and holds it.
test_an_idea_whose_hold_fails_is_not_left_unheld() {
  local home out rc=0 err
  home=$(make_home hold-fails)
  fake_tasks_axi "$home" hold
  err=$(noticed "$home" file idea fee-cache --title "Cache the fee table" --why "fewer API calls" --from t1 2>&1 >/dev/null) || rc=$?
  expect_code 1 "$rc" "a filing whose hold failed did not fail"
  assert_contains "$err" "idea-fee-cache" "the failure does not name the row"
  tasks "$home" show idea-fee-cache >/dev/null 2>&1 \
    && fail "a failed hold left idea-fee-cache open and unheld"
  rm -f "$home/fakebin/tasks-axi"
  out=$(noticed "$home" file idea fee-cache --title "Cache the fee table" --why "fewer API calls" --from t2) \
    || fail "the idea could not be filed again: $out"
  assert_equals "filed: idea-fee-cache" "$out" "the idea was not filed fresh after its failed hold"
  assert_contains "$(tasks "$home" show idea-fee-cache)" "held: yes" "the refiled idea is not held"
  pass "an idea whose hold fails is taken back, not left open and unheld"
}

# An open idea that was never held (an older failed hold left it so) is held
# when filed again; one the captain released is never held again.
test_a_refiled_idea_is_held_only_when_never_held() {
  local home out rc=0 err show
  home=$(make_home refile-hold)
  tasks "$home" add idea-fee-cache "Cache the fee table" --kind idea --body "Idea 2026-10-26 by t1: Cache the fee table" >/dev/null \
    || fail "could not add the never-held fixture"
  out=$(noticed "$home" file idea fee-cache --title "Cache the fee table" --why "fewer API calls" --from t2) \
    || fail "a never-held idea could not be filed again: $out"
  assert_equals "matched: idea-fee-cache (put it in intake: no hold had landed)" "$out" "a never-held idea was not held on refile"
  show=$(tasks "$home" show idea-fee-cache --full)
  assert_contains "$show" "held: yes" "a refiled never-held idea is still unheld"
  assert_contains "$show" 'hold_reason: "intake: waits for the Monday triage"' "the refiled idea is not in intake"
  assert_contains "$show" "Seen again 2026-10-27 by t2: fewer API calls" "the refile's evidence was not attached"
  # The repair records the filing, so the idea is never re-asked once answered and archived.
  owner_tasks "$home" "done" idea-fee-cache >/dev/null || fail "could not close the repaired fixture"
  printf '%s\n' 'backend = "markdown"' '[markdown]' 'path = "data/backlog.md"' \
    'archive = "data/done-archive.md"' 'done_keep = 0' > "$home/.tasks.toml"
  tasks "$home" prune >/dev/null || fail "could not archive the repaired fixture"
  out=$(noticed "$home" file idea fee-cache --title "Cache the fee table" --why "fewer API calls" --from t3)
  assert_equals "skipped: idea-fee-cache (answered earlier)" "$out" "a repaired idea was asked again once archived"

  # A never-held idea already in flight is left to its work.
  tasks "$home" add idea-running "Running idea" --kind idea --body "Idea 2026-10-26 by t1: Running idea" >/dev/null \
    || fail "could not add the in-flight fixture"
  tasks "$home" start idea-running >/dev/null || fail "could not start the in-flight fixture"
  out=$(noticed "$home" file idea running --title "Running idea" --why "seen" --from t2) \
    || fail "an in-flight idea could not take new evidence: $out"
  assert_equals "matched: idea-running" "$out" "an in-flight idea was not matched as it is"
  assert_contains "$(tasks "$home" show idea-running)" "held: no" "an in-flight idea was held mid-work"

  # Released by the captain: matched, and never held again.
  noticed "$home" file idea bundle-slow --title "Bundle slow movers" --why "frees cash" --from t1 >/dev/null \
    || fail "could not file the released fixture"
  noticed "$home" answer idea-bundle-slow build --words "Do it" >/dev/null || fail "could not answer the fixture"
  printf 'Do it\n' > "$home/answer.txt"
  out=$(noticed "$home" file idea bundle-slow --title "Bundle slow movers" --why "still frees cash" --from t2) \
    || fail "a released idea could not take new evidence: $out"
  assert_equals "matched: idea-bundle-slow" "$out" "a released idea was not matched"
  assert_contains "$(tasks "$home" show idea-bundle-slow)" "held: no" "a released idea was held again"
  # A first read that fails sends a filing with no record of the slug to add,
  # which finds the released row: it is still never held.
  tasks "$home" add idea-direct "Direct idea" --kind idea --body "Idea 2026-10-26 by t1: Direct idea" >/dev/null \
    || fail "could not add the unrecorded fixture"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" hold idea-direct --kind reversible \
    --reason "Idea" >/dev/null || fail "could not hold the unrecorded fixture"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" answer idea-direct \
    --decision-file "$home/answer.txt" --release >/dev/null || fail "could not release the unrecorded fixture"
  {
    printf '#!/usr/bin/env bash\n'
    # shellcheck disable=SC2016 # positional params expand in the fake's own shell.
    printf 'if [ "$1" = show ] && [ ! -e %q ]; then : > %q; exit 1; fi\n' "$home/show-failed" "$home/show-failed"
    printf 'exec %q "$@"\n' "$(command -v tasks-axi)"
  } > "$home/fakebin/tasks-axi"
  chmod +x "$home/fakebin/tasks-axi"
  rc=0
  err=$(noticed "$home" file idea direct --title "Direct idea" --why "again" --from t3 2>&1 >/dev/null) || rc=$?
  rm -f "$home/fakebin/tasks-axi"
  expect_code 1 "$rc" "a filing that could not read a released idea did not fail"
  assert_contains "$err" "idea-direct was already there" "the failure does not say the row was already there"
  assert_contains "$(tasks "$home" show idea-direct)" "held: no" "a released idea the first read missed was held again"

  # A deferral whose date passed reads unheld but is still his call: left as it is.
  noticed "$home" file idea dated --title "Dated idea" --why "later" --from t1 >/dev/null \
    || fail "could not file the dated fixture"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" hold idea-dated --kind reversible \
    --reason "revisit" --until 2026-01-01 >/dev/null || fail "could not date the fixture's hold"
  out=$(noticed "$home" file idea dated --title "Dated idea" --why "again" --from t2) \
    || fail "a past-dated idea could not take new evidence: $out"
  assert_equals "matched: idea-dated" "$out" "a past-dated idea was not matched"
  show=$(tasks "$home" show idea-dated --full)
  assert_contains "$show" "hold_until: 2026-01-01" "a past-dated idea lost its deferral"
  assert_contains "$show" "[reversible] revisit" "a past-dated idea was re-held with a new reason"

  # An intake row lifted with no answer of his recorded is no build of his,
  # so a refile puts it back in intake.
  noticed "$home" file idea lifted --title "Lifted idea" --why "first" --from t1 >/dev/null \
    || fail "could not file the lifted fixture"
  FM_TASKS_AXI_CALLER=fm-noticed tasks "$home" unhold idea-lifted >/dev/null || fail "could not lift the fixture"
  out=$(noticed "$home" file idea lifted --title "Lifted idea" --why "again" --from t2) \
    || fail "an idea lifted with no answer could not be filed again: $out"
  assert_equals "matched: idea-lifted (put it in intake: no hold had landed)" "$out" "a lifted unanswered idea was not put back in intake"
  # A captain hold of an older filing, unheld with no recorded answer: the
  # record cannot tell a failed hold from a release, so the filing fails
  # loudly and holds nothing.
  tasks "$home" add idea-bare "Bare idea" --kind idea --body "Idea 2026-10-26 by t1: Bare idea" >/dev/null \
    || fail "could not add the bare-unhold fixture"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" hold idea-bare --kind reversible \
    --reason "Idea" >/dev/null || fail "could not hold the bare-unhold fixture"
  owner_tasks "$home" unhold idea-bare >/dev/null || fail "could not unhold the fixture"
  err=$(noticed "$home" file idea bare --title "Bare idea" --why "again" --from t2 2>&1 >/dev/null) || rc=$?
  expect_code 1 "$rc" "an unheld idea with a hold record and no answer was matched quietly"
  assert_contains "$err" "idea-bare" "the refusal does not name the row"
  assert_contains "$(tasks "$home" show idea-bare)" "held: no" "an idea that may have been released was held again"
  assert_contains "$(tasks "$home" show idea-bare --full)" "Seen again 2026-10-27 by t2: again" \
    "the refused refile dropped its evidence"
  pass "a refiled idea is held when it never was, and never when the captain may have released it"
}

test_close_settles_an_item_and_list_keeps_answered_ones() {
  local home out
  home=$(make_home close)
  noticed "$home" file noticed canary-red --title "Canary red" --why "packet" --from t1 >/dev/null
  noticed "$home" file noticed printer-down --title "Printer offline" --why "labels" --from t1 --call ruling >/dev/null
  out=$(noticed "$home" close noticed-canary-red --evidence "business PR 431 fixed the packet check")
  assert_equals "closed: noticed-canary-red" "$out" "close did not report the item"
  assert_contains "$(tasks "$home" show noticed-canary-red --full)" "Settled 2026-10-27: business PR 431 fixed" \
    "the evidence was not recorded"
  assert_contains "$(tasks "$home" show noticed-canary-red)" "state: done" "the item is still open"
  assert_equals "noticed-printer-down	noticed	Printer offline" "$(noticed "$home" unseen)" \
    "a closed item stayed on the unseen list"
  noticed "$home" answer noticed-printer-down build --words "Fix it" >/dev/null || fail "could not answer the fixture"
  assert_contains "$(noticed "$home" list noticed)" "noticed-printer-down" "an answered, released item left the list"
  pass "close settles an item with its evidence and unseen entry, and list keeps answered items"
}

test_a_fix_on_its_own_waits_for_the_triage() {
  local home out drain
  home=$(make_home fixed)
  noticed "$home" file noticed stale-doc --title "Stale setup doc" --why "new hosts misconfigure" --from t1 >/dev/null
  out=$(noticed "$home" close noticed-stale-doc --evidence "rewrote the setup steps" --fixed \
    --pr https://github.com/o/r/pull/7) || fail "close --fixed refused a noticed item: $out"
  assert_equals "closed: noticed-stale-doc" "$out" "close --fixed did not report the item"
  assert_contains "$(tasks "$home" show noticed-stale-doc --full)" \
    "Settled 2026-10-27: rewrote the setup steps (https://github.com/o/r/pull/7) Fixed by firstmate on its own." \
    "the fix, its PR and who fixed it were not recorded"
  assert_equals "noticed-stale-doc	fixed	Stale setup doc - rewrote the setup steps (https://github.com/o/r/pull/7)" \
    "$(noticed "$home" unseen)" "the fix is not listed for the Monday triage"
  drain=$(run_drain "$home") || fail "the drain failed with a fix listed"
  assert_not_contains "$drain" "NOTICED" "a fix on its own interrupted the captain"
  assert_equals "shown: noticed-stale-doc" "$(noticed "$home" shown noticed-stale-doc)" "the triage could not mark the fix"
  assert_equals "" "$(noticed "$home" unseen)" "a reported fix stayed listed"

  noticed "$home" file noticed stale-doc --title "Stale setup doc" --why "still wrong" --from t2 >/dev/null
  noticed "$home" close noticed-stale-doc --evidence "second fix" --fixed --pr https://github.com/o/r/pull/8 >/dev/null
  out=$(noticed "$home" file noticed stale-doc --title "Stale setup doc" --why "broken again" --from t3 --call ruling)
  assert_equals "reopened: noticed-stale-doc" "$out" "a problem back after a fix on its own was not reopened"
  assert_equals "noticed-stale-doc	noticed	Stale setup doc" "$(noticed "$home" unseen)" \
    "a problem back after its fix is still reported as fixed"

  noticed "$home" file noticed refunds --title "Refunds failing" --why "customers unpaid" --from t1 --now >/dev/null
  noticed "$home" close noticed-refunds --evidence "retried the refunds" --fixed --pr https://github.com/o/r/pull/9 >/dev/null
  assert_contains "$(noticed "$home" unseen)" "noticed-refunds	now	Refunds failing" \
    "closing an urgent item before he was told dropped it from the drain"

  noticed "$home" file noticed printer --title "Printer offline" --why "labels" --from t1 >/dev/null
  noticed "$home" close noticed-printer --evidence x --fixed >/dev/null 2>&1 && fail "a fix on its own was recorded without its PR"
  assert_contains "$(tasks "$home" show noticed-printer)" "state: queued" "a refused close still closed the item"
  noticed "$home" file idea faster --title a --why b --from t1 >/dev/null
  noticed "$home" close idea-faster --evidence x --fixed --pr https://github.com/o/r/pull/1 >/dev/null 2>&1 \
    && fail "an idea was closed as fixed on its own"
  assert_contains "$(tasks "$home" show idea-faster)" "state: queued" "a refused close still closed the idea"
  pass "a fix firstmate makes on its own needs its PR, waits for the Monday triage, gives way to a recurrence, and never hides an untold urgent item"
}

# Rule 1 of 2026-11-11, enforced as the default on 2026-11-17: a noticed item
# is the fleet's own work unless --call names the call it needs from him, and
# reaches him only in the Monday "Handled for you" list once fixed or dropped.
test_a_routine_item_is_never_held_for_him() {
  local home out show
  home=$(make_home routine)
  out=$(noticed "$home" file noticed lint-drift --title "Lint config drifted" --why "CI may pass bad code" \
    --from t1 --repo firstmate) || fail "file refused a noticed item: $out"
  assert_equals "filed: noticed-lint-drift" "$out" "file did not report the routine item"
  show=$(tasks "$home" show noticed-lint-drift --full)
  assert_not_contains "$show" "held: yes" "a noticed item with no --call was held for the captain"
  assert_contains "$show" "Routine: firstmate fixes or drops this on its own." "the routine item does not say so"
  assert_equals fleet "$(tasks "$home" owner noticed-lint-drift)" "a routine item is not the fleet's"
  assert_equals "" "$(noticed "$home" unseen)" "a routine item waits to be shown before it is handled"
  out=$(noticed "$home" file noticed lint-drift --title "Lint config drifted" --why "seen again" --from t2)
  assert_equals "matched: noticed-lint-drift" "$out" "a routine item filed again was not matched"
  assert_not_contains "$(tasks "$home" show noticed-lint-drift --full)" "held: yes" "a routine item filed again was held"
  # A ship's teardown may close the row before firstmate records the fix.
  owner_tasks "$home" "done" noticed-lint-drift >/dev/null || fail "could not close the routine row"
  out=$(noticed "$home" close noticed-lint-drift --evidence "pinned the lint config" --fixed \
    --pr https://github.com/o/r/pull/3) || fail "close --fixed refused a row already closed: $out"
  assert_equals "noticed-lint-drift	fixed	Lint config drifted - pinned the lint config (https://github.com/o/r/pull/3)" \
    "$(noticed "$home" unseen)" "a routine fix is not listed for the Monday triage"
  noticed "$home" shown noticed-lint-drift >/dev/null
  # Older callers still pass --routine; it files the same routine row.
  out=$(noticed "$home" file noticed dead-link --title "Dead doc link" --why "readers get lost" --from t1 --routine) \
    || fail "file refused the old --routine flag: $out"
  assert_equals "filed: noticed-dead-link" "$out" "file --routine did not report the item"
  assert_not_contains "$(tasks "$home" show noticed-dead-link --full)" "held: yes" "file --routine held the item"
  assert_equals fleet "$(tasks "$home" owner noticed-dead-link)" "file --routine did not give the item to the fleet"
  out=$(noticed "$home" close noticed-dead-link --evidence "the page was retired on purpose" --dropped) \
    || fail "close --dropped refused: $out"
  assert_equals "noticed-dead-link	dropped	Dead doc link - the page was retired on purpose" \
    "$(noticed "$home" unseen)" "a drop on its own is not listed for the Monday triage"
  assert_contains "$(tasks "$home" show noticed-dead-link --full)" "Dropped by firstmate on its own." "the drop was not recorded"
  noticed "$home" close noticed-dead-link --evidence x --fixed --dropped --pr https://github.com/o/r/pull/4 >/dev/null 2>&1 \
    && fail "close accepted --fixed with --dropped"
  noticed "$home" file idea quicker --title a --why b --from t1 --routine >/dev/null 2>&1 \
    && fail "an idea was filed routine"
  out=$(noticed "$home" file noticed dead-link --title "Dead doc link" --why "back" --from t3)
  assert_equals "reopened: noticed-dead-link" "$out" "a routine item back after its drop was not reopened"
  assert_not_contains "$(tasks "$home" show noticed-dead-link --full)" "held: yes" "a reopened routine item was held"
  assert_equals "" "$(noticed "$home" unseen)" "a reopened routine item still reads as dropped"
  noticed "$home" close noticed-dead-link --evidence "settled" >/dev/null
  out=$(noticed "$home" file noticed dead-link --title "Dead doc link" --why "now it needs a ruling" --from t4 --call ruling)
  assert_equals "reopened: noticed-dead-link" "$out" "a routine item back with --call was not reopened"
  assert_contains "$(tasks "$home" show noticed-dead-link --full)" "(call: ruling)" "a routine item back with --call was not held"
  assert_contains "$(noticed "$home" unseen)" "noticed-dead-link	noticed	Dead doc link" \
    "a routine item back with --call does not wait for the Monday triage"
  assert_contains "$(tasks "$home" show noticed-dead-link --full)" "Into intake for the Monday triage (call: ruling)." \
    "a routine item back with --call does not say in its body that it is in intake now"
  # An open routine item that turns out to need his call is held when filed again with --call.
  noticed "$home" file noticed slow-sync --title "Slow sync" --why "lag" --from t1 >/dev/null
  out=$(noticed "$home" file noticed slow-sync --title "Slow sync" --why "needs new machinery" --from t2 --call machinery)
  assert_equals "matched: noticed-slow-sync" "$out" "an open routine item filed with --call was not matched"
  show=$(tasks "$home" show noticed-slow-sync --full)
  assert_contains "$show" "held: yes" "an open routine item filed with --call was not held"
  assert_contains "$show" "(call: machinery)" "the new hold does not name its call"
  assert_contains "$show" "Into intake for the Monday triage 2026-10-27 (call: machinery)." "the body does not say the row is in intake now"
  assert_contains "$(noticed "$home" unseen)" "noticed-slow-sync	noticed	Slow sync" \
    "an open routine item held with --call does not wait for the Monday triage"
  noticed "$home" file noticed held-once --title "Held once" --why "first" --from t1 --call retire >/dev/null
  noticed "$home" close noticed-held-once --evidence "settled" >/dev/null
  out=$(noticed "$home" file noticed held-once --title "Held once" --why "back" --from t2) \
    || fail "a held item back as routine could not be reopened: $out"
  assert_equals "reopened: noticed-held-once (lifted its earlier intake hold)" "$out" \
    "a held item back as routine does not say its old intake hold was lifted"
  assert_contains "$(tasks "$home" show noticed-held-once --full)" "Its earlier intake hold was lifted; it is routine now." \
    "the body does not record the lifted intake hold"
  assert_not_contains "$(tasks "$home" show noticed-held-once --full)" "held: yes" "a routine recurrence kept its old intake hold"
  assert_equals fleet "$(tasks "$home" owner noticed-held-once)" "a routine recurrence is not the fleet's"
  # A captain hold an older filing left is lifted the same way, naming its stamp.
  tasks "$home" add noticed-held-before "Held before" --kind noticed --body "Noticed 2026-10-20 by t1: Held before" >/dev/null \
    || fail "could not add the captain-held fixture"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-captain-hold.sh" hold noticed-held-before --kind reversible --reason "Noticed by t1 on 2026-10-20 (call: retire): Held before" >/dev/null \
    || fail "could not hold the captain-held fixture"
  noticed "$home" close noticed-held-before --evidence "settled" >/dev/null
  out=$(noticed "$home" file noticed held-before --title "Held before" --why "back" --from t2) \
    || fail "a captain-held item back as routine could not be reopened: $out"
  assert_equals "reopened: noticed-held-before (lifted its earlier captain hold)" "$out" \
    "a captain-held item back as routine does not say its old hold was lifted"
  tasks "$home" show noticed-held-before --full \
    | grep -Eq 'Its earlier captain hold, set [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z, was lifted; it is routine now\.' \
    || fail "the body does not record the lifted hold and its hold-set stamp"
  assert_not_contains "$(tasks "$home" show noticed-held-before --full)" "held: yes" "a routine recurrence kept its old captain hold"
  # A dated hold whose date has passed reads unheld but still carries its kind.
  noticed "$home" file noticed held-dated --title "Held dated" --why "first" --from t1 --call machinery >/dev/null
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-captain-hold.sh" hold noticed-held-dated --reason "later" --until 2026-01-01 >/dev/null \
    || fail "could not date the hold"
  noticed "$home" close noticed-held-dated --evidence "settled" >/dev/null
  out=$(noticed "$home" file noticed held-dated --title "Held dated" --why "back" --from t2) \
    || fail "a past-dated held item back as routine could not be reopened: $out"
  assert_equals fleet "$(tasks "$home" owner noticed-held-dated)" "a past-dated routine recurrence is not the fleet's"
  pass "a noticed item is routine by default, --routine still files it so, and only --call holds it for him"
}

# An open noticed row filed again with --call is held only when its record
# shows no hold or answer ever landed: one the captain released, or whose
# deferral date passed, stays as he left it.
test_a_call_refile_holds_only_a_row_never_held() {
  local home out rc=0 err show
  home=$(make_home call-refile)
  # Released by the captain: matched, and never held again.
  noticed "$home" file noticed printer-down --title "Printer offline" --why "labels" --from t1 --call ruling >/dev/null \
    || fail "could not file the released fixture"
  noticed "$home" answer noticed-printer-down build --words "Fix it" >/dev/null || fail "could not answer the fixture"
  out=$(noticed "$home" file noticed printer-down --title "Printer offline" --why "still offline" --from t2 --call ruling \
    2>"$home/released.err") || fail "a released --call item could not take new evidence: $out"
  assert_equals "matched: noticed-printer-down" "$out" "a released --call item was not matched"
  assert_grep "noticed-printer-down records the captain's answer, which still stands, so --call did not hold it again" \
    "$home/released.err" "a --call that held nothing did not say why"
  show=$(tasks "$home" show noticed-printer-down --full)
  assert_contains "$show" "held: no" "a --call item the captain released was held again"
  assert_contains "$show" "Seen again 2026-10-27 by t2: still offline" "the refile's evidence was not attached"
  assert_not_contains "$show" "Held for the captain 2026-10-27" "a released --call item says it is held again"

  # A deferral whose date passed reads unheld but is still his call: left as it is.
  noticed "$home" file noticed held-dated --title "Held dated" --why "first" --from t1 --call machinery >/dev/null \
    || fail "could not file the dated fixture"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-captain-hold.sh" hold noticed-held-dated --reason "revisit" --until 2026-01-01 >/dev/null \
    || fail "could not date the hold"
  out=$(noticed "$home" file noticed held-dated --title "Held dated" --why "again" --from t2 --call ruling \
    2>"$home/dated.err") || fail "a past-dated --call item could not take new evidence: $out"
  assert_equals "matched: noticed-held-dated" "$out" "a past-dated --call item was not matched"
  assert_grep "noticed-held-dated is his call deferred to a date that has passed, so --call left his deferral as it is" \
    "$home/dated.err" "a --call that left a lapsed deferral did not say why"
  show=$(tasks "$home" show noticed-held-dated --full)
  assert_contains "$show" "hold_until: 2026-01-01" "a past-dated --call item lost its deferral"
  assert_contains "$show" "revisit" "a past-dated --call item lost its deferral's reason"
  assert_not_contains "$show" "(call: ruling)" "a past-dated --call item was re-held with the refile's call"

  # Held for the captain once and unheld with no recorded answer: the record
  # cannot tell a failed hold from a release, so the filing fails loudly and
  # holds nothing.
  legacy_call "$home" bare retire "Bare call" || fail "could not file the bare-unhold fixture"
  owner_tasks "$home" unhold noticed-bare >/dev/null || fail "could not unhold the fixture"
  err=$(noticed "$home" file noticed bare --title "Bare call" --why "again" --from t2 --call retire --now 2>&1 >/dev/null) || rc=$?
  expect_code 1 "$rc" "an unheld --call item with a hold record and no answer was matched quietly"
  assert_contains "$err" "noticed-bare" "the refusal does not name the row"
  show=$(tasks "$home" show noticed-bare --full)
  assert_contains "$show" "held: no" "a --call item that may have been released was held again"
  assert_contains "$show" "Seen again 2026-10-27 by t2: again" "the refused refile dropped its evidence"
  assert_contains "$(noticed "$home" unseen)" "noticed-bare	now	Bare call" "the refused refile dropped its --now"

  # A hold the routine reopen lifted is no hold of his: --call holds the row again.
  noticed "$home" file noticed lifted --title "Lifted call" --why "first" --from t1 --call retire >/dev/null \
    || fail "could not file the lifted fixture"
  noticed "$home" close noticed-lifted --evidence "settled" >/dev/null
  noticed "$home" file noticed lifted --title "Lifted call" --why "back" --from t2 >/dev/null \
    || fail "could not reopen the lifted fixture as routine"
  noticed "$home" file noticed lifted --title "Lifted call" --why "Its earlier captain hold came up again" --from t3 >/dev/null \
    || fail "could not add evidence to the lifted fixture"
  out=$(noticed "$home" file noticed lifted --title "Lifted call" --why "needs him again" --from t3 --call ruling) \
    || fail "a --call refile after a lifted hold failed: $out"
  assert_equals "matched: noticed-lifted" "$out" "a --call refile after a lifted hold was not matched"
  show=$(tasks "$home" show noticed-lifted --full)
  assert_contains "$show" "held: yes" "a --call refile after a lifted hold did not hold the row"
  assert_contains "$show" "(call: ruling)" "the hold after a lifted hold does not name its call"
  assert_contains "$(noticed "$home" unseen)" "noticed-lifted	noticed	Lifted call" \
    "the hold after a lifted hold does not wait for the Monday triage"
  # Back in intake after the lift and then answered: his answer stands.
  noticed "$home" answer noticed-lifted build --words "Go" >/dev/null || fail "could not answer the lifted fixture"
  out=$(noticed "$home" file noticed lifted --title "Lifted call" --why "again" --from t4 --call ruling 2>/dev/null) \
    || fail "a released row after a lift could not take new evidence: $out"
  assert_contains "$(tasks "$home" show noticed-lifted)" "held: no" "a row released after a lift was held again"
  # A captain hold a routine reopen lifted, then intake, then lifted bare with
  # no answer of his: no answer is recorded, so --call puts it in intake again.
  legacy_call "$home" lifted-bare retire "Lifted bare" || fail "could not file the lifted-bare fixture"
  noticed "$home" close noticed-lifted-bare --evidence "settled" >/dev/null
  noticed "$home" file noticed lifted-bare --title "Lifted bare" --why "back" --from t2 >/dev/null
  noticed "$home" file noticed lifted-bare --title "Lifted bare" --why "held" --from t3 --call ruling >/dev/null \
    || fail "could not put the lifted-bare fixture in intake"
  FM_TASKS_AXI_CALLER=fm-noticed tasks "$home" unhold noticed-lifted-bare >/dev/null || fail "could not unhold the lifted-bare fixture"
  out=$(noticed "$home" file noticed lifted-bare --title "Lifted bare" --why "again" --from t4 --call ruling 2>&1) \
    || fail "a row lifted bare from intake was refused: $out"
  assert_contains "$(tasks "$home" show noticed-lifted-bare)" "held: yes" "a row lifted bare from intake was not put back"
  # Held by hand after the lift and then unheld bare: the lift cleared an
  # older hold, not this one, so it is unclear and refused.
  noticed "$home" file noticed lifted-hand --title "Lifted hand" --why "first" --from t1 --call retire >/dev/null \
    || fail "could not file the lifted-hand fixture"
  noticed "$home" close noticed-lifted-hand --evidence "settled" >/dev/null
  noticed "$home" file noticed lifted-hand --title "Lifted hand" --why "back" --from t2 >/dev/null \
    || fail "could not reopen the lifted-hand fixture as routine"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CAPTAIN_HOLD_NOW=2099-01-01T00:00:00Z \
    "$ROOT/bin/fm-captain-hold.sh" hold noticed-lifted-hand --reason "by hand" >/dev/null \
    || fail "could not hold the lifted-hand fixture by hand"
  owner_tasks "$home" unhold noticed-lifted-hand >/dev/null || fail "could not unhold the lifted-hand fixture"
  rc=0
  err=$(noticed "$home" file noticed lifted-hand --title "Lifted hand" --why "again" --from t3 --call ruling 2>&1 >/dev/null) || rc=$?
  expect_code 1 "$rc" "a row held by hand after its lift and unheld bare was matched quietly"
  assert_contains "$err" "noticed-lifted-hand is open and unheld, and its record cannot tell a failed hold from a release" \
    "the refusal after a hand hold does not say why"
  show=$(tasks "$home" show noticed-lifted-hand --full)
  assert_contains "$show" "held: no" "a row held by hand after its lift and unheld bare was held again"
  assert_not_contains "$show" "(call: ruling)" "a row held by hand after its lift was re-held with the refile's call"
  # A lift note that names no stamp, as older rows carry, cannot say which
  # hold it lifted, so a hold-set stamp on the row is unclear and refused.
  legacy_call "$home" lifted-old retire "Lifted old" || fail "could not file the lifted-old fixture"
  noticed "$home" close noticed-lifted-old --evidence "settled" >/dev/null
  noticed "$home" file noticed lifted-old --title "Lifted old" --why "back" --from t2 >/dev/null \
    || fail "could not reopen the lifted-old fixture as routine"
  tasks "$home" show noticed-lifted-old --full | sed -n 's/^  body: //p' \
    | perl -MJSON::PP -0777 -ne 'my $b = JSON::PP->new->allow_nonref->decode($_); $b =~ s/Its earlier captain hold, set [^,]+, was/Its earlier captain hold was/ or die "no lift note\n"; print $b' \
    > "$home/old-body.txt" || fail "could not write the lifted-old fixture's older note"
  tasks "$home" update noticed-lifted-old --body-file "$home/old-body.txt" >/dev/null || fail "could not age the lifted-old fixture"
  rc=0
  noticed "$home" file noticed lifted-old --title "Lifted old" --why "again" --from t3 --call ruling >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a row whose lift note names no stamp was matched quietly"
  assert_contains "$(tasks "$home" show noticed-lifted-old)" "held: no" "a row whose lift note names no stamp was held again"
  pass "a --call refile holds an open row only when no hold or answer of his ever landed on it"
}

# Rule 3 of 2026-11-11: a call held 14 days with no date shows once in the
# Monday triage's "Waiting 2+ weeks", from the snapshot's aged bucket.
test_waiting_lists_each_aged_call_once() {
  local home out
  home=$(make_home waiting)
  cat > "$home/data/backlog.md" <<'EOF2'
## In flight

## Queued
- [ ] old-call - Pick the mat colour (repo: business) (kind: captain) (since 2026-01-01) (hold: which colour) (hold-kind: captain)
  Captain hold set: 2026-01-02T00:00:00Z

  Owner: arjun
- [ ] dated-call - Renew the lease (repo: business) (kind: captain) (since 2026-01-01) (hold: later) (hold-kind: captain) (hold-until: 2099-01-01)
  Captain hold set: 2026-01-02T00:00:00Z

  Owner: arjun
- [ ] new-call - Fresh call (repo: business) (kind: captain) (since 2099-01-01) (hold: today) (hold-kind: captain)
  Captain hold set: 2099-01-01T00:00:00Z

  Owner: arjun

## Done
EOF2
  out=$(noticed "$home" waiting) || fail "waiting failed: $out"
  assert_contains "$out" "old-call	" "an aged call is not listed as waiting"
  assert_contains "$out" "	Pick the mat colour" "a waiting call lost its title"
  assert_not_contains "$out" "dated-call" "a dated call was listed as waiting"
  assert_not_contains "$out" "new-call" "a fresh call was listed as waiting"
  assert_equals "shown: old-call" "$(noticed "$home" waiting --shown old-call)" "waiting --shown did not mark the call"
  assert_equals "" "$(noticed "$home" waiting)" "a call shown once was listed again"
  pass "waiting lists each call held 14 days with no date once, from the aged bucket"
}

test_the_drain_shows_only_urgent_items() {
  local home drain
  home=$(make_home drain)
  drain=$(run_drain "$home") || fail "the drain failed with nothing filed"
  assert_not_contains "$drain" "NOTICED" "the drain printed an empty NOTICED section"
  noticed "$home" file noticed canary-red --title "Canary red" --why "packet" --from t1 --call ruling >/dev/null
  noticed "$home" file idea bundle-slow --title "Bundle slow movers" --why "frees cash" --from t1 >/dev/null
  # A row an earlier version listed for the next reply waits for the triage too.
  tasks "$home" add noticed-old "Old item" --kind noticed >/dev/null || fail "could not add the old row"
  printf 'noticed-old\tnoticed\tOld item\n' >> "$home/state/noticed/unseen.tsv"
  drain=$(run_drain "$home") || fail "the drain failed with unseen items"
  assert_not_contains "$drain" "NOTICED" "the drain showed an item that waits for the Monday triage"
  assert_equals 2 "$(noticed "$home" unseen | wc -l | tr -d ' ')" "the waiting items left the unseen list"
  noticed "$home" file noticed refunds-failing --title "Refunds failing" --why "customers unpaid" \
    --from t2 --now >/dev/null
  drain=$(run_drain "$home") || fail "the drain failed with an urgent item"
  assert_contains "$drain" "NOTICED (urgent or doing harm, not yet told to the captain):" "the section is missing"
  assert_contains "$drain" "noticed-refunds-failing: Refunds failing" "the urgent item is missing from the section"
  assert_not_contains "$drain" "canary-red" "a waiting item was shown beside the urgent one"
  assert_not_contains "$drain" "bundle-slow" "an idea was shown beside the urgent one"
  assert_contains "$drain" "leading your final captain-facing message" "the section does not say to lead his reply with it"
  assert_contains "$drain" "bin/fm-noticed.sh shown <id>" "the section does not say how to mark it shown"
  noticed "$home" shown noticed-refunds-failing >/dev/null
  drain=$(run_drain "$home") || fail "the drain failed after marking"
  assert_not_contains "$drain" "NOTICED" "a shown item was presented again"
  pass "the wake drain shows only an urgent item, until it is marked shown, with no worker status on file"
}

test_now_marks_an_item_urgent() {
  local home out
  home=$(make_home now)
  out=$(noticed "$home" file noticed refunds-failing --title "Refunds failing" --why "customers unpaid" \
    --from t1 --now) || fail "file refused --now: $out"
  assert_equals "filed: noticed-refunds-failing" "$out" "a --now item was not filed"
  assert_contains "$(tasks "$home" show noticed-refunds-failing)" "held: no" "a --now item with no --call was held"
  assert_equals "noticed-refunds-failing	now	Refunds failing" "$(noticed "$home" unseen)" \
    "a --now item is not on the unseen list as now"
  noticed "$home" file noticed refunds-failing --title "Refunds failing" --why "still" --from t2 >/dev/null
  assert_equals "noticed-refunds-failing	now	Refunds failing" "$(noticed "$home" unseen)" \
    "a later sighting without --now demoted the urgent item"

  noticed "$home" file noticed canary-red --title "Canary red" --why "packet" --from t1 >/dev/null
  out=$(noticed "$home" file noticed canary-red --title "Canary red" --why "orders lost" --from t2 --now)
  assert_equals "matched: noticed-canary-red" "$out" "an urgent duplicate was not matched"
  assert_contains "$(noticed "$home" unseen)" "noticed-canary-red	now	Canary red" \
    "an urgent duplicate did not make the open item urgent"
  assert_equals 2 "$(noticed "$home" unseen | wc -l | tr -d ' ')" "making an item urgent listed it twice"

  noticed "$home" shown noticed-canary-red >/dev/null
  owner_tasks "$home" "done" noticed-canary-red >/dev/null || fail "could not close the fixture"
  out=$(noticed "$home" file noticed canary-red --title "Canary red" --why "again" --from t3 --now)
  assert_equals "reopened: noticed-canary-red" "$out" "an urgent recurrence was not reopened"
  assert_contains "$(noticed "$home" unseen)" "noticed-canary-red	now	Canary red" \
    "an urgent recurrence is not listed as now"

  out=$(noticed "$home" file noticed chargebacks --title "Chargebacks rising" --why "account health" \
    --from t1 --now --call ask-first) || fail "file refused --now with --call: $out"
  assert_contains "$(tasks "$home" show noticed-chargebacks)" "held: yes" "a --now --call item is not held"
  assert_contains "$(noticed "$home" unseen)" "noticed-chargebacks	now	Chargebacks rising" \
    "a held urgent item is not listed as now"

  noticed "$home" file idea faster --title a --why b --from t1 --now >/dev/null 2>&1 \
    && fail "an idea was filed as urgent"
  assert_equals "" "$(noticed "$home" unseen | grep idea- || true)" "a refused urgent idea was listed"
  pass "--now files, matches or reopens a noticed item as urgent, held or not, keeps it urgent, and refuses an idea"
}

test_unseen_drops_closed_rows_and_keeps_titles_whole() {
  local home long out list
  home=$(make_home tidy)
  long="Packing slips print the warehouse copy twice when a batch spans two printers and one of them is asleep"
  noticed "$home" file noticed slips-twice --title "$long" --why "paper" --from t1 >/dev/null
  noticed "$home" close noticed-slips-twice --evidence "one copy per batch" --fixed \
    --pr https://github.com/o/r/pull/5 >/dev/null || fail "close --fixed refused a long title"
  assert_equals "noticed-slips-twice	fixed	$long - one copy per batch (https://github.com/o/r/pull/5)" \
    "$(noticed "$home" unseen)" "a long title was not stored whole on one line"

  noticed "$home" file noticed open-one --title "Still open" --why "w" --from t1 --call ruling >/dev/null
  noticed "$home" file noticed shut-elsewhere --title "Shut by a teardown" --why "w" --from t1 --call ruling >/dev/null
  noticed "$home" file noticed urgent-shut --title "Urgent and shut" --why "w" --from t1 --now >/dev/null
  owner_tasks "$home" "done" noticed-shut-elsewhere >/dev/null || fail "could not close a row outside fm-noticed.sh"
  owner_tasks "$home" "done" noticed-urgent-shut >/dev/null || fail "could not close the urgent row"
  # Rows an older close split over two lines after tasks-axi's 80-character
  # cut, an entry whose row was archived, and a split half whose entry is gone.
  cut="Word word word word word word word word word word word word word word word word "
  printf '%s\n' "noticed-old-fix	fixed	$cut" \
    "... (truncated, 98 chars total - use --full to see complete text) - fixed at its cause (https://github.com/o/r/pull/2)" \
    "noticed-archived	noticed	Archived long ago" \
    "noticed-shown-fix	fixed	$cut" \
    "... (truncated, 90 chars total - use --full to see complete text) - shown already (https://github.com/o/r/pull/6)" \
    "noticed-orphan-before	dropped	A short title" \
    "... (truncated, 91 chars total - use --full to see complete text) - an orphaned half" >> "$home/state/noticed/unseen.tsv"
  assert_equals "shown: noticed-shown-fix" "$(noticed "$home" shown noticed-shown-fix)" "shown did not mark a split entry"
  assert_not_contains "$(cat "$home/state/noticed/unseen.tsv")" "shown already" "shown left a split entry's second half behind"
  list=$(noticed "$home" unseen) || fail "unseen failed"
  assert_contains "$list" "noticed-open-one	noticed	Still open" "an open noticed row left the list"
  assert_not_contains "$list" "noticed-shut-elsewhere" "a noticed row closed by another path stayed listed"
  assert_not_contains "$list" "noticed-archived" "a noticed row no longer in the backlog stayed listed"
  assert_contains "$list" "noticed-urgent-shut	now	Urgent and shut" "a now row he was not told about left the list"
  assert_contains "$list" "noticed-old-fix	fixed	${cut% }... - fixed at its cause (https://github.com/o/r/pull/2)" \
    "a split fixed title was not rejoined"
  assert_contains "$list" "noticed-orphan-before	dropped	A short title" "an entry before an unpaired half changed"
  assert_contains "$list" "an orphaned half" "a half that matches no cut entry was joined or lost"
  assert_equals "$list" "$(cat "$home/state/noticed/unseen.tsv")" "the tidy was not written back for the drain"
  assert_equals "$(printf '%s\n' "$list" | grep -c 'truncated, ')" 1 "a paired truncation pointer stayed in the list"

  printf 'noticed-gone\tnoticed\tGone\n' >> "$home/state/noticed/unseen.tsv"
  fm_fakebin "$home/broken" >/dev/null
  printf '#!/usr/bin/env bash\necho "backend down" >&2\nexit 1\n' > "$home/broken/fakebin/tasks-axi"
  chmod +x "$home/broken/fakebin/tasks-axi"
  out=$(PATH="$home/broken/fakebin:$PATH" noticed "$home" unseen 2>/dev/null)
  assert_contains "$out" "noticed-gone	noticed	Gone" "a failed backlog read pruned an entry"
  # A listing that exits 0 but holds fewer rows than its count line says.
  cat > "$home/broken/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
printf 'count: 2\ntasks[2]{id,state,kind,repo,title}:\n  noticed-open-one,queued,noticed,"-",Still open\n'
SH
  out=$(PATH="$home/broken/fakebin:$PATH" noticed "$home" unseen 2>/dev/null)
  assert_contains "$out" "noticed-gone	noticed	Gone" "a partial backlog listing pruned an entry"
  # A listing whose count agrees but whose second row is not a row.
  cat > "$home/broken/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
printf 'count: 2\ntasks[2]{id,state,kind,repo,title}:\n  noticed-open-one,queued,noticed,"-",Still open\n  garbage\n'
SH
  out=$(PATH="$home/broken/fakebin:$PATH" noticed "$home" unseen 2>/dev/null)
  assert_contains "$out" "noticed-gone	noticed	Gone" "a listing with a malformed row pruned an entry"
  # A zero count that contradicts its table, and a row cut short.
  cat > "$home/broken/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
printf 'count: 0\ntasks[1]{id,state,kind,repo,title}:\n  noticed-open-one,queued,noticed,"-",Still open\n'
SH
  out=$(PATH="$home/broken/fakebin:$PATH" noticed "$home" unseen 2>/dev/null)
  assert_contains "$out" "noticed-gone	noticed	Gone" "a zero count with a table pruned an entry"
  cat > "$home/broken/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
printf 'count: 1\ntasks[1]{id,state,kind,repo,title}:\n  noticed-gone,done\n'
SH
  out=$(PATH="$home/broken/fakebin:$PATH" noticed "$home" unseen 2>/dev/null)
  assert_contains "$out" "noticed-gone	noticed	Gone" "a row cut short pruned an entry"
  pass "unseen drops noticed rows closed by any path, keeps now, fixed and dropped rows, rejoins split titles, and prunes nothing on a failed read"
}

test_a_secondmate_hands_ideas_and_calls_to_the_main_home() {
  local home parent channel out rc span pad show
  home=$(make_home mate)
  parent="$TMP_ROOT/mate-parent"
  mkdir -p "$parent/state"
  channel="$parent/state/sample-mate.status"
  printf 'sample-mate\n' > "$home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$home/.fm-secondmate-parent"

  out=$(noticed "$home" file idea faster-sweep --title "Sweep faster" --why "it saves a wake" \
    --from sm-task --repo firstmate --evidence "sweep log") || fail "a mate refused a valid idea: $out"
  [ "$out" = "handed-up: idea-faster-sweep" ] || fail "a mate idea did not report handed-up: $out"
  ! tasks "$home" show idea-faster-sweep >/dev/null 2>&1 || fail "a mate kept a local row for an idea it handed up"
  grep -q '^needs-decision \[key=noticed-queue-idea-faster-sweep\] \[at=[0-9]*\]: noticed-queue idea idea-faster-sweep: Sweep faster - why: it saves a wake - from: sm-task - repo: firstmate - evidence: sweep log$' \
    "$channel" || fail "the parent channel line does not carry every field: $(cat "$channel")"
  # The real classifier: the line wakes the parent as a decision, and a
  # resolved line for its key, which bin/fm-send.sh --resolve-key writes, closes it.
  span=$(bash -c '. "$1"; status_span_first_actionable_record "$2" 0 rec nd; rc=$?; printf "%s %s" "$rc" "$nd"' \
    _ "$ROOT/bin/fm-classify-lib.sh" "$channel")
  [ "$span" = "0 1" ] || fail "the handed-up line did not read as a new parent decision: $span"
  printf 'resolved [key=noticed-queue-idea-faster-sweep] [at=1]: answered: filed in the main home\n' >> "$channel"
  ! bash -c '. "$1"; status_has_open_needs_decision "$2"' _ "$ROOT/bin/fm-classify-lib.sh" "$channel" \
    || fail "a resolved line did not close the handed-up decision"
  # Seen again after the main home answered it: never re-asked.
  out=$(noticed "$home" file idea faster-sweep --title "Sweep faster" --why "seen again" --from sm-task) \
    || fail "a mate refused a repeat idea: $out"
  [ "$out" = "skipped: idea-faster-sweep (handed to the main home or answered earlier)" ] || fail "a repeat idea was not skipped: $out"
  [ "$(grep -c '^needs-decision \[key=noticed-queue-idea-faster-sweep\]' "$channel")" = 1 ] \
    || fail "an answered idea was asked again: $(cat "$channel")"

  out=$(noticed "$home" file noticed slow-canary --title "Canary slow" --why "it may time out" \
    --from sm-task --call ruling) || fail "a mate refused a valid --call item: $out"
  [ "$out" = "handed-up: noticed-slow-canary" ] || fail "a mate --call item did not report handed-up: $out"
  grep -q '^needs-decision \[key=noticed-queue-noticed-slow-canary\] .*noticed-queue noticed noticed-slow-canary (call: ruling): Canary slow - why: it may time out - from: sm-task$' \
    "$channel" || fail "the --call item did not reach the parent channel with its call kind: $(cat "$channel")"
  ! tasks "$home" show noticed-slow-canary >/dev/null 2>&1 || fail "a mate kept a local row for a --call item it handed up"

  # Over-long evidence is cut to fit the channel; a title too long to fit is
  # refused before anything is sent.
  out=$(noticed "$home" file idea long-proof --title "Long proof" --why "big log" --from sm-task \
    --evidence "$(printf 'x%.0s' $(seq 1 1500))") || fail "a mate refused an idea with long evidence: $out"
  grep -q '^needs-decision \[key=noticed-queue-idea-long-proof\] .*: noticed-queue idea idea-long-proof: Long proof - why: big log - from: sm-task - evidence: xxx' \
    "$channel" || fail "an idea with long evidence lost its fields on the parent channel"
  set +e
  out=$(noticed "$home" file idea long-title --title "$(printf 't%.0s' $(seq 1 1300))" --why "w" --from sm-task 2>&1)
  rc=$?
  set -e
  expect_code 2 "$rc" "an idea too long to hand up must be refused"
  ! grep -q 'idea-long-title' "$channel" || fail "an idea too long to hand up reached the parent channel"
  # A cut through two-byte evidence, at either parity, leaves valid UTF-8.
  for pad in a ab; do
    out=$(noticed "$home" file idea "wide-proof-$pad" --title "Wide proof" --why "w" --from sm-task \
      --evidence "$(printf 'é%.0s' $(seq 1 800))") || fail "a mate refused an idea with wide evidence: $out"
  done
  [ "$(grep -ac 'idea-wide-proof-' "$channel")" = 2 ] || fail "the wide-evidence ideas did not both reach the parent channel"
  grep -a 'idea-wide-proof-' "$channel" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 \
    || fail "cutting multi-byte evidence left a split character on the parent channel"
  # A row already held for the captain here (filed before this home handed
  # ideas up) published its own decision, so it matches locally, never twice.
  mv "$home/.fm-secondmate-home" "$home/.fm-secondmate-home.off"
  out=$(noticed "$home" file idea held-before --title "Held before" --why "w" --from sm-task) || fail "could not file the old held idea: $out"
  mv "$home/.fm-secondmate-home.off" "$home/.fm-secondmate-home"
  out=$(noticed "$home" file idea held-before --title "Held before" --why "seen again" --from sm-task) \
    || fail "a mate refused a repeat of its held idea: $out"
  [ "$out" = "matched: idea-held-before" ] || fail "a held row was handed up a second time instead of matching: $out"
  ! grep -q 'key=noticed-queue-idea-held-before' "$channel" || fail "a held row raised a second decision on the parent channel"
  # An open routine row of its own that turns out to need his call is held for
  # the captain, which publishes the call to the main home; a mate's intake
  # would reach no triage.
  out=$(noticed "$home" file noticed own-lint --title "Own lint red" --why "w" --from sm-task) || fail "a mate refused a routine row: $out"
  out=$(noticed "$home" file noticed own-lint --title "Own lint red" --why "needs a rule" --from sm-task --call ruling) \
    || fail "a mate refused --call on its open row: $out"
  [ "$out" = "matched: noticed-own-lint" ] || fail "a mate's open row did not match locally: $out"
  show=$(tasks "$home" show noticed-own-lint --full)
  assert_contains "$show" "hold_kind: captain" "a mate's open --call row went to its own intake instead of a published hold"
  grep -q 'captain-hold-noticed-own-lint' "$channel" || fail "the mate's call was not published to the main home: $(cat "$channel")"
  # The cap is in bytes: 700 two-byte characters are 1400 bytes.
  set +e
  out=$(LC_ALL=C.UTF-8 noticed "$home" file idea wide-title --title "$(printf 'é%.0s' $(seq 1 700))" --why "w" --from sm-task 2>&1)
  rc=$?
  set -e
  expect_code 2 "$rc" "a multi-byte title past the byte cap must be refused"
  # A main home has no channel cap: the same long title files locally.
  out=$(noticed "$(make_home long-main)" file idea long-title --title "$(printf 't%.0s' $(seq 1 1300))" --why "w" --from firstmate) \
    || fail "a main home refused a long idea: $out"
  [ "$out" = "filed: idea-long-title" ] || fail "a main home did not file its long idea locally: $out"

  out=$(noticed "$home" file noticed flaky-test --title "Flaky test" --why "CI reruns" --from sm-task) \
    || fail "a mate refused a routine item: $out"
  [ "$out" = "filed: noticed-flaky-test" ] || fail "a mate did not file its routine item locally: $out"
  ! grep -q 'flaky-test' "$channel" || fail "a routine item went to the parent channel"
  # The same item seen again as a call: its open row tracks this home's own
  # work, so it stays here and is held, and no second hand-up line is sent.
  out=$(noticed "$home" file noticed flaky-test --title "Flaky test" --why "it blocks merges" --from sm-task --call ruling) \
    || fail "a mate refused a --call for its routine item: $out"
  [ "$out" = "matched: noticed-flaky-test" ] || fail "a routine row seen as a call did not stay local: $out"
  assert_contains "$(tasks "$home" show noticed-flaky-test)" "held: yes" "the routine row seen as a call was not held for the captain"
  ! grep -q 'key=noticed-queue-noticed-flaky-test' "$channel" || fail "an open local row was handed up as well"

  rm "$home/.fm-secondmate-parent"
  set +e
  out=$(noticed "$home" file idea lost-idea --title "Lost" --why "no channel" --from sm-task 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "a mate with no parent binding must not report an idea handed up"
  assert_contains "$out" "could not hand idea-lost-idea to the main home" "the failure did not name the item"
  ! tasks "$home" show idea-lost-idea >/dev/null 2>&1 || fail "a failed hand-up filed the idea locally after all"
  pass "a secondmate hands ideas and --call items to the main home on its parent channel and files routine items locally"
}

# A firstmate ship whose id names nova or sapna, launched by a secondmate, has
# no launch brief in the main home. The mate's channel line says it launched
# the ship, so the main home files the handed-up item from its fields, while
# Sapna's own agents and any line no registered secondmate vouched for stay refused.
test_a_main_home_files_a_nova_named_ship_a_secondmate_launched() {
  local main mate channel out rc
  main=$(make_home vouch-main)
  mate=$(make_home vouch-mate)
  channel="$main/state/ship-mate.status"
  printf 'ship-mate\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$main" > "$mate/.fm-secondmate-parent"
  printf -- '- ship-mate - firstmate ships (home: %s; scope: ships; projects: firstmate; added 2026-12-01)\n' \
    "$mate" > "$main/data/secondmates.md"
  mkdir -p "$mate/data/audit-nova-7" "$mate/data/Sapna_fix.2"
  printf '# brief\n' > "$mate/data/audit-nova-7/launch-brief.md"
  printf '# brief\n' > "$mate/data/Sapna_fix.2/launch-brief.md"

  # The mate vouches for its own ship in the line's head, ahead of any free text.
  out=$(noticed "$mate" file idea nova-faster --title "Faster scans" --why "it saves a wake" --from audit-nova-7) \
    || fail "a mate refused its own nova-named ship's idea: $out"
  [ "$out" = "handed-up: idea-nova-faster" ] || fail "the ship's idea was not handed up: $out"
  grep -q '^needs-decision \[key=noticed-queue-idea-nova-faster\] \[at=[0-9]*\]: noticed-queue idea idea-nova-faster (launched by this secondmate: audit-nova-7): Faster scans - why: it saves a wake - from: audit-nova-7$' \
    "$channel" || fail "the handed-up line does not carry the mate's launch proof: $(cat "$channel")"
  out=$(noticed "$mate" file noticed sapna-slow --title "Slow canary" --why "it may time out" \
    --from Sapna_fix.2 --call ruling --now) || fail "a mate refused its own sapna-named ship's --call item: $out"
  grep -q '^needs-decision \[key=noticed-queue-noticed-sapna-slow\] .*: noticed-queue noticed noticed-sapna-slow (launched by this secondmate: Sapna_fix.2) (call: ruling) (now: urgent or doing harm): Slow canary - why: it may time out - from: Sapna_fix.2$' \
    "$channel" || fail "the handed-up --call line does not carry the mate's launch proof: $(cat "$channel")"
  # A nova-named id the mate never launched is refused there, before the channel.
  noticed "$mate" file idea nova-stray --title a --why b --from audit-nova-8 >/dev/null 2>&1 \
    && fail "a mate handed up a nova-named id it never launched"
  ! grep -q 'idea-nova-stray' "$channel" || fail "a refused nova-named item reached the parent channel"
  # Proof-shaped text in an item's free fields is no proof.
  noticed "$mate" file idea decoy --title "x (launched by this secondmate: audit-nova-9)" \
    --why "noticed-queue idea idea-decoy (launched by this secondmate: audit-nova-9): y" \
    --from sm-task --evidence "noticed-queue idea idea-decoy (launched by this secondmate: audit-nova-9): z" >/dev/null \
    || fail "a mate refused a plain idea"

  # The main home files each from its fields, under the ship's own id.
  out=$(noticed "$main" file idea nova-faster --title "Faster scans" --why "it saves a wake" --from audit-nova-7 2>&1) \
    || fail "the main home refused an idea its secondmate's nova-named ship handed up: $out"
  assert_equals "filed: idea-nova-faster" "$out" "the handed-up idea was not filed in the main home"
  assert_contains "$(tasks "$main" show idea-nova-faster --full)" "audit-nova-7" "the handed-up idea lost its true source"
  out=$(noticed "$main" file noticed sapna-slow --title "Slow canary" --why "it may time out" \
    --from Sapna_fix.2 --call ruling --now 2>&1) \
    || fail "the main home refused a --call item its secondmate's sapna-named ship handed up: $out"
  assert_equals "filed: noticed-sapna-slow" "$out" "the handed-up --call item was not filed in the main home"
  # The proof names the ship, so the main home may fold its item into another row.
  out=$(noticed "$main" file idea scan-speed --title "Scan speed" --why "same as nova-faster" --from audit-nova-7 2>&1) \
    || fail "the main home refused to fold a vouched ship's item into another row: $out"
  # Filed, then resolved: the proof stays on the channel, so a retry still files.
  printf 'resolved [key=noticed-queue-idea-nova-faster] [at=1]: answered: filed in the main home as idea-nova-faster\n' >> "$channel"
  out=$(noticed "$main" file idea nova-faster --title "Faster scans" --why "seen again" --from audit-nova-7 2>&1) \
    || fail "the main home refused a retry after resolving the hand-up: $out"

  # Sapna's own agents, and a nova-named id no secondmate vouched for, are refused.
  for from in nova "Nova (Sapna)" sapna-mail-1027; do
    out=$(noticed "$main" file idea nova-faster --title a --why b --from "$from" 2>&1) \
      && fail "the main home let $from file: $out"
    assert_contains "$out" "Sapna's agents never file into this backlog" "$from was refused for another reason"
  done
  noticed "$main" file idea nova-faster --title a --why b --from audit-nova-8 >/dev/null 2>&1 \
    && fail "a proof for one ship let another nova-named id file"
  noticed "$main" file idea decoy --title a --why b --from audit-nova-9 >/dev/null 2>&1 \
    && fail "proof-shaped text in an item's title, why or evidence passed as the mate's proof"
  # A well-formed proof line counts only on a registered secondmate's own channel.
  printf 'needs-decision [key=noticed-queue-idea-stray-x] [at=1]: noticed-queue idea idea-stray-x (launched by this secondmate: audit-nova-10): a - why: b - from: audit-nova-10\n' \
    > "$main/state/stray-mate.status"
  noticed "$main" file idea stray-x --title a --why b --from audit-nova-10 >/dev/null 2>&1 \
    && fail "a proof line from an unregistered status file was trusted"
  printf -- '- link-mate - firstmate ships (home: %s; scope: ships; projects: firstmate; added 2026-12-01)\n' \
    "$mate" >> "$main/data/secondmates.md"
  mv "$main/state/stray-mate.status" "$main/stray-target"
  ln -s "$main/stray-target" "$main/state/link-mate.status"
  rc=0
  noticed "$main" file idea stray-x --title a --why b --from audit-nova-10 >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "a proof line behind a symlinked status file was trusted"
  pass "a main home files the item a secondmate's nova-named ship handed up, and Sapna's agents and unvouched lines stay refused"
}

# Four agents once filed one test timeout under four slugs. A new row that names
# a path an open row of the same kind and repo already names gets a read-only
# hint on stderr; stdout stays the one outcome line and nothing merges.
test_a_new_row_naming_a_known_path_gets_a_similar_hint() {
  local home out
  home=$(make_home similar)
  noticed "$home" file noticed sync-timeout --title "Sync suite times out" --why "CI lane red" \
    --from t1 --repo firstmate --evidence "tests/fm-fleet-sync.test.sh:120 hit 600s" >/dev/null 2>&1 \
    || fail "could not file the first sighting"
  noticed "$home" file noticed doc-drift --title "Doc drifted" --why "readers misled" \
    --from t1 --repo firstmate --evidence "docs/scripts.md row stale" >/dev/null 2>&1 \
    || fail "could not file the doc row"
  out=$(noticed "$home" file noticed sync-hang --title "fm-fleet-sync.test.sh hangs" --why "CI waits" \
    --from t2 --repo firstmate 2> "$home/hint.err") || fail "a filing with a similar row failed: $out"
  assert_equals "filed: noticed-sync-hang" "$out" "the hint changed the outcome line on stdout"
  assert_grep "similar: noticed-sync-timeout also names fm-fleet-sync.test.sh" "$home/hint.err" \
    "a test named by file name did not meet the row naming its path"
  assert_grep "nothing was merged" "$home/hint.err" "the hint did not say how to fold the row by hand"
  # The slug it shows is the one `file` takes, without the kind prefix.
  assert_grep "(to add to it: file noticed sync-timeout)" "$home/hint.err" "the hint did not show the slug file takes"
  ! grep -q 'noticed-doc-drift' "$home/hint.err" || fail "a row naming another path was hinted"
  # A path inside a longer one is a different file.
  noticed "$home" file noticed doc-backup --title "Backup copy stale" --why "y" --from t2 --repo firstmate \
    --evidence "other/docs/scripts.md, docs/scripts.md.bak, docs/scripts.md-old and docs/scripts.md.1" > /dev/null 2> "$home/longer.err" \
    || fail "the longer-path filing failed"
  ! grep -q 'noticed-doc-drift' "$home/longer.err" || fail "a longer path was hinted as the same file: $(cat "$home/longer.err")"
  noticed "$home" file noticed doc-again --title "Scripts row wrong" --why "y" --from t2 --repo firstmate \
    --evidence "see docs/scripts.md" > /dev/null 2> "$home/same.err" || fail "the same-path filing failed"
  assert_grep "similar: noticed-doc-drift also names docs/scripts.md" "$home/same.err" \
    "a row naming the same directory path was not hinted"
  noticed "$home" file noticed env-one --title "Env drift" --why "y" --from t2 --repo firstmate \
    --evidence "config/.env" > /dev/null 2>&1 || fail "the dotfile filing failed"
  noticed "$home" file noticed env-two --title "Env again" --why "y" --from t3 --repo firstmate \
    --evidence "config/.env" > /dev/null 2> "$home/dotfile.err" || fail "the second dotfile filing failed"
  assert_grep "similar: noticed-env-one also names config/.env" "$home/dotfile.err" \
    "two rows naming the same dotfile path got no hint"
  tasks "$home" show noticed-sync-timeout --full | grep -q 'Seen again' \
    && fail "the hint merged evidence into the earlier row"
  # Another repo, a bare README.md, or no --repo gives no hint.
  noticed "$home" file noticed sync-other --title "x" --why "y" --from t3 --repo business \
    --evidence "tests/fm-fleet-sync.test.sh" > /dev/null 2> "$home/other.err" || fail "the other-repo filing failed"
  [ ! -s "$home/other.err" ] || fail "a row in another repo was hinted: $(cat "$home/other.err")"
  noticed "$home" file noticed readme-word --title "README.md wording" --why "y" --from t3 --repo firstmate \
    --evidence "README.md" > /dev/null 2> "$home/bare.err" || fail "the bare-name filing failed"
  [ ! -s "$home/bare.err" ] || fail "a bare file name was hinted: $(cat "$home/bare.err")"
  # A filing with no --repo searches rows of every repo.
  out=$(noticed "$home" file noticed sync-norepo --title "fm-fleet-sync.test.sh" --why "y" --from t3 2> "$home/norepo.err") \
    || fail "the no-repo filing failed"
  assert_grep "similar: noticed-sync-timeout also names fm-fleet-sync.test.sh" "$home/norepo.err" \
    "a filing with no --repo did not meet the firstmate row"
  assert_grep "similar: noticed-sync-other also names fm-fleet-sync.test.sh" "$home/norepo.err" \
    "a filing with no --repo did not meet the business row"
  pass "a new row naming a path an open row names gets a read-only similar hint, and nothing merges"
}

# One flaky case was filed twice a day after a fold, because one row named the
# test file and the other only the case. A new row also meets a row that names
# the same quoted case, a row closed in the last 7 days, and a secondmate's
# queued row from the summary this home cached.
test_a_new_row_naming_a_known_case_closed_or_mate_row_gets_a_similar_hint() {
  local home out now
  home=$(make_home similar-case)
  # The 2026-11-23 and 2026-11-28 pair, as filed.
  noticed "$home" file noticed stow-guard-removed-request-test-flake \
    --title "stow-guard test 'a removed request did not stop the owner' flaked on Behavior portable serial 12" \
    --why "A flaky required test can turn a firstmate PR red with no real fault." --from t1 --repo firstmate >/dev/null 2>&1 \
    || fail "could not file the first sighting"
  out=$(noticed "$home" file noticed fm-helm-refresh-test-timing-race \
    --title "tests/fm-helm-refresh.test.sh 'a removed request did not stop the owner' fails on a timing race (CI shard 16)" \
    --why "a flaky shard turns green PRs red and costs re-runs" --from t2 --repo firstmate 2> "$home/case.err") \
    || fail "the second sighting failed: $out"
  assert_equals "filed: noticed-fm-helm-refresh-test-timing-race" "$out" "the hint changed the outcome line on stdout"
  assert_grep "similar: noticed-stow-guard-removed-request-test-flake also names the case 'a removed request did not stop the owner' (to add to it: file noticed stow-guard-removed-request-test-flake)" \
    "$home/case.err" "two rows naming one quoted test case got no hint"
  # Double quotes inside a listed body meet curly quotes, case-blind.
  noticed "$home" file noticed owner-loop --title "Owner loop" --why "y" --from t1 --repo firstmate \
    --evidence 'log said "The owner never stopped at all." twice' >/dev/null 2>&1 || fail "could not file the quoted row"
  noticed "$home" file noticed owner-loop-again --title "Owner loop again" --why "y" --from t2 --repo firstmate \
    --evidence "‘the owner never stopped at all’" >/dev/null 2> "$home/curly.err" || fail "the curly filing failed"
  assert_grep "similar: noticed-owner-loop also names the case 'the owner never stopped at all'" "$home/curly.err" \
    "a double-quoted case in a listed body did not meet the same case in curly quotes"
  # Apostrophes open no case, and a quoted phrase under three words is no case.
  noticed "$home" file noticed btrfs-stale --title "Fafnir's btrfs doesn't list new files in time" --why "y" \
    --from t1 --repo firstmate --evidence "'too short'" >/dev/null 2>&1 || fail "could not file the apostrophe row"
  noticed "$home" file noticed tmpfs-quota --title "Fafnir's tmpfs doesn't keep its quota in time" --why "y" \
    --from t2 --repo firstmate --evidence "'too short'" >/dev/null 2> "$home/apostrophe.err" || fail "the apostrophe filing failed"
  [ ! -s "$home/apostrophe.err" ] || fail "apostrophes or a two-word phrase gave a hint: $(cat "$home/apostrophe.err")"

  # A row closed here, archived rows inside and outside the 7 days before
  # 2026-10-27, and a nested line inside another row's body.
  noticed "$home" file noticed closed-here --title "x 'the clock ran out of patience'" --why "y" \
    --from t1 --repo firstmate >/dev/null 2>&1 || fail "could not file the row to close"
  noticed "$home" close noticed-closed-here --evidence "fixed elsewhere" --dropped >/dev/null || fail "could not close the row"
  cat > "$home/data/done-archive.md" <<'EOF'

## Archived 2026-10-25
- [x] noticed-old-race - x 'the clock ran out of patience' (repo: firstmate) (kind: noticed) (done 2026-10-19)
  Old body
- [x] noticed-recent-race - y (repo: firstmate) (kind: noticed) (done 2026-10-21)
  Evidence: 'the clock ran out of patience' on shard 3
- [x] noticed-merged-old - m 'the clock ran out of patience' (repo: firstmate) (kind: noticed) (merged 2026-10-10)
- [x] other-repo-roll-up - z (repo: business) (kind: noticed) (done 2026-10-24)
  - noticed-nested-race: 'the clock ran out of patience'
EOF
  # A secondmate's cached summary, invalid only for a finished child: one row
  # of this kind and repo, one of another repo, and a copy too old to trust.
  now=$(date +%s)
  mkdir -p "$home/state/secondmate-summary-cache"
  jq -n --argjson now "$now" --arg case "'the clock ran out of patience'" \
    '{schema:"fm-secondmate-home-summary.v1", valid:false, invalidity:{kind:"terminal_in_flight", ids:["child-1"]},
      generated_epoch:$now, home:"/srv/agents/secondmate",
      queued:[{id:"noticed-mate-race", kind:"noticed", repo:"firstmate", title:("Mate: " + $case + " again")},
              {id:"noticed-mate-business", kind:"noticed", repo:"business", title:$case}]}' \
    > "$home/state/secondmate-summary-cache/fresh.json"
  jq -n --argjson old "$((now - 8 * 86400))" --arg case "'the clock ran out of patience'" \
    '{schema:"fm-secondmate-home-summary.v1", valid:true, generated_epoch:$old, home:"/srv/agents/oldmate",
      queued:[{id:"noticed-stale-race", kind:"noticed", repo:"firstmate", title:$case}]}' \
    > "$home/state/secondmate-summary-cache/stale.json"
  out=$(noticed "$home" file noticed clock-race --title "Clock race" --why "y" --from t3 --repo firstmate \
    --evidence "'The clock ran out of patience.'" 2> "$home/wide.err") || fail "the wide filing failed: $out"
  # tasks-axi stamps the close with the real clock, not FM_NOTICED_NOW.
  grep -Eq "similar: noticed-closed-here, closed [0-9]{4}-[0-9]{2}-[0-9]{2}, also names the case 'the clock ran out of patience' \(if it is back, file noticed closed-here to reopen it\)" \
    "$home/wide.err" || fail "a row closed in the backlog this week was not hinted"
  assert_grep "similar: noticed-recent-race, closed 2026-10-21, also names the case 'the clock ran out of patience'" \
    "$home/wide.err" "an archived row closed within 7 days was not hinted"
  assert_grep "similar: noticed-mate-race, queued in the secondmate home as of $(date -u +%Y-%m-%d), also names the case 'the clock ran out of patience' (if still open there, that home keeps it; filing here cannot add to it)" \
    "$home/wide.err" "a secondmate's cached queued row was not hinted"
  for stale in noticed-old-race noticed-merged-old noticed-nested-race other-repo-roll-up noticed-mate-business noticed-stale-race; do
    ! grep -q "$stale" "$home/wide.err" || fail "$stale was hinted: $(cat "$home/wide.err")"
  done
  pass "a new row meets a row naming the same quoted case, a row closed this week, and a secondmate's cached row"
}

# snapshot_rows <home>: `<id> <hold_bucket> <hold_kind>` per backlog row, as
# bin/fm-fleet-snapshot.sh classifies captain calls.
snapshot_rows() {
  local home=$1
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
    | jq -r '.backlog.records[] | select(.structured) | "\(.id) \(.hold_bucket) \(.hold_kind)"'
}

# The intake lane (2026-12-10): an idea and a --call item are no captain call
# anywhere the call list is read, and only fm-noticed writes the intake hold.
test_intake_is_no_captain_call() {
  local home out rc=0 verb
  home=$(make_home intake)
  noticed "$home" file idea bundle --title "Bundle slow movers" --why "frees cash" --from t1 >/dev/null \
    || fail "could not file the idea"
  noticed "$home" file noticed sync --title "Sync needs a rule" --why "drift" --from t1 --call ruling >/dev/null \
    || fail "could not file the call"
  out=$(snapshot_rows "$home") || fail "the snapshot failed: $out"
  assert_contains "$out" "idea-bundle null external" "an intake idea reads as a captain call"
  assert_contains "$out" "noticed-sync null external" "an intake call reads as a captain call"
  assert_contains "$(tasks "$home" ready)" "ready: 0" "an intake item became dispatchable"
  assert_contains "$(noticed "$home" list idea)" "idea-bundle" "list does not show an intake idea"
  # The wrapper refuses the intake reason from anyone else, and a dated one.
  tasks "$home" add task-x "Some work" --kind task --body "x" >/dev/null || fail "could not add a work row"
  out=$(tasks "$home" hold task-x --kind external --reason "intake: waits for the Monday triage" 2>&1) || rc=$?
  expect_code 2 "$rc" "the wrapper let another caller write the intake hold"
  assert_contains "$out" "the noticed queue's intake hold" "the refusal does not name the intake hold"
  rc=0
  out=$(FM_TASKS_AXI_CALLER=fm-noticed tasks "$home" hold task-x --kind external --until 2026-11-01 \
    --reason "intake: waits for the Monday triage" 2>&1) || rc=$?
  expect_code 2 "$rc" "the wrapper took a dated intake hold"
  assert_contains "$out" "the intake hold is an undated external hold" "the dated refusal does not say why"
  # Nothing but his triage answer lifts or closes an intake row.
  for verb in unhold "done"; do
    rc=0
    out=$(tasks "$home" "$verb" idea-bundle 2>&1) || rc=$?
    expect_code 2 "$rc" "a plain $verb reached an intake idea"
    assert_contains "$out" "waits in intake" "the $verb refusal does not name intake"
  done
  pass "an intake idea or call is held out of dispatch, is no captain call, and only fm-noticed writes or lifts its hold"
}

# Snooze and answer (2026-12-10): a triage with no answer counts one snooze a
# day; the third asks keep or drop once; only his answer builds or drops.
test_snooze_and_answer_follow_his_word() {
  local home out rc=0
  home=$(make_home snooze)
  noticed "$home" file idea bundle --title "Bundle slow movers" --why "frees cash" --from t1 >/dev/null
  noticed "$home" file noticed sync --title "Sync needs a rule" --why "drift" --from t1 --call ruling >/dev/null
  noticed "$home" file noticed lint --title "Lint drift" --why "noise" --from t1 >/dev/null
  assert_equals "noticed-sync	noticed	DATE	ruling	0	build-or-skip	Sync needs a rule
idea-bundle	idea	DATE	-	0	build-or-skip	Bundle slow movers" \
    "$(noticed "$home" intake | sed -E 's/	[0-9]{4}-[0-9]{2}-[0-9]{2}	/	DATE	/')" \
    "intake does not list exactly the intake rows"
  out=$(FM_NOTICED_NOW=2026-11-02 noticed "$home" snooze idea-bundle)
  assert_equals "snoozed: idea-bundle 1" "$out" "the first snooze was not counted"
  out=$(FM_NOTICED_NOW=2026-11-02 noticed "$home" snooze idea-bundle)
  assert_equals "snoozed: idea-bundle 1" "$out" "a second snooze the same day counted again"
  out=$(FM_NOTICED_NOW=2026-11-09 noticed "$home" snooze idea-bundle)
  assert_equals "snoozed: idea-bundle 2" "$out" "the second week's snooze was not counted"
  out=$(FM_NOTICED_NOW=2026-11-16 noticed "$home" snooze idea-bundle)
  assert_equals "snoozed: idea-bundle 3
keep-or-drop: idea-bundle (snoozed 3 times: ask him keep or drop)" "$out" "the third snooze did not ask keep or drop"
  out=$(FM_NOTICED_NOW=2026-11-23 noticed "$home" snooze idea-bundle)
  assert_equals "keep-or-drop: idea-bundle (snoozed 3 times: ask him keep or drop)" "$out" \
    "a snooze past the third was counted instead of keeping its one question"
  assert_contains "$(noticed "$home" intake)" "3	keep-or-drop	Bundle slow movers" "intake does not show the keep-or-drop ask"
  rc=0
  noticed "$home" snooze noticed-lint >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a routine row took a snooze"
  # Firstmate never drops an idea itself; a fold or his answer closes it.
  rc=0
  out=$(noticed "$home" close idea-bundle --evidence "looks moot" 2>&1) || rc=$?
  expect_code 2 "$rc" "close dropped an idea without his answer"
  assert_contains "$out" "his build or skip" "the refusal does not say whose call it is"
  rc=0
  noticed "$home" answer idea-bundle keep >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "an answer without his words was recorded"
  out=$(noticed "$home" answer idea-bundle keep --words "Keep it")
  assert_equals "kept: idea-bundle (in intake, its snoozes reset)" "$out" "keep was not recorded"
  assert_contains "$(noticed "$home" intake)" "0	build-or-skip	Bundle slow movers" "keep did not reset the snoozes"
  out=$(FM_NOTICED_NOW=2026-11-30 noticed "$home" snooze idea-bundle)
  assert_equals "snoozed: idea-bundle 1" "$out" "a snooze after keep did not count from zero"
  # Build lifts intake: fleet work ready to dispatch, never held again.
  out=$(noticed "$home" answer noticed-sync build --words "Write the rule")
  assert_equals "built: noticed-sync (out of intake, ready to dispatch)" "$out" "build was not recorded"
  assert_contains "$(tasks "$home" show noticed-sync --full)" "Intake answer 2026-10-27: build - Write the rule" \
    "build did not record his words"
  assert_contains "$(tasks "$home" ready)" "noticed-sync" "a built item is not ready to dispatch"
  out=$(noticed "$home" file noticed sync --title "Sync needs a rule" --why "again" --from t2 --call ruling 2>/dev/null)
  assert_equals "matched: noticed-sync" "$out" "a built item was not matched"
  assert_contains "$(tasks "$home" show noticed-sync)" "held: no" "a built item went back to intake"
  rc=0
  noticed "$home" answer noticed-sync skip --words "no" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "an answer reached a row out of intake"
  # Skip closes an idea for good.
  out=$(noticed "$home" answer idea-bundle skip --words "Not now")
  assert_equals "closed: idea-bundle (the captain answered skip)" "$out" "skip did not close the idea"
  rc=0
  noticed "$home" answer idea-bundle build --words "Do it" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "an answer reached a closed idea"
  out=$(noticed "$home" file idea bundle --title "Bundle slow movers" --why "again" --from t3)
  assert_equals "skipped: idea-bundle (answered earlier)" "$out" "a skipped idea was asked again"
  # A duplicate idea folds into another row without his answer.
  noticed "$home" file idea bundle-two --title "Bundle again" --why "same" --from t1 >/dev/null
  out=$(noticed "$home" close idea-bundle-two --evidence "same as idea-bundle")
  assert_equals "closed: idea-bundle-two" "$out" "a duplicate idea could not be folded"
  pass "snooze counts once a day and asks keep or drop from the third; only his answer builds, keeps, skips or drops"
}

# A stand-in for Fleet Tasks' HTTP API (apps/tasks) as a superuser token sees
# it, run as `python3 -I <stub> <tasks.json> <port-file> <request-log>`: GET
# /api/tasks (open rows, or ?lane=) and GET /api/tasks/<id>; POST
# /api/tasks/<id>/edit merges the editable fields, /lane moves a row and /done
# closes it. It keeps the store's Ideas rule (policy.js assertCanClose and
# assertCanMoveLane): an idea closes, or leaves inbox for ready, only with
# captain_words (400 captain_words_required), which a close records in its
# proof. Every POST is logged as one JSON line with its path and body.
write_fleet_tasks_stub() {  # <path>
  cat > "$1" <<'PY'
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

TASKS, PORT_FILE, LOG = sys.argv[1], sys.argv[2], sys.argv[3]
EDITABLE = ("title", "body", "priority", "repo", "owner", "due_at", "batch_tag",
            "asked_person", "options_json")


def load():
    with open(TASKS, encoding="utf-8") as fh:
        return json.load(fh)


def has_words(body):
    return isinstance(body.get("captain_words"), str) and body["captain_words"].strip() != ""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def reply(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        url = urlparse(self.path)
        rows = load()["tasks"]
        if url.path == "/api/tasks":
            lane = parse_qs(url.query).get("lane", [None])[0]
            rows = [t for t in rows if (t["lane"] == lane if lane else t["lane"] not in ("done", "dropped"))]
            self.reply(200, {"count": len(rows), "tasks": rows})
            return
        parts = url.path.split("/")
        row = next((t for t in rows if len(parts) == 4 and t["id"] == parts[3]), None)
        if row is None:
            self.reply(404, {"error": "not_found", "message": "task not found"})
            return
        self.reply(200, {"task": row, "claim": None, "deps": [], "events": []})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length).decode() if length else ""
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"path": self.path, "body": json.loads(raw or "{}")}) + "\n")
        parts = urlparse(self.path).path.split("/")
        data = load()
        body = json.loads(raw or "{}")
        if urlparse(self.path).path == "/api/tasks":
            kind = body.get("kind") or "task"
            row = {
                "id": body.get("id") or "ft-new",
                "legacy_id": None,
                "title": body.get("title") or "",
                "body": body.get("body") or "",
                "lane": "inbox" if kind in ("idea", "noticed") else (body.get("lane") or "ready"),
                "kind": kind,
                "repo": body.get("repo"),
                "domain": body.get("domain") or "fleet",
                "priority": body.get("priority") or "p2",
                "owner": body.get("owner") or "fleet",
                "options_json": body.get("options_json"),
                "proof_json": None,
                "created_by": "operator",
                "created_at": "2026-10-27T12:00:00.000Z",
                "updated_at": "2026-10-27T12:00:00.000Z",
                "wake_at": None,
                "due_at": None,
                "claim": None,
            }
            data["tasks"].append(row)
            with open(TASKS, "w", encoding="utf-8") as fh:
                json.dump(data, fh)
            self.reply(201, {"task": row, "claim": None, "deduped": False})
            return
        row = next((t for t in data["tasks"] if len(parts) == 5 and t["id"] == parts[3]), None)
        if row is None:
            self.reply(404, {"error": "not_found", "message": "task not found"})
            return
        words_needed = {"error": "captain_words_required", "message": "captain_words required"}
        idea = row["kind"] == "idea"
        if parts[4] == "edit":
            for key in EDITABLE:
                if key in body:
                    row[key] = body[key]
        elif parts[4] == "lane":
            if body.get("expected_lane") and body["expected_lane"] != row["lane"]:
                self.reply(409, {"error": "lane_mismatch", "message": "lane moved"})
                return
            leaves_triage = body["lane"] in ("done", "dropped") or (body["lane"] == "ready" and row["lane"] == "inbox")
            if idea and leaves_triage and not has_words(body):
                self.reply(400, words_needed)
                return
            row["lane"] = body["lane"]
        elif parts[4] == "done":
            if idea and not has_words(body):
                self.reply(400, words_needed)
                return
            row.update(lane="done", closed_at="2026-10-27T12:00:00.000Z")
            if has_words(body):
                row["proof_json"] = {"captain_words": body["captain_words"]}
        else:
            self.reply(404, {"error": "not_found", "message": "no route"})
            return
        with open(TASKS, "w", encoding="utf-8") as fh:
            json.dump(data, fh)
        self.reply(200, {"task": row})


server = HTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()
PY
}

FT_STUB_PID=''
stop_fleet_tasks_stub() {
  [ -z "$FT_STUB_PID" ] || kill "$FT_STUB_PID" 2>/dev/null
  FT_STUB_PID=''
  return 0
}
trap 'stop_fleet_tasks_stub; fm_test_cleanup' EXIT

# On a fleet-tasks home his skip, drop or build reaches the store with his
# words: the store refuses a superuser's close or lift of an idea without
# them. A markdown home's answers (test_snooze_and_answer_follow_his_word)
# pass no words flag, which its tasks-axi would refuse.
test_a_fleet_tasks_answer_carries_his_words() {
  local home stub dir i=0 out url idea rows='' words_tmp
  if ! command -v python3 >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 \
    || ! tasks-axi "done" --help 2>&1 | grep -q -- '--words-file' \
    || ! tasks-axi show --help 2>&1 | grep -q -- --any-home; then
    echo "skip: a fleet-tasks answer needs python3, jq and a tasks-axi whose done takes --words-file and that keeps to one home"
    return 0
  fi
  home="$TMP_ROOT/ft-answer"
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  printf 'backend = "fleet-tasks"\n' > "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_fake_exit0 "$(fm_fakebin "$home")" tmux treehouse no-mistakes gh gh-axi
  dir="$TMP_ROOT/ft-stub"
  mkdir -p "$dir"
  for idea in idea-ft-skip idea-ft-drop idea-ft-build; do
    rows="$rows${rows:+,}$(jq -cn --arg id "$idea" \
      '{id: $id, legacy_id: null, title: "Idea \($id)", body: "Noticed 2026-10-20 by t1.", lane: "inbox",
        kind: "idea", repo: null, domain: "fleet", priority: "p2", owner: "fleet",
        options_json: {note: "intake: waits for the Monday triage"}, proof_json: null,
        created_by: "operator", created_at: "2026-10-20T12:00:00.000Z",
        updated_at: "2026-10-20T12:00:00.000Z", wake_at: null, due_at: null, claim: null}')"
  done
  printf '{"tasks": [%s]}\n' "$rows" > "$dir/tasks.json"
  : > "$dir/requests.log"
  stub="$dir/stub.py"
  write_fleet_tasks_stub "$stub"
  python3 -I "$stub" "$dir/tasks.json" "$dir/port" "$dir/requests.log" &
  FT_STUB_PID=$!
  while [ ! -s "$dir/port" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/port" ] || fail "the Fleet Tasks stub did not start"
  url="http://127.0.0.1:$(cat "$dir/port")"
  words_tmp="$TMP_ROOT/ft-tmp"
  mkdir -p "$words_tmp"
  ft_noticed() {
    TMPDIR="$words_tmp" TASKS_AXI_FLEET_TASKS_URL="$url" FLEET_TASKS_TOKEN=test-operator-token \
      TASKS_AXI_FLEET_TASKS_SESSION=fm-noticed-test noticed "$home" "$@"
  }
  out=$(ft_noticed answer idea-ft-skip skip --words "Not now" 2>&1) || fail "skip on a fleet-tasks home failed: $out"
  assert_equals "closed: idea-ft-skip (the captain answered skip)" "$out" "skip did not close the idea"
  out=$(ft_noticed answer idea-ft-drop drop --words "Drop it" 2>&1) || fail "drop on a fleet-tasks home failed: $out"
  assert_equals "closed: idea-ft-drop (the captain answered drop)" "$out" "drop did not close the idea"
  out=$(ft_noticed answer idea-ft-build build --words "Build it" 2>&1) || fail "build on a fleet-tasks home failed: $out"
  assert_equals "built: idea-ft-build (out of intake, ready to dispatch)" "$out" "build did not lift the idea"
  stop_fleet_tasks_stub
  assert_equals "done done ready" \
    "$(jq -r '[.tasks[] | .lane] | join(" ")' "$dir/tasks.json")" "the store rows did not land in their lanes"
  assert_equals "Not now" "$(jq -r '.tasks[] | select(.id == "idea-ft-skip") | .proof_json.captain_words' "$dir/tasks.json")" \
    "the skip's close did not record his words"
  assert_equals "Drop it" "$(jq -r 'select(.path | endswith("/idea-ft-drop/done")) | .body.captain_words' "$dir/requests.log")" \
    "the drop's close did not carry his words"
  assert_equals "Build it" "$(jq -r 'select(.path | endswith("/idea-ft-build/lane")) | .body.captain_words' "$dir/requests.log")" \
    "the build's lift did not carry his words"
  assert_contains "$(jq -r '.tasks[] | select(.id == "idea-ft-build") | .body' "$dir/tasks.json")" \
    "Intake answer 2026-10-27: build - Build it" "the build did not record his words in the body too"
  assert_equals "" "$(find "$words_tmp" -mindepth 1 -print)" "the staged copy of his words was left behind"
  pass "on a fleet-tasks home his skip, drop and build reach the store with his words"
}

test_a_fleet_tasks_idea_stays_in_inbox() {
  local home stub dir i=0 out url
  if ! command -v python3 >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 \
    || ! tasks-axi show --help 2>&1 | grep -q -- --any-home; then
    echo "skip: fleet-tasks inbox test needs python3, jq and a home-scoped tasks-axi"
    return 0
  fi
  home="$TMP_ROOT/ft-inbox"
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  printf 'backend = "fleet-tasks"\n' > "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_fake_exit0 "$(fm_fakebin "$home")" tmux treehouse no-mistakes gh gh-axi
  dir="$TMP_ROOT/ft-inbox-stub"
  mkdir -p "$dir"
  printf '{"tasks": []}\n' > "$dir/tasks.json"
  : > "$dir/requests.log"
  stub="$dir/stub.py"
  write_fleet_tasks_stub "$stub"
  python3 -I "$stub" "$dir/tasks.json" "$dir/port" "$dir/requests.log" &
  FT_STUB_PID=$!
  while [ ! -s "$dir/port" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/port" ] || fail "the Fleet Tasks stub did not start"
  url="http://127.0.0.1:$(cat "$dir/port")"
  out=$(TASKS_AXI_FLEET_TASKS_URL="$url" FLEET_TASKS_TOKEN=test-operator-token \
    TASKS_AXI_FLEET_TASKS_SESSION=fm-noticed-test \
    noticed "$home" file idea keep-in-inbox --title "Keep ideas in inbox" --why "So Launchpad intake sees them" --from t1 2>&1) \
    || fail "filing an idea on a fleet-tasks home failed: $out"
  stop_fleet_tasks_stub
  assert_equals "filed: idea-keep-in-inbox" "$out" "idea filing output differed"
  assert_equals "inbox" "$(jq -r '.tasks[] | select(.id == "idea-keep-in-inbox") | .lane' "$dir/tasks.json")" \
    "idea landed outside inbox on a fleet-tasks home"
  assert_contains "$(jq -r '.tasks[] | select(.id == "idea-keep-in-inbox") | .options_json.note' "$dir/tasks.json")" \
    "intake: waits for the Monday triage" "intake hold note was lost"
  pass "on a fleet-tasks home a newly filed idea stays in inbox with its intake metadata"
}

test_a_call_item_waits_in_intake_and_never_dispatches
test_intake_is_no_captain_call
test_a_fleet_tasks_answer_carries_his_words
test_a_fleet_tasks_idea_stays_in_inbox
test_snooze_and_answer_follow_his_word
test_a_new_row_naming_a_known_path_gets_a_similar_hint
test_a_new_row_naming_a_known_case_closed_or_mate_row_gets_a_similar_hint
test_a_secondmate_hands_ideas_and_calls_to_the_main_home
test_a_main_home_files_a_nova_named_ship_a_secondmate_launched
test_a_duplicate_attaches_evidence
test_closed_items_come_back_or_stay_answered
test_refusals
test_a_kind_prefixed_slug_is_refused
test_a_firstmate_ship_on_the_nova_repo_files_under_its_own_id
test_collect_reads_the_report_then_notes
test_collect_ids_stay_spawnable_and_name_a_repo
test_collect_names_a_line_it_could_not_file
test_a_noticed_line_is_a_row_on_its_second_sighting
test_collect_names_an_idea_it_added_but_could_not_hold
test_an_idea_whose_hold_fails_is_not_left_unheld
test_a_refiled_idea_is_held_only_when_never_held
test_close_settles_an_item_and_list_keeps_answered_ones
test_now_marks_an_item_urgent
test_a_fix_on_its_own_waits_for_the_triage
test_a_routine_item_is_never_held_for_him
test_a_call_refile_holds_only_a_row_never_held
test_waiting_lists_each_aged_call_once
test_the_drain_shows_only_urgent_items
test_unseen_drops_closed_rows_and_keeps_titles_whole
