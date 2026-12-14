#!/usr/bin/env bash
# Contract tests for .github/workflows/ci.yml's runner-spend safeguards.
#
# Origin: the 2026-09-12 GitHub Actions starvation incident. firstmate CI had no
# concurrency deduplication, so every superseded PR head kept its full job
# fan-out, and four jobs carried no timeout at all. These tests hold both
# safeguards: PR runs supersede within one PR while close main pushes keep only
# the newest run, and every CI job carries a finite hang tripwire drawn from the
# three-tier timeout policy that docs/fm-test-portable-shards.md "Timeouts"
# owns (fast, normal, heavy), so no job drifts back to a one-off number.
#
# They hold the affected-shard planning wiring: every job that consumes the
# plan job's output runs a gate step after its checkout and gates every later
# step on it, label events other than full-ci run nothing under prefixed
# names in their own non-cancelling group, and full-ci and workflow_dispatch
# run every job. What the plan selects is tests/fm-ci-plan.test.sh's subject.
#
# They also hold the outside pull request gate the maintainer approved in
# DOP-167 (keep public CI within GitHub's 40-job limit): a PR from an author
# without write access runs only the quick checks and a failing Full suite
# verdict until the full-ci label is added, the label and later pushes run the
# whole suite, any other label neither starts nor cancels a run, and close main
# pushes keep only the newest run.
#
# They also hold the draft gate (audit item a1-32): a draft runs only the quick
# checks and a failing Ready for review verdict in a group of its own, and
# marking it ready runs the full suite once on its head.
#
# They also hold the fork opt-out: the repository variables FM_CI_SKIP_PUSH and
# FM_CI_SKIP_MACOS let a fork skip the push run and the macOS job through a
# job-level condition, while with neither set every job runs exactly as before.
#
# The workflow is parsed as YAML and its concurrency and job-level `if`
# expressions are resolved against simulated pull_request and push contexts,
# so the assertions describe what GitHub would do, not how the file happens
# to be spelled.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CI_WORKFLOW="$ROOT/.github/workflows/ci.yml"

assert_present "$CI_WORKFLOW" ".github/workflows/ci.yml is missing"
command -v ruby >/dev/null 2>&1 \
  || fail "ruby is required to parse .github/workflows/ci.yml as YAML"

# Evaluate the subset of GitHub's expression language that ci.yml uses -
# string literals, context lookups (including object filters such as
# labels.*.name, simulated as arrays), the status functions, contains(), !,
# ==, !=, &&, ||, and parentheses - against a simulated context hash, following the
# documented operator precedence, the case-insensitive string comparison, and
# the `a || b` fallback that returns the first truthy operand rather than a
# boolean. The status functions read the simulated outcome of the needed jobs
# from the context key "needs.status" (success, failure, or cancelled), which
# defaults to success. Each ruby -e below prepends this so every resolver shares one
# evaluator.
# shellcheck disable=SC2016  # the ${{ }} below is Ruby text, not a shell expansion
EXPRESSION_RUBY='
require "strscan"
class Expression
  def self.evaluate(source, context)
    new(source, context).parse
  end

  STATUS_FUNCTIONS = %w[always() success() failure() cancelled()].freeze

  # A job or step `if` is a bare expression or one wrapped in ${{ }}, an
  # absent condition means the job runs, and a condition that calls no status
  # function gets the implicit success() check GitHub documents.
  def self.condition(raw, context)
    source = raw.to_s.strip
    source = Regexp.last_match(1) if source =~ /\A\$\{\{(.*)\}\}\z/m
    source = "success()" if source.empty?
    source = "success() && (#{source})" unless new(source, context).status_check?
    truthy?(evaluate(source, context))
  end

  # A result is truthy unless it is false, nil, or the empty string.
  def self.truthy?(value)
    value != false && !value.nil? && value != ""
  end

  def initialize(source, context)
    @context = context
    @tokens = []
    scanner = StringScanner.new(source)
    until scanner.eos?
      next if scanner.skip(/\s+/)
      if scanner.scan(/\x27([^\x27]*)\x27/) then @tokens << [:string, scanner[1]]
      elsif scanner.scan(/\|\||&&|==|!=|[()!,]/) then @tokens << [:operator, scanner.matched]
      elsif scanner.scan(/[A-Za-z_][\w.\-*]*(?:\(\))?/) then @tokens << [:name, scanner.matched]
      else raise "unsupported expression syntax at: #{scanner.rest}"
      end
    end
  end

  def status_check?
    @tokens.any? { |kind, value| kind == :name && STATUS_FUNCTIONS.include?(value) }
  end

  def parse
    result = parse_or
    raise "unexpected trailing token: #{@tokens.first.inspect}" unless @tokens.empty?
    result
  end

  private

  def take?(operator)
    return false unless @tokens.first == [:operator, operator]
    @tokens.shift
    true
  end

  def parse_or
    left = parse_and
    while take?("||")
      right = parse_and
      left = Expression.truthy?(left) ? left : right
    end
    left
  end

  def parse_and
    left = parse_comparison
    while take?("&&")
      right = parse_comparison
      left = Expression.truthy?(left) ? right : left
    end
    left
  end

  def parse_comparison
    left = parse_unary
    loop do
      operator = ["==", "!="].find { |candidate| take?(candidate) } or break
      right = parse_unary
      unless left.class == right.class
        raise "the resolver only compares operands of one type: #{left.inspect} #{operator} #{right.inspect}"
      end
      equal = left.is_a?(String) ? left.casecmp?(right) : left == right
      left = operator == "==" ? equal : !equal
    end
    left
  end

  def parse_unary
    return !Expression.truthy?(parse_unary) if take?("!")
    parse_primary
  end

  def parse_primary
    if take?("(")
      inner = parse_or
      raise "missing closing parenthesis" unless take?(")")
      return inner
    end
    kind, value = @tokens.shift
    raise "expected an operand, got #{kind.inspect}" unless kind == :string || kind == :name
    return value if kind == :string
    if STATUS_FUNCTIONS.include?(value)
      status = @context.fetch("needs.status", "success")
      return value == "always()" || value == "#{status}()"
    end
    # The two non-PR verdict names format a single numeric run ID.
    if value == "format" && take?("(")
      template = parse_or
      raise "expected a single placeholder" unless template.scan(/{[^}]*}/) == ["{0}"]
      raise "missing run id" unless take?(",")
      number = parse_or.to_s
      raise "expected numeric id" unless number.match?(/\A[0-9]+\z/)
      raise "missing closing parenthesis" unless take?(")")
      return template.sub("{0}", number)
    end
    if value == "contains" && take?("(")
      haystack = parse_or
      raise "contains() takes two arguments" unless take?(",")
      needle = parse_or
      raise "missing closing parenthesis" unless take?(")")
      return Array(haystack).any? { |item| item.to_s.casecmp?(needle.to_s) } if haystack.is_a?(Array)
      return haystack.to_s.downcase.include?(needle.to_s.downcase)
    end
    raise "unresolvable context reference: #{value}" unless @context.key?(value)
    @context.fetch(value)
  end
end
'

# Build a simulated GitHub context from KEY=VALUE overrides on top of an
# outside contributor's fork PR synchronize event: no labels, no write access,
# fork variables unset, and needed jobs successful. Short keys: event, action,
# label (the label an event adds), labels (comma-separated labels on the PR),
# association, head (head repository), number, run_id, skip_push, skip_macos,
# draft (true or false: whether the PR was a draft when its event fired),
# needs (success, failure, or
# cancelled: the needed jobs' results that job conditions and the Full suite
# verdict read), outcome (how every job that runs concludes, read only by
# published_checks). A push or workflow_dispatch event has no pull request, so
# its PR fields are empty and its draft flag is null, as GitHub leaves them.
# Each resolver prepends this.
# shellcheck disable=SC2016  # Ruby text, not shell expansions
CONTEXT_RUBY='
def simulated_context(workflow_name, overrides)
  o = {
    "event" => "pull_request", "action" => "synchronize", "label" => "",
    "labels" => "", "association" => "NONE", "head" => "contributor/firstmate",
    "number" => "108", "run_id" => "900001", "skip_push" => "", "skip_macos" => "", "protected_suite" => "",
    "draft" => "false", "needs" => "success", "outcome" => "success",
  }
  if overrides.any? { |pair| pair == "event=push" }
    o.merge!("action" => "", "association" => "", "head" => "", "number" => "")
  end
  overrides.each do |pair|
    key, value = pair.split("=", 2)
    raise "unknown context key #{key}" unless o.key?(key)
    o[key] = value.to_s
  end
  {
    "github.workflow" => workflow_name,
    "github.repository" => "kunchenguid/firstmate",
    "github.event_name" => o["event"],
    "github.event.action" => o["action"],
    "github.event.label.name" => o["label"],
    "github.event.pull_request.labels.*.name" => o["labels"].split(","),
    "github.event.pull_request.author_association" => o["association"],
    "github.event.pull_request.head.repo.full_name" => o["head"],
    "github.event.pull_request.number" => o["number"],
    "github.event.pull_request.draft" => o["event"] == "pull_request" ? o["draft"] == "true" : nil,
    "github.run_id" => o["run_id"],
    "vars.FM_CI_SKIP_PUSH" => o["skip_push"],
    "vars.FM_CI_SKIP_MACOS" => o["skip_macos"],
    "vars.FM_CI_FULL_SUITE_REQUIRED" => o["protected_suite"],
    "needs.status" => o["needs"],
    "needs.*.result" => [o["needs"]],
    "simulated.outcome" => o["outcome"],
  }
end

# Whether the workflow triggers start a run for this simulated event at all:
# a pull_request action outside on.pull_request.types (the GitHub default when
# absent is opened, synchronize, reopened) starts no run and publishes nothing.
# Psych reads the bare key `on` as true.
def triggered?(doc, context)
  return true unless context["github.event_name"] == "pull_request"
  triggers = doc[true] || doc["on"]
  types = triggers.fetch("pull_request", nil).to_h.fetch("types", %w[opened synchronize reopened])
  types.include?(context["github.event.action"])
end

def interpolate(raw, context)
  raw.to_s.gsub(/\$\{\{(.+?)\}\}/m) { Expression.evaluate(Regexp.last_match(1), context).to_s }
end
'

# Resolve the workflow's concurrency contract under one simulated event and
# print "<group><TAB><cancel-in-progress>".
resolve_concurrency() {  # [KEY=VALUE]...
  ruby -ryaml -e "$EXPRESSION_RUBY" -e "$CONTEXT_RUBY" -e '
doc = YAML.load_file(ARGV.shift)
concurrency = doc.fetch("concurrency")
context = simulated_context(doc.fetch("name"), ARGV)
puts [interpolate(concurrency.fetch("group"), context),
      interpolate(concurrency.fetch("cancel-in-progress"), context)].join("\t")
' "$CI_WORKFLOW" "$@"
}

# Print, one per line in workflow order, the jobs whose job-level `if`
# resolves true under one simulated context; an unset repository variable
# reads as the empty string, as GitHub documents.
jobs_running_under() {  # [KEY=VALUE]...
  ruby -ryaml -e "$EXPRESSION_RUBY" -e "$CONTEXT_RUBY" -e '
doc = YAML.load_file(ARGV.shift)
context = simulated_context(doc.fetch("name"), ARGV)
exit unless triggered?(doc, context)
doc.fetch("jobs").each do |name, job|
  puts name if Expression.condition(job["if"], context)
end
' "$CI_WORKFLOW" "$@"
}

# Run one job's steps under one simulated context exactly as the runner
# would: each step's env expressions are resolved, then its script runs under
# bash with that environment. Prints the scripts' output; the exit status is
# the job's. Only the verdict jobs, whose steps are self-contained shell, are
# run this way.
run_job_steps() {  # <job> [KEY=VALUE]...
  local job=$1 script
  shift
  script=$(ruby -ryaml -rshellwords -e "$EXPRESSION_RUBY" -e "$CONTEXT_RUBY" -e '
doc = YAML.load_file(ARGV.shift)
job = ARGV.shift
context = simulated_context(doc.fetch("name"), ARGV)
doc.fetch("jobs").fetch(job).fetch("steps").each do |step|
  env = step.fetch("env", {}).map { |k, v| "#{k}=#{interpolate(v, context).shellescape}" }.join(" ")
  puts "#{env} bash -c #{step.fetch("run").shellescape} || exit $?"
end
' "$CI_WORKFLOW" "$job" "$@") || fail "could not resolve the $job steps"
  bash -c "$script" 2>&1
}

run_full_suite_verdict() { run_job_steps full-suite "$@"; }
run_ready_verdict() { run_job_steps ready-for-review "$@"; }

# Print the checks one simulated run publishes, one "<name><TAB><conclusion>"
# per line: GitHub publishes a check for every job, running or skipped, so a
# skipped job still appears with conclusion skipped. Matrix jobs are expanded
# even when skipped, the stricter assumption about how GitHub names them. Job
# conditions read the needs prerequisite status as given; every running job
# concludes with the simulated outcome, the Full suite verdict is executed by
# run_full_suite_verdict with that outcome as its needed jobs' results, and the
# Ready for review verdict fails when its own steps fail and otherwise
# concludes with the simulated outcome.
published_checks() {  # [KEY=VALUE]...
  local rows
  rows=$(job_results "$@") || exit 1
  [ -n "$rows" ] || return 0
  printf '%s\n' "$rows" | cut -f1,2
}

# Print the conclusion GitHub gives one simulated run, "success" or "failure":
# the run fails when a job that ran failed and that job's continue-on-error
# resolves false, as GitHub documents. A failed run, not a failed check, is
# what mails its actor a "Run failed" notification. Job conclusions follow
# published_checks.
run_conclusion() {  # [KEY=VALUE]...
  local rows
  rows=$(job_results "$@") || exit 1
  printf '%s\n' "$rows" | awk -F '\t' '$2 == "failure" && $3 != "true" { failed = 1 } END { print failed ? "failure" : "success" }'
}

# Print one "<name><TAB><conclusion><TAB><continue-on-error>" line per check
# one simulated run publishes, under the rules published_checks describes.
job_results() {  # [KEY=VALUE]...
  local rows name conclusion allowed outcome=success arg
  for arg in "$@"; do
    case $arg in outcome=*) outcome=${arg#outcome=} ;; esac
  done
  rows=$(ruby -ryaml -e "$EXPRESSION_RUBY" -e "$CONTEXT_RUBY" -e '
doc = YAML.load_file(ARGV.shift)
context = simulated_context(doc.fetch("name"), ARGV)
exit unless triggered?(doc, context)
doc.fetch("jobs").each do |id, job|
  runs = Expression.condition(job["if"], context)
  matrix = job.dig("strategy", "matrix") || {}
  expansions = matrix.empty? ? [{}] : matrix.flat_map { |k, values| values.map { |v| { "matrix.#{k}" => v.to_s } } }
  # This fork names a lint partition "<k>of<n>" from the matrix size.
  expansions = expansions.map { |extra| extra.merge("strategy.job-total" => expansions.length.to_s) }
  expansions.each do |extra|
    name = interpolate(job.fetch("name", id), context.merge(extra))
    conclusion = !runs ? "skipped" : %w[full-suite ready-for-review].include?(id) ? "verdict:#{id}" : context.fetch("simulated.outcome")
    allowed = interpolate(job.fetch("continue-on-error", false), context.merge(extra))
    puts [name, conclusion, allowed].join("\t")
  end
end
' "$CI_WORKFLOW" "$@") || fail "could not resolve the published checks"
  [ -n "$rows" ] || return 0
  while IFS=$'\t' read -r name conclusion allowed; do
    case $conclusion in
      verdict:full-suite)
        if run_full_suite_verdict "$@" needs="$outcome" >/dev/null; then conclusion=success; else conclusion=failure; fi
        ;;
      verdict:ready-for-review)
        if run_ready_verdict "$@" >/dev/null; then conclusion=$outcome; else conclusion=failure; fi
        ;;
    esac
    printf '%s\t%s\t%s\n' "$name" "$conclusion" "$allowed"
  done <<<"$rows"
}

# Print the PR's visible checks after several runs on one head, given in the
# order their checks finish: per check name, the later run's check replaces
# the earlier one, as GitHub and bin/fm-pr-merge.sh's newest-check handling
# both read it. Each argument is one run's KEY=VALUE list.
checks_after_runs() {  # <run KEY=VALUE list>...
  local run all=
  for run in "$@"; do
    # shellcheck disable=SC2086  # each argument is a deliberate word list
    all=$all$(published_checks $run)$'\n' || exit 1
  done
  printf '%s' "$all" | awk -F '\t' 'NF { latest[$1] = $2; if (!($1 in seen)) { seen[$1] = 1; names[n++] = $1 } }
    END { for (i = 0; i < n; i++) print names[i] "\t" latest[names[i]] }'
}

job_timeout() {
  ruby -ryaml -e '
puts YAML.load_file(ARGV[0]).fetch("jobs").fetch(ARGV[1]).fetch("timeout-minutes", "none")
' "$CI_WORKFLOW" "$1"
}

# Tier membership is the executable inventory of the timeout policy: a new job
# must join a tier, and a job-level value outside these tiers is exactly the
# one-off number the policy removed.
FAST_TIER_JOBS='plan test-coverage invariants tests-timing-aggregate ready-for-review full-suite'
NORMAL_TIER_JOBS='lint tests-portable-parallel-1 tests-portable-parallel-2 tests-portable-serial macos-stock-bash'
HEAVY_TIER_JOBS='tests-herdr tests-hc'

# Print the one timeout every listed job shares; fail on any disagreement.
tier_timeout() {  # <tier> <job>...
  local tier=$1 job first actual
  shift
  first=
  for job in "$@"; do
    actual=$(job_timeout "$job") || fail "could not read the $job timeout"
    case "$actual" in ''|*[!0-9]*) fail "$job ($tier tier) has no integer timeout, got $actual" ;; esac
    if [ -z "$first" ]; then
      first=$actual
    elif [ "$actual" != "$first" ]; then
      fail "$tier tier jobs must share one timeout, got $first and $actual ($job)"
    fi
  done
  printf '%s\n' "$first"
}

# Print every job id in the workflow, one per line.
workflow_jobs() {
  ruby -ryaml -e 'puts YAML.load_file(ARGV[0]).fetch("jobs").keys' "$CI_WORKFLOW"
}

group_of() { printf '%s\n' "$1" | cut -f1; }
cancel_of() { printf '%s\n' "$1" | cut -f2; }

test_pr_pushes_supersede_within_one_pr() {
  local first second
  first=$(resolve_concurrency number=108 run_id=900001) || fail "could not resolve PR concurrency"
  second=$(resolve_concurrency number=108 run_id=900002) || fail "could not resolve PR concurrency"
  [ "$(group_of "$first")" = "$(group_of "$second")" ] \
    || fail "two runs of one PR must share a concurrency group, got $(group_of "$first") and $(group_of "$second")"
  [ "$(cancel_of "$first")" = true ] \
    || fail "PR runs must cancel the in-progress run, got $(cancel_of "$first")"
  pass "a newer push to one PR supersedes that PR's in-flight CI"
}

test_separate_prs_do_not_cancel_each_other() {
  local one two
  one=$(resolve_concurrency number=108 run_id=900001) || fail "could not resolve PR concurrency"
  two=$(resolve_concurrency number=109 run_id=900003) || fail "could not resolve PR concurrency"
  [ "$(group_of "$one")" != "$(group_of "$two")" ] \
    || fail "distinct PRs must not share a concurrency group ($(group_of "$one"))"
  pass "distinct PRs get distinct concurrency groups"
}

# DOP-167 "newest merge's run only": main pushes share one group that cancels
# the older run, and never share a group with a PR run.
test_main_pushes_keep_only_the_newest_run() {
  local first second pr
  first=$(resolve_concurrency event=push run_id=900010) || fail "could not resolve push concurrency"
  second=$(resolve_concurrency event=push run_id=900011) || fail "could not resolve push concurrency"
  pr=$(resolve_concurrency number=108 run_id=900012) || fail "could not resolve PR concurrency"
  [ "$(group_of "$first")" = "$(group_of "$second")" ] \
    || fail "main pushes must share one concurrency group, got $(group_of "$first") and $(group_of "$second")"
  [ "$(cancel_of "$first")" = true ] \
    || fail "a newer main push must cancel the older main run, got $(cancel_of "$first")"
  [ "$(group_of "$first")" != "$(group_of "$pr")" ] \
    || fail "a PR run must never share the main push group ($(group_of "$first"))"
  pass "close main pushes keep only the newest run, apart from every PR group"
}

# DOP-167: adding any other label neither starts nor cancels a run, while the
# full-ci label joins the PR's group so it replaces the quick-check run.
test_only_the_full_ci_label_joins_the_pr_group() {
  local push other another full
  push=$(resolve_concurrency number=108 run_id=900020) || fail "could not resolve PR concurrency"
  other=$(resolve_concurrency number=108 run_id=900021 action=labeled label=bug labels=bug) \
    || fail "could not resolve unrelated label concurrency"
  another=$(resolve_concurrency number=108 run_id=900022 action=labeled label=documentation labels=bug,documentation) \
    || fail "could not resolve unrelated label concurrency"
  full=$(resolve_concurrency number=108 run_id=900023 action=labeled label=full-ci labels=full-ci) \
    || fail "could not resolve full-ci label concurrency"
  [ "$(group_of "$other")" != "$(group_of "$push")" ] && [ "$(group_of "$other")" != "$(group_of "$another")" ] \
    || fail "an unrelated label event must get its own group, got $(group_of "$other")"
  [ "$(cancel_of "$other")" = false ] \
    || fail "an unrelated label event must not cancel anything, got $(cancel_of "$other")"
  [ "$(group_of "$full")" = "$(group_of "$push")" ] && [ "$(cancel_of "$full")" = true ] \
    || fail "the full-ci label must supersede within the PR group, got $full"
  pass "only the full-ci label joins and supersedes the PR's group; other labels cancel nothing"
}

QUICK_JOBS='plan test-coverage invariants ready-for-review full-suite'
# What a draft runs: the quick checks and the Ready for review verdict.
DRAFT_JOBS='plan test-coverage invariants ready-for-review'

# DOP-167 direction A: an outside PR without the label runs only the quick
# checks and the Full suite verdict, which fails naming the label.
test_outside_pr_without_label_runs_only_quick_checks() {
  local action association actual out
  # The associations open fork PRs to firstmate carried on 2026-10-29.
  for association in CONTRIBUTOR FIRST_TIME_CONTRIBUTOR NONE; do
    for action in opened synchronize reopened; do
      actual=$(jobs_running_under action="$action" association="$association" | tr '\n' ' ') \
        || fail "could not resolve outside $association $action jobs"
      [ "$actual" = "$QUICK_JOBS " ] \
        || fail "an unlabelled outside PR ($association, $action) must run only $QUICK_JOBS, ran: $actual"
    done
  done
  if out=$(run_full_suite_verdict); then
    fail "the Full suite verdict must fail on an unlabelled outside PR:"$'\n'"$out"
  fi
  printf '%s\n' "$out" | grep -q 'full-ci' \
    || fail "the Full suite failure must name the full-ci label, got:"$'\n'"$out"
  pass "an unlabelled outside PR runs only the quick checks and a failing Full suite naming full-ci"
}

# DOP-167: the full-ci label and every later push run the whole suite, and the
# verdict then follows the lanes.
test_full_ci_label_runs_the_whole_suite() {
  local all actual out
  all=$(workflow_jobs | tr '\n' ' ') || fail "could not list ci.yml jobs"
  actual=$(jobs_running_under action=labeled label=full-ci labels=full-ci | tr '\n' ' ') \
    || fail "could not resolve full-ci label jobs"
  [ "$actual" = "$all" ] || fail "adding full-ci must run every job, ran: $actual"
  actual=$(jobs_running_under labels=bug,full-ci | tr '\n' ' ') || fail "could not resolve labelled push jobs"
  [ "$actual" = "$all" ] || fail "a later push to a full-ci PR must run every job, ran: $actual"
  out=$(run_full_suite_verdict labels=full-ci) \
    || fail "the Full suite verdict must pass on a labelled PR whose lanes passed:"$'\n'"$out"
  if out=$(run_full_suite_verdict labels=full-ci needs=failure); then
    fail "the Full suite verdict must fail when a lane failed:"$'\n'"$out"
  fi
  if out=$(run_full_suite_verdict labels=full-ci needs=cancelled); then
    fail "the Full suite verdict must fail when a lane was cancelled:"$'\n'"$out"
  fi
  pass "the full-ci label and later pushes run every job, and the verdict follows the lanes"
}

# DOP-167: main, own branches and write-access authors run everything as today.
test_trusted_runs_are_unchanged() {
  local all context actual out
  all=$(workflow_jobs | tr '\n' ' ') || fail "could not list ci.yml jobs"
  for context in event=push association=OWNER association=MEMBER association=COLLABORATOR head=kunchenguid/firstmate; do
    actual=$(jobs_running_under "$context" | tr '\n' ' ') || fail "could not resolve jobs for $context"
    [ "$actual" = "$all" ] || fail "$context must run every job as before, ran: $actual"
    out=$(run_full_suite_verdict "$context") \
      || fail "the Full suite verdict must pass for $context when its lanes passed:"$'\n'"$out"
  done
  pass "main pushes, own branches and write-access authors still run every job and pass the verdict"
}

# Draft gate (docs/fork-decisions/2026-11-24-ci-draft-gate.md): a draft runs
# only the quick checks, whoever opened it and whatever labels it carries, and
# its Ready for review verdict fails saying to mark it ready, which passes on
# every run that is not a draft.
test_draft_pr_runs_only_quick_checks() {
  local context actual out
  for context in "head=kunchenguid/firstmate action=opened" "head=kunchenguid/firstmate action=synchronize" \
    "association=OWNER action=reopened" "labels=full-ci action=synchronize" \
    "labels=full-ci action=labeled label=full-ci" "action=synchronize"; do
    # shellcheck disable=SC2086  # each context is a deliberate word list
    actual=$(jobs_running_under $context draft=true | tr '\n' ' ') || fail "could not resolve draft jobs for $context"
    [ "$actual" = "$DRAFT_JOBS " ] || fail "a draft PR ($context) must run only $DRAFT_JOBS, ran: $actual"
  done
  if out=$(run_ready_verdict head=kunchenguid/firstmate draft=true); then
    fail "the Ready for review verdict must fail on a draft PR:"$'\n'"$out"
  fi
  printf '%s\n' "$out" | grep -q 'mark it ready for review' \
    || fail "the Ready for review failure on a draft must say to mark it ready, got:"$'\n'"$out"
  for context in "head=kunchenguid/firstmate" "action=ready_for_review" "event=push" \
    "event=workflow_dispatch action= association= head= number="; do
    # shellcheck disable=SC2086  # each context is a deliberate word list
    out=$(run_ready_verdict $context) || fail "the Ready for review verdict must pass off a draft ($context):"$'\n'"$out"
  done
  pass "a draft PR runs only the quick checks and a failing Ready for review saying to mark it ready"
}

# Marking a draft ready runs the full suite on its head, under the same trust
# gate as a push: an own-branch PR runs every job, an unlabelled outside PR
# still waits for full-ci.
test_ready_for_review_runs_the_whole_suite() {
  local all actual out
  all=$(workflow_jobs | tr '\n' ' ') || fail "could not list ci.yml jobs"
  actual=$(jobs_running_under action=ready_for_review head=kunchenguid/firstmate | tr '\n' ' ') \
    || fail "could not resolve ready_for_review jobs"
  [ "$actual" = "$all" ] || fail "marking an own-branch PR ready must run every job, ran: $actual"
  out=$(run_full_suite_verdict action=ready_for_review head=kunchenguid/firstmate) \
    || fail "the Full suite verdict must pass on a ready PR whose lanes passed:"$'\n'"$out"
  actual=$(jobs_running_under action=ready_for_review | tr '\n' ' ') || fail "could not resolve outside ready_for_review jobs"
  [ "$actual" = "$QUICK_JOBS " ] || fail "marking an unlabelled outside PR ready must still run only $QUICK_JOBS, ran: $actual"
  pass "marking a PR ready runs the full suite under the same full-ci gate as a push"
}

# A draft's runs keep their own group, so a draft run GitHub starts after the
# ready run cannot cancel it, while the ready run and later pushes share the
# PR's ordinary group and supersede one another.
test_draft_runs_keep_their_own_group() {
  local draft ready push other
  draft=$(resolve_concurrency number=108 run_id=900030 draft=true) || fail "could not resolve draft concurrency"
  ready=$(resolve_concurrency number=108 run_id=900031 action=ready_for_review) || fail "could not resolve ready concurrency"
  push=$(resolve_concurrency number=108 run_id=900032) || fail "could not resolve PR concurrency"
  other=$(resolve_concurrency number=109 run_id=900033 draft=true) || fail "could not resolve draft concurrency"
  [ "$(group_of "$draft")" != "$(group_of "$ready")" ] \
    || fail "a draft run must not share the ready run's group ($(group_of "$draft"))"
  [ "$(group_of "$ready")" = "$(group_of "$push")" ] && [ "$(cancel_of "$push")" = true ] \
    || fail "the ready run and later pushes must supersede within the PR group, got $ready and $push"
  [ "$(group_of "$draft")" != "$(group_of "$other")" ] \
    || fail "distinct draft PRs must not share a concurrency group ($(group_of "$draft"))"
  pass "draft runs keep their own group apart from the ready run, which later pushes supersede"
}

# A draft head never reads as fully tested: its run publishes a failing Ready
# for review and skipped lanes and Full suite, and only the ready run's results
# make it green. Ready for review needs no other job, so the ready run clears
# that failure at once, while GitHub creates Full suite only once its lanes
# finish.
test_only_the_ready_run_turns_a_draft_head_green() {
  local before after
  before=$(published_checks head=kunchenguid/firstmate draft=true) || fail "could not resolve the draft run's checks"
  printf '%s\n' "$before" | grep -qx $'Ready for review\tfailure' \
    || fail "a draft run must publish a failing Ready for review, got:"$'\n'"$before"
  printf '%s\n' "$before" | grep -qx $'Not run for draft - Full suite\tskipped' \
    || fail "a draft run must skip Full suite, which would otherwise stay red until the ready run's lanes finish, got:"$'\n'"$before"
  printf '%s\n' "$before" | grep -qx $'Not run for draft - Behavior portable serial 1\tskipped' \
    || fail "a draft run must skip the behavior lanes, got:"$'\n'"$before"
  printf '%s\n' "$before" | grep -q $'^Full suite\t\|^Behavior portable serial 1\t' \
    && fail "a draft run must publish no check under a full-suite job's own name, got:"$'\n'"$before"
  ruby -ryaml -e 'exit(YAML.load_file(ARGV[0]).fetch("jobs").fetch("ready-for-review").key?("needs") ? 1 : 0)' "$CI_WORKFLOW" \
    || fail "Ready for review must need no other job, so the ready run replaces a draft's failure at once"
  after=$(checks_after_runs "head=kunchenguid/firstmate draft=true" \
    "head=kunchenguid/firstmate action=ready_for_review outcome=success") || fail "could not merge the draft and ready runs"
  printf '%s\n' "$after" | grep -qx $'Full suite\tsuccess' \
    || fail "the ready run must leave Full suite passing, got:"$'\n'"$after"
  printf '%s\n' "$after" | grep -qx $'Ready for review\tsuccess' \
    || fail "the ready run must leave Ready for review passing, got:"$'\n'"$after"
  printf '%s\n' "$after" | grep -vqx $'.*\t\\(success\\|skipped\\)' \
    && fail "after the ready run no check may fail, got:"$'\n'"$after"
  # GitHub can start a draft event's run after the ready run on the same head.
  # That late run fails closed on Ready for review, and its skipped jobs carry
  # the draft prefix, so it never masks the ready run's lanes or Full suite.
  after=$(checks_after_runs "head=kunchenguid/firstmate action=ready_for_review outcome=success" \
    "head=kunchenguid/firstmate draft=true") || fail "could not merge the ready and late draft runs"
  printf '%s\n' "$after" | grep -qx $'Ready for review\tfailure' \
    || fail "a late draft run must leave Ready for review failing closed, got:"$'\n'"$after"
  printf '%s\n' "$after" | grep -qx $'Full suite\tsuccess' \
    || fail "a late draft run must leave the ready run's Full suite visible, got:"$'\n'"$after"
  printf '%s\n' "$after" | grep -qx $'Behavior portable serial 1\tsuccess' \
    || fail "a late draft run must leave the ready run's lanes visible, got:"$'\n'"$after"
  pass "a draft head reads failing until the ready run passes it, and a late draft run fails closed without masking it"
}

# A draft's failing Ready for review is a hold, not a fault, so it must not fail
# the run: GitHub mails the actor of every failed run, and that hold was 163 of
# the 220 failed CI runs in the week to 2026-12-04. The check itself stays red,
# which keeps the draft head from reading as fully tested. A draft run whose
# own quick checks fail still fails, and off a draft Ready for review keeps no
# allowance, so any failure of it there still fails the run.
test_a_draft_run_mails_no_failure_but_keeps_its_red_check() {
  local context checks conclusion
  for context in "head=kunchenguid/firstmate action=opened" "head=kunchenguid/firstmate action=synchronize" \
    "association=OWNER action=reopened" "labels=full-ci action=labeled label=full-ci" "action=synchronize"; do
    # shellcheck disable=SC2086  # each context is a deliberate word list
    checks=$(published_checks $context draft=true) || fail "could not resolve the draft run's checks ($context)"
    printf '%s\n' "$checks" | grep -qx $'Ready for review\tfailure' \
      || fail "a draft run ($context) must still publish a failing Ready for review, got:"$'\n'"$checks"
    # shellcheck disable=SC2086  # each context is a deliberate word list
    conclusion=$(run_conclusion $context draft=true) || fail "could not resolve the draft run's conclusion ($context)"
    [ "$conclusion" = success ] \
      || fail "a draft run ($context) whose quick checks pass must conclude success, so GitHub mails no failure, got: $conclusion"
    # shellcheck disable=SC2086  # each context is a deliberate word list
    conclusion=$(run_conclusion $context draft=true outcome=failure) || fail "could not resolve the failing draft run ($context)"
    [ "$conclusion" = failure ] \
      || fail "a draft run ($context) whose quick checks fail must still conclude failure, got: $conclusion"
  done
  for context in "head=kunchenguid/firstmate" "action=ready_for_review head=kunchenguid/firstmate" "event=push" \
    "event=workflow_dispatch action= association= head= number="; do
    # shellcheck disable=SC2086  # each context is a deliberate word list
    checks=$(job_results $context) || fail "could not resolve the run's jobs ($context)"
    local prefix=''
    case "$context" in event=*) prefix='Non-PR 900001 - ' ;; esac
    printf '%s\n' "$checks" | grep -qx "$prefix"$'Ready for review\tsuccess\tfalse' \
      || fail "off a draft ($context) Ready for review must pass with no failure allowance, got:"$'\n'"$checks"
  done
  pass "a draft run concludes success with Ready for review still red, and keeps failing on a real failure"
}

# A late draft run's passing quick checks can replace the ready run's failed
# ones on the same head, so the ready run's Full suite must carry them: it
# needs every job but the timing aggregate and Ready for review, the plan
# included, whose failure would otherwise skip every lane and pass the verdict.
test_full_suite_needs_every_quick_check() {
  local all want actual
  all=$(workflow_jobs) || fail "could not list ci.yml jobs"
  want=$(printf '%s\n' "$all" | grep -vx 'tests-timing-aggregate\|ready-for-review\|full-suite' | LC_ALL=C sort)
  actual=$(ruby -ryaml -e 'puts YAML.load_file(ARGV[0]).fetch("jobs").fetch("full-suite").fetch("needs")' "$CI_WORKFLOW" | LC_ALL=C sort) \
    || fail "could not read the Full suite needs"
  [ "$actual" = "$want" ] \
    || fail "Full suite must need every lane and quick check, the plan included"$'\n'"needs: $(printf '%s' "$actual" | tr '\n' ' ')"$'\n'"wanted: $(printf '%s' "$want" | tr '\n' ' ')"
  pass "Full suite needs every lane and quick check, so a failed plan keeps it red"
}

# DOP-167: another label neither starts nor cancels a run: no job runs, not
# even the Full suite verdict, whose waiting failure the PR's push already
# published (Greptile review on PR #7949: a verdict from that never-cancelled
# run could otherwise finish after, and mask, a later full-ci pass).
test_unrelated_label_starts_no_job() {
  local labels association actual
  while read -r labels association; do
    actual=$(jobs_running_under action=labeled label=bug labels="$labels" association="$association") \
      || fail "could not resolve unrelated label jobs for labels=$labels association=$association"
    [ -z "$actual" ] \
      || fail "an unrelated label (labels=$labels association=$association) must run no job, ran: $(printf '%s' "$actual" | tr '\n' ' ')"
  done <<'TABLE'
bug         NONE
full-ci,bug NONE
bug         OWNER
TABLE
  pass "an unrelated label runs no job on a waiting, labelled or owner PR"
}

# Greptile review on PR #7949: an unrelated label added before full-ci starts
# a run that is never cancelled; even if its checks finish after the approved
# full-ci run, the passing Full suite must stay the visible verdict.
test_late_unrelated_label_run_never_masks_a_full_ci_pass() {
  local after
  after=$(checks_after_runs "outcome=success" \
    "action=labeled label=full-ci labels=bug,full-ci outcome=success" \
    "action=labeled label=bug labels=bug outcome=success") \
    || fail "could not merge the three runs"
  printf '%s\n' "$after" | grep -qx $'Full suite\tsuccess' \
    || fail "a late unrelated label run must leave Full suite passing, got:"$'\n'"$after"
  printf '%s\n' "$after" | grep -qx $'Lint 1of8\tsuccess' \
    || fail "a late unrelated label run must leave the lanes passing, got:"$'\n'"$after"
  pass "a late-finishing unrelated label run leaves a full-ci pass visible"
}

# sequence must leave the earlier failure visible under its own check names.
test_unrelated_label_never_masks_an_earlier_failure() {
  local first label expect want before after name conclusion
  while IFS='|' read -r first label expect; do
    # shellcheck disable=SC2086  # each column is a deliberate word list
    before=$(published_checks $first) || fail "could not resolve the first run for $first"
    # Every canonical check the first run published must hold the expected
    # conclusion, so the label run below has a real failure to mask.
    while IFS=$'\t' read -r name conclusion; do
      case "$expect:$name" in
        all-failed:*) want=failure ;;
        waiting:'Full suite') want=failure ;;
        waiting:'CI plan'|waiting:'Test coverage guard'|waiting:'Repo invariants'|waiting:'Ready for review') want=success ;;
        waiting:*) want=skipped ;;
      esac
      [ "$conclusion" = "$want" ] \
        || fail "the first run ($first) must publish $name as $want before the label event, got $conclusion"
    done <<<"$before"
    after=$(checks_after_runs "$first" "$label") || fail "could not merge runs for $first"
    while IFS=$'\t' read -r name conclusion; do
      printf '%s\n' "$after" | grep -qxF "$name"$'\t'"$conclusion" \
        || fail "after an unrelated label, $name must still read $conclusion (first run: $first), got:"$'\n'"$after"
    done <<<"$before"
  done <<'TABLE'
labels=full-ci outcome=failure|action=labeled label=bug labels=full-ci,bug|all-failed
association=OWNER outcome=failure|action=labeled label=bug labels=bug association=OWNER|all-failed
outcome=success|action=labeled label=bug labels=bug|waiting
TABLE
  pass "an unrelated label after a failed or waiting suite leaves every earlier check as it was"
}

test_every_job_has_a_finite_timeout() {
  local reported
  reported=$(ruby -ryaml -e '
YAML.load_file(ARGV[0]).fetch("jobs").each do |name, job|
  timeout = job["timeout-minutes"]
  next if timeout.is_a?(Integer) && timeout > 0
  puts "#{name}: #{timeout.inspect}"
end
' "$CI_WORKFLOW") || fail "could not read job timeouts from ci.yml"
  [ -z "$reported" ] || fail "these CI jobs have no finite hang tripwire:"$'\n'"$reported"
  pass "every ci.yml job carries a finite timeout"
}

# Every job sits in exactly one tier, and the workflow carries exactly three
# distinct job-level timeouts: one per tier, no one-off numbers.
test_every_job_belongs_to_exactly_one_timeout_tier() {
  local expected actual distinct
  # shellcheck disable=SC2086
  expected=$(printf '%s\n' $FAST_TIER_JOBS $NORMAL_TIER_JOBS $HEAVY_TIER_JOBS | LC_ALL=C sort)
  [ "$(printf '%s\n' "$expected" | LC_ALL=C sort -u)" = "$expected" ] \
    || fail "a job is listed in more than one timeout tier:"$'\n'"$expected"
  actual=$(workflow_jobs | LC_ALL=C sort) || fail "could not list ci.yml jobs"
  [ "$actual" = "$expected" ] \
    || fail "ci.yml jobs and the timeout tiers disagree; every job must join one tier"$'\n'"workflow: $(printf '%s' "$actual" | tr '\n' ' ')"$'\n'"tiers: $(printf '%s' "$expected" | tr '\n' ' ')"
  distinct=$(for job in $expected; do job_timeout "$job"; done | LC_ALL=C sort -u | wc -l | tr -d ' ')
  [ "$distinct" = 3 ] \
    || fail "ci.yml must carry exactly three distinct job timeouts (fast, normal, heavy), got $distinct"
  pass "every ci.yml job belongs to one of the three timeout tiers"
}

# Fast tier: seconds-long checks share one short tripwire in the 5-10 minute band.
test_fast_tier_shares_one_short_tripwire() {
  local fast
  # shellcheck disable=SC2086
  fast=$(tier_timeout fast $FAST_TIER_JOBS) || exit 1
  [ "$fast" -ge 5 ] && [ "$fast" -le 10 ] \
    || fail "fast tier must be a 5-10 minute hang tripwire, got $fast"
  pass "fast tier jobs share one $fast minute tripwire"
}

# Normal tier: every test or lint lane shares ONE fixed 30-minute budget,
# above the fast tier. That budget is a hang tripwire, not a packing estimate.
test_normal_tier_shares_one_budget() {
  local fast normal
  # shellcheck disable=SC2086
  fast=$(tier_timeout fast $FAST_TIER_JOBS) || exit 1
  # shellcheck disable=SC2086
  normal=$(tier_timeout normal $NORMAL_TIER_JOBS) || exit 1
  [ "$normal" -gt "$fast" ] \
    || fail "normal tier ($normal) must exceed the fast tier ($fast)"
  [ "$normal" = 30 ] \
    || fail "normal tier must be the single 30-minute shared budget, got $normal"
  pass "normal tier jobs share one $normal minute budget"
}

# Heavy tier: Herdr alone carries a job-level last-resort backstop above the
# normal tier, while its family-run step owns a tighter tripwire so the
# always() cleanup and timing upload still run after a hang.
test_heavy_tier_keeps_a_step_tripwire_under_a_job_backstop() {
  local normal heavy step
  # shellcheck disable=SC2086
  normal=$(tier_timeout normal $NORMAL_TIER_JOBS) || exit 1
  # shellcheck disable=SC2086
  heavy=$(tier_timeout heavy $HEAVY_TIER_JOBS) || exit 1
  [ "$heavy" -gt "$normal" ] \
    || fail "heavy tier backstop ($heavy) must exceed the normal tier ($normal)"
  [ "$heavy" -ge 60 ] && [ "$heavy" -le 75 ] \
    || fail "heavy tier backstop must stay a 60-75 minute last resort, got $heavy"
  # Each heavy lane's family-run step owns the same 20-minute tripwire shape:
  # its own timeout, an always() cleanup step that must come after it, and a
  # bound below the shared job backstop.
  while read -r lane run_step cleanup_step; do
    step=$(ruby -ryaml -e '
steps = YAML.load_file(ARGV[0]).fetch("jobs").fetch(ARGV[1]).fetch("steps")
index = steps.index { |s| s["id"] == ARGV[2] }
raise "no #{ARGV[2]} step" unless index
teardown = steps.index { |s| s["id"] == ARGV[3] }
raise "no #{ARGV[3]} step" unless teardown
raise "teardown must follow the family-run step" unless teardown > index
raise "teardown must run under always()" unless steps[teardown]["if"].to_s.strip == "always() && steps.gate.outputs.run == \x27true\x27"
puts steps[index].fetch("timeout-minutes", "none")
' "$CI_WORKFLOW" "$lane" "$run_step" "$cleanup_step") || fail "could not read the $lane family-run step"
    case "$step" in ''|*[!0-9]*) fail "the $lane family-run step needs its own timeout-minutes, got $step" ;; esac
    [ "$step" = 20 ] \
      || fail "the $lane family-run step must be the 20-minute tripwire, got $step"
    [ "$step" -lt "$heavy" ] \
      || fail "the $lane step tripwire ($step) must stay below the job backstop ($heavy)"
  done <<'LANES'
tests-herdr run-real-herdr-family cleanup-herdr-lab-sessions
tests-hc run-real-hc-family cleanup-hc-lab-sessions
LANES
  pass "each heavy lane keeps a 20 minute step tripwire under a $heavy minute job backstop"
}

# The fork opt-out is opt-in: with neither variable set every job runs on both
# events, FM_CI_SKIP_PUSH=1 empties only the push run, and FM_CI_SKIP_MACOS=1
# removes only the macOS job. A "-" in the table means the variable is unset.
test_fork_skip_variables_are_opt_in() {
  local all event skip_push skip_macos expected want actual
  all=$(workflow_jobs) || fail "could not list ci.yml jobs"
  printf '%s\n' "$all" | grep -qx macos-stock-bash \
    || fail "the macOS job is missing from ci.yml, so the table below would prove nothing"
  while read -r event skip_push skip_macos expected; do
    [ "$skip_push" != - ] || skip_push=
    [ "$skip_macos" != - ] || skip_macos=
    case $expected in
      all) want=$all ;;
      none) want= ;;
      all-but-macos) want=$(printf '%s\n' "$all" | grep -vx macos-stock-bash) ;;
      *) fail "unknown expectation $expected" ;;
    esac
    actual=$(jobs_running_under event="$event" association=OWNER skip_push="$skip_push" skip_macos="$skip_macos") \
      || fail "could not resolve the job conditions for $event FM_CI_SKIP_PUSH=$skip_push FM_CI_SKIP_MACOS=$skip_macos"
    [ "$actual" = "$want" ] \
      || fail "$event with FM_CI_SKIP_PUSH=$skip_push FM_CI_SKIP_MACOS=$skip_macos must run $expected jobs"$'\n'"ran: $(printf '%s' "$actual" | tr '\n' ' ')"$'\n'"wanted: $(printf '%s' "$want" | tr '\n' ' ')"
  done <<'TABLE'
push         - - all
pull_request - - all
push         1 - none
pull_request 1 - all
pull_request - 1 all-but-macos
push         - 1 all-but-macos
TABLE
  pass "the fork skip variables change nothing unless set, and each skips only its own run or job"
}

# Print true or false: whether one job's job-level `if` resolves true under
# one simulated context.
job_runs_under() {  # <job> [KEY=VALUE]...
  ruby -ryaml -e "$EXPRESSION_RUBY" -e "$CONTEXT_RUBY" -e '
doc = YAML.load_file(ARGV.shift)
job = ARGV.shift
context = simulated_context(doc.fetch("name"), ARGV)
puts Expression.condition(doc.fetch("jobs").fetch(job)["if"], context)
' "$CI_WORKFLOW" "$@"
}

# The aggregate must keep running after a failed lane so its timing summary
# still lands, while the push skip still removes it from a skipped push run.
test_timing_aggregate_still_runs_after_a_failed_lane() {
  local event skip_push expected actual
  while read -r event skip_push expected; do
    [ "$skip_push" != - ] || skip_push=
    actual=$(job_runs_under tests-timing-aggregate event="$event" association=OWNER skip_push="$skip_push" needs=failure) \
      || fail "could not resolve the aggregate condition for $event FM_CI_SKIP_PUSH=$skip_push"
    [ "$actual" = "$expected" ] \
      || fail "after a failed lane, the aggregate on $event with FM_CI_SKIP_PUSH=$skip_push must resolve $expected, got $actual"
  done <<'TABLE'
pull_request - true
push         - true
push         1 false
TABLE
  pass "the timing aggregate still runs after a failed lane unless the push run is skipped"
}

test_label_events_run_all_or_nothing_under_prefixed_names() {
  local all actual
  all=$(workflow_jobs) || fail "could not list ci.yml jobs"
  printf '%s\n' "$all" | grep -qx plan || fail "the plan job is missing from ci.yml"
  actual=$(jobs_running_under action=labeled label=docs labels=docs association=OWNER) \
    || fail "could not resolve the label conditions"
  [ -z "$actual" ] || fail "an unrelated label event must run no job, ran: $(printf '%s' "$actual" | tr '\n' ' ')"
  actual=$(jobs_running_under action=labeled label=full-ci labels=full-ci) || fail "could not resolve the full-ci conditions"
  [ "$actual" = "$all" ] || fail "a full-ci label event must run every job"
  actual=$(jobs_running_under event=workflow_dispatch action= association= head= number=) \
    || fail "could not resolve the dispatch conditions"
  [ "$actual" = "$all" ] || fail "workflow_dispatch must run every job"
  # A job a draft skips takes the draft prefix on a draft, so a draft run's
  # skipped check never shares a name with, or masks, the ready run's.
  ruby -ryaml -e "$EXPRESSION_RUBY" - "$CI_WORKFLOW" "$DRAFT_JOBS" <<'RUBY' || fail "label and draft name prefix contract"
draft_runs = ARGV[1].split
YAML.load_file(ARGV[0]).fetch("jobs").each do |id, job|
  name = job.fetch("name")
  prefix = name[/\A\$\{\{(.+?)\}\}/, 1] or raise "#{id} has no name prefix expression"
  rest = name.sub(/\A\$\{\{.+?\}\}/, "")
  raise "#{id} keeps no own name after its prefix" if rest.strip.empty?
  on_draft = draft_runs.include?(id) ? "" : "Not run for draft - "
  [["labeled", "docs", nil, "Not run for label - "], ["labeled", "full-ci", nil, ""], ["synchronize", "", nil, ""],
   ["synchronize", "", false, ""], ["synchronize", "", true, on_draft], ["labeled", "docs", true, "Not run for label - "]].each do |action, label, draft, want|
    got = Expression.evaluate(prefix, {"github.event_name" => "pull_request", "github.run_id" => "900001", "github.event.action" => action, "github.event.label.name" => label,
      "github.event.pull_request.draft" => draft}).to_s
    raise "#{id} prefix under #{action} #{label.inspect} draft=#{draft.inspect} is #{got.inspect}, wanted #{want.inspect}" unless got == want
  end
end
RUBY
  pass "full-ci and workflow_dispatch run every job, any other label runs none under prefixed names, and a draft's skipped jobs carry the draft prefix"
}

test_plan_consumers_gate_every_later_step() {
  ruby -ryaml - "$CI_WORKFLOW" <<'RUBY' || fail "plan gate contract"
jobs = YAML.load_file(ARGV[0]).fetch("jobs")
# The Full suite verdict needs the plan only for its result, not its output.
consumers = jobs.select { |id, job| id != "full-suite" && Array(job["needs"]).include?("plan") }
expected = %w[lint tests-portable-parallel-1 tests-portable-parallel-2 tests-portable-serial tests-herdr tests-hc macos-stock-bash]
raise "plan consumers are #{consumers.keys.sort}, wanted #{expected.sort}" unless consumers.keys.sort == expected.sort
consumers.each do |id, job|
  steps = job.fetch("steps")
  raise "#{id} must check out first" unless steps[0]["uses"].to_s.start_with?("actions/checkout@")
  gate = steps[1]
  raise "#{id} must run the plan gate second" unless gate["id"] == "gate" && gate["run"].to_s.include?("bin/fm-ci-plan.sh gate")
  raise "#{id} gate must read the plan job output" unless gate.dig("env", "FM_CI_PLAN") == "${{ needs.plan.outputs.plan }}"
  steps[2..].each do |step|
    cond = step["if"].to_s
    label = step["name"] || step["uses"]
    next if cond == "steps.gate.outputs.run != 'true'"
    unless cond == "steps.gate.outputs.run == 'true'" || cond == "always() && steps.gate.outputs.run == 'true'"
      raise "#{id} step #{label.inspect} is not gated (if: #{cond.inspect})"
    end
  end
  runs = steps.select { |step| step["run"].to_s.include?("bin/fm-test-run.sh") }
  runs.each do |step|
    raise "#{id} behavior run must pass the gate's only list" unless step["run"].include?('${FM_CI_ONLY:+--only "$FM_CI_ONLY"}') && step.dig("env", "FM_CI_ONLY") == "${{ steps.gate.outputs.only }}"
  end
end
RUBY
  pass "every plan consumer gates each step after its checkout and gate, and behavior lanes pass the selected scripts"
}

test_ci_matrices_match_executable_partitions() {
  ruby -ryaml -ropen3 - "$CI_WORKFLOW" "$ROOT" <<'RUBY' || fail "CI partition contract"
jobs = YAML.load_file(ARGV[0]).fetch("jobs")
root = ARGV[1]
serial = jobs.fetch("tests-portable-serial").fetch("strategy")
raise "serial failures must not cancel other shards" unless serial.fetch("fail-fast") == false
matrix = serial.fetch("matrix")
raise "unexpected serial dimensions" unless matrix.keys == ["shard"]
shards = matrix.fetch("shard")
lanes, status = Open3.capture2(File.join(root, "bin/fm-test-run.sh"), "--list-lanes")
raise "cannot list runner lanes" unless status.success?
actual = lanes.lines.map(&:strip).select { |l| l.match?(/\Aportable-serial-\d+of\d+\z/) }
expected = shards.map { |s| "portable-serial-#{s}of#{shards.length}" }
raise "CI matrix and runner disagree" unless actual.sort == expected.sort
lint = jobs.fetch("lint").fetch("strategy")
raise "lint failures must not cancel another partition" unless lint.fetch("fail-fast") == false
matrix = lint.fetch("matrix")
raise "unexpected lint dimensions" unless matrix.keys == ["partition"]
parts = matrix.fetch("partition")
roots = parts.flat_map do |p|
  output, result = Open3.capture2(File.join(root, "bin/fm-lint.sh"), "--partition", "#{p}of#{parts.length}", "--list-files")
  raise "unsupported lint partition" unless result.success?
  output.lines.map(&:strip)
end
canonical, result = Open3.capture2({"CI" => "true"}, File.join(root, "bin/fm-lint.sh"), "--list-files")
raise "lint matrix loses or duplicates canonical roots" unless result.success? && roots.sort == canonical.lines.map(&:strip).sort
RUBY
  pass "CI matrices cover every executable serial lane and canonical lint root exactly once"
}

test_ci_keeps_the_timecap_safeguards() {
  ruby -ryaml - "$CI_WORKFLOW" <<'RUBY' || fail "CI timecap safeguards"
doc = YAML.load_file(ARGV[0])
jobs = doc.fetch("jobs")
lint = jobs.fetch("lint")
raise "lint timeout-minutes must stay 30" unless lint.fetch("timeout-minutes") == 30
# Fork-only: eight lint partitions (the lint job's comment owns why).
raise "lint matrix must be eight partitions" unless lint.fetch("strategy").fetch("matrix").fetch("partition") == (1..8).to_a
steps = lint.fetch("steps")
raise "lint must cache pinned tools" unless steps.any? { |s| s["uses"].to_s.start_with?("actions/cache@") }
cache = steps.find { |s| s["uses"].to_s.start_with?("actions/cache@") } or raise "lint cache step missing"
key = cache.dig("with", "key").to_s
installer_hash = "hashFiles('bin/fm-install-shellcheck.sh', 'bin/fm-install-actionlint.sh')"
raise "lint tool cache key must hash the installer scripts" unless key.include?(installer_hash)
raise "lint tool cache key must include runner.os and runner.arch" unless key.include?("runner.os") && key.include?("runner.arch")
raise "lint tool cache key must not hardcode checksums" if key.match?(/[0-9a-f]{64}/)
lint_run = steps.find { |s| s["name"] == "Lint canonical partition" } or raise "lint step missing"
# Fork-only: the plan gate picks whole canonical partitions, so a pull request
# never lints upstream's --changed partitions (see the lint step's comment).
raise "lint must not pass --changed under the plan gate" if lint_run.fetch("run").include?("--changed")
raise "lint must keep FM_LINT_JOBS=1" unless lint_run.dig("env", "FM_LINT_JOBS") == "1"

serial = jobs.fetch("tests-portable-serial")
raise "serial timeout-minutes must stay 30" unless serial.fetch("timeout-minutes") == 30
shards = serial.fetch("strategy").fetch("matrix").fetch("shard")
raise "serial matrix must be 23 shards" unless shards == (1..23).to_a

%w[tests-portable-parallel-1 tests-portable-parallel-2 tests-portable-serial].each do |name|
  job = jobs.fetch(name)
  raise "#{name} timeout-minutes must stay 30" unless job.fetch("timeout-minutes") == 30
  job_steps = job.fetch("steps")
  tool_cache = job_steps.find { |s|
    s["uses"].to_s.start_with?("actions/cache@") && s.dig("with", "path").to_s.include?("fm-ci-tools")
  } or raise "#{name} must cache pinned tools"
  raise "#{name} tool cache key must hash the installer scripts" unless tool_cache.dig("with", "key").to_s.include?(installer_hash)
end

%w[tests-portable-parallel-1 tests-portable-parallel-2].each do |name|
  job = jobs.fetch(name)
  run = job.fetch("steps").find { |s| s["run"].to_s.include?("fm-test-run.sh --lane") } or raise "#{name} run step missing"
  raise "#{name} must run with --jobs 2" unless run.fetch("run").include?("--jobs 2")
end

agg = jobs.fetch("tests-timing-aggregate")
raise "timing aggregate must depend on lint" unless Array(agg["needs"]).include?("lint")
agg_run = agg.fetch("steps").find { |s| s["run"].to_s.include?("fm-ci-budget-warn.sh") } or raise "budget warn step missing"
raise "budget warn must stay a warning, not a failing gate" if agg_run["continue-on-error"]
lint_up = lint.fetch("steps").find { |s| s["name"] == "Upload lint telemetry" } or raise "lint telemetry upload missing"
raise "lint telemetry upload must not fail the lint job when a partition has no files" unless lint_up.dig("with", "if-no-files-found") == "warn"
raise "lint telemetry download must stay a hard dependency of the aggregate" unless agg.fetch("steps").any? { |s| s["name"] == "Download lint telemetry" }

jobs.each do |name, job|
  next unless job.is_a?(Hash)
  # Ready for review's draft-only allowance is pinned by
  # test_a_draft_run_mails_no_failure_but_keeps_its_red_check.
  raise "#{name} must not set continue-on-error" if job["continue-on-error"] && name != "ready-for-review"
  Array(job["steps"]).each do |step|
    raise "#{name} step must not set continue-on-error" if step.is_a?(Hash) && step["continue-on-error"]
  end
end
RUBY
  pass "CI keeps the fork's packing layout, 30-minute caps, lint cache, and warning-only budget check"
}

test_protected_drafts_preserve_both_required_names() {
  local checks after outcome event verdict
  for event in push workflow_dispatch; do
    checks=$(published_checks event="$event" action= association= head= number= protected_suite=1) || fail "cannot simulate $event"
    for verdict in "Ready for review" "Full suite"; do
      printf '%s\n' "$checks" | grep -qx "Non-PR 900001 - $verdict"$'\tsuccess' || fail "$event could supply $verdict"
    done
  done
  checks=$(published_checks protected_suite=1 draft=true) || fail "cannot read protected draft"
  printf '%s\n' "$checks" | grep -qx $'Not run for draft - Ready for review\tskipped' \
    || fail "a protected draft should skip the hold under a separate name"
  if printf '%s\n' "$checks" | grep -Eq $'^(Ready for review|Full suite)\t'; then
    fail "a draft reported a check under a required name"
  fi
  [ "$(run_conclusion protected_suite=1 draft=true outcome=failure)" = failure ] \
    || fail "a protected draft hid a quick check failure"
  for outcome in success failure; do
    after=$(checks_after_runs "head=kunchenguid/firstmate protected_suite=1 action=ready_for_review outcome=$outcome" \
      "head=kunchenguid/firstmate protected_suite=1 draft=true") || fail "cannot combine late draft with ready checks"
    printf '%s\n' "$after" | grep -qx $'Full suite\t'"$outcome" || fail "late draft replaced the suite $outcome"
    printf '%s\n' "$after" | grep -qx $'Ready for review\t'"$outcome" || fail "late draft replaced the ready verdict"
  done
  # A PR result must not erase a failure against a different dispatch base.
  after=$(checks_after_runs "event=workflow_dispatch action= association= head= number= outcome=failure" \
    "event=workflow_dispatch action= association= head= number= run_id=900002 outcome=success" \
    "head=kunchenguid/firstmate protected_suite=1 action=ready_for_review") || fail "cannot combine manual and PR results"
  printf '%s\n' "$after" | grep -qx $'Non-PR 900001 - Full suite\tfailure' || fail "PR hid a failed manual comparison"
  printf '%s\n' "$after" | grep -qx $'Full suite\tsuccess' || fail "required PR verdict missing"
  printf '%s\n' "$after" | grep -qx $'Non-PR 900002 - Full suite\tsuccess' || fail "second manual run missing"
  after=$(checks_after_runs "event=workflow_dispatch action= association= head= number= outcome=failure" \
    "event=workflow_dispatch action= association= head= number= outcome=success") || fail "cannot simulate retry"
  printf '%s\n' "$after" | grep -qx $'Non-PR 900001 - Full suite\tsuccess' || fail "same-run retry did not clear failure"
  checks=$(published_checks protected_suite=typo draft=true) || fail "cannot read unprotected draft"
  printf '%s\n' "$checks" | grep -qx $'Ready for review\tfailure' || fail "invalid setting disabled the hold"
  pass "protected drafts leave both required names to the ready run even after a late event"
}

test_protected_drafts_preserve_both_required_names
test_ci_matrices_match_executable_partitions
test_label_events_run_all_or_nothing_under_prefixed_names
test_plan_consumers_gate_every_later_step
test_ci_keeps_the_timecap_safeguards
test_pr_pushes_supersede_within_one_pr
test_separate_prs_do_not_cancel_each_other
test_main_pushes_keep_only_the_newest_run
test_only_the_full_ci_label_joins_the_pr_group
test_outside_pr_without_label_runs_only_quick_checks
test_full_ci_label_runs_the_whole_suite
test_trusted_runs_are_unchanged
test_draft_pr_runs_only_quick_checks
test_ready_for_review_runs_the_whole_suite
test_draft_runs_keep_their_own_group
test_only_the_ready_run_turns_a_draft_head_green
test_a_draft_run_mails_no_failure_but_keeps_its_red_check
test_full_suite_needs_every_quick_check
test_unrelated_label_starts_no_job
test_late_unrelated_label_run_never_masks_a_full_ci_pass
test_unrelated_label_never_masks_an_earlier_failure
test_fork_skip_variables_are_opt_in
test_timing_aggregate_still_runs_after_a_failed_lane
test_every_job_has_a_finite_timeout
test_every_job_belongs_to_exactly_one_timeout_tier
test_fast_tier_shares_one_short_tripwire
test_normal_tier_shares_one_budget
test_heavy_tier_keeps_a_step_tripwire_under_a_job_backstop
