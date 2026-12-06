#!/usr/bin/env bash
# Release gate for a tag. Each of the module's CI and Full workflows must pass on the tagged
# commit, found in this order:
#   a. a successful run on that sha that is a nightly (`schedule`), a push to
#      main (push CI, and Full, which runs on every push to main), or a
#      `workflow_dispatch` on the tag. It is reused as it is: the commit is
#      the same, and a push run on main covers what a dispatch would (what
#      ci.yaml's deferred macOS jobs run, full.yaml's macOS legs plus ci.yaml's
#      Linux jobs run too);
#   b. otherwise, while a nightly or main-push run on that sha is still in
#      progress, the gate waits for it instead of starting a second one;
#   c. otherwise the newest `workflow_dispatch` run on the tag and sha. When
#      there is none, the workflow is dispatched on the tag, which runs every
#      job with caches (only the nightly and `uncached` dispatches run cold).
#   d. for the Full workflow only, before step c dispatches: a proof on an
#      ancestor. The gate walks the first-parent history of the tagged commit
#      (at most RELEASE_GATE_ANCESTORS, default 50 commits) to the nearest
#      commit S0 whose Full run (nightly or main push) passed, and accepts it
#      when `.github/macos_relevance.sh S0 <sha> --module <module>` says the
#      diff S0..sha is inert for the macOS legs (exit 0): no path of it can
#      change what those legs build, by the default-deny list in
#      .github/macos_inert_paths.txt. Both shas are logged and written to the
#      job summary as "macOS proof" and, when GITHUB_OUTPUT is set, as the
#      step output `macos-proof=<S0> <run url>` (the release notes show it). The walk stops at the first ancestor whose
#      diff is relevant, and never applies when a run on the sha itself failed.
#      CI (Linux and Windows) is not covered by this: step a/b/c apply to it
#      unchanged, exactly per sha.
# A failed run whose failed jobs are all infrastructure (a lost runner) is rerun, see classify_failed_jobs.
# Every poll judges the run's current status, so a rerun of failed jobs can
# turn a failed run into a pass. Exits 0 only when both workflows passed. While it
# waits for a run it prints the run's job states (how many queued, running,
# done, and which are queued), so a long wait shows where it is stuck.
#
# Usage: release_gate.sh [--dry-run] <tag> <sha>
#   --dry-run makes every read call and says what the gate would do about a failed run (which job ids it would rerun, or
#   that the failure is real) without rerunning or dispatching anything; it stops after saying so.
# Env: GH_TOKEN (for gh) and REPO (owner/name). Tests shorten the waits with:
#   RELEASE_GATE_POLL_SECONDS     (default 60)
#   RELEASE_GATE_DEADLINE_MINUTES (default 350)
#   RELEASE_GATE_APPEAR_SECONDS   (default 300: how long a new dispatch may take
#                                  to show up in the run list)
#   RELEASE_GATE_MAX_RETRIES      (default 2: reruns of failed jobs per workflow after an infrastructure failure)
#   RELEASE_GATE_RETRY_MIN_MINUTES (default 30: no rerun when fewer minutes are left before the deadline)
#   RELEASE_GATE_ANCESTORS        (default 50: commits step d walks back)
#   RELEASE_GATE_MODULE           (default dart: the --module of the classifier)
#   RELEASE_GATE_RELEVANCE        (default <repository>/.github/macos_relevance.sh)
set -o errexit -o nounset -o pipefail

# The module's CI and Full workflow files: this repository holds both modules,
# so the names carry the module's prefix. A test names its own through
# RELEASE_GATE_WORKFLOWS (space separated).
read -r -a workflows <<<"${RELEASE_GATE_WORKFLOWS:-flutter-ci.yaml flutter-full.yaml}"
module="${RELEASE_GATE_MODULE:-flutter}"
# A dispatch of the CI workflow with its `full` input set carries the Full
# workflow's jobs as `full / ...` jobs of that one run. Such a run is judged
# as a CI run (its conclusion includes them, as the workflow's `conclusion` job
# lists `full`); it is not a Full proof, which is a run of the Full workflow.

if [ "${1:-}" = "--dry-run" ]; then
  RELEASE_GATE_DRY_RUN=1
  shift
fi
if [ "$#" -ne 2 ]; then
  echo "usage: release_gate.sh [--dry-run] <tag> <sha>" >&2
  exit 2
fi
tag="$1"
sha="$2"
: "${GH_TOKEN:?release_gate: GH_TOKEN is required}"
: "${REPO:?release_gate: REPO is required}"
poll_seconds="${RELEASE_GATE_POLL_SECONDS:-60}"
appear_seconds="${RELEASE_GATE_APPEAR_SECONDS:-300}"
deadline=$(( $(date +%s) + ${RELEASE_GATE_DEADLINE_MINUTES:-350} * 60 ))

# list_runs <workflow> [commit]: the workflow's runs on the commit (default: the
# tagged sha), as a JSON array.
#
# A PARTIAL RUN IS NEVER A PROOF: a dispatch of Full that named `legs` is titled "... (partial: <legs>)"
# (flutter-full.yaml's run-name) and ran only some legs. Every reader below works on this list, so it
# leaves such runs out, whatever their conclusion or event.
list_runs() {
  gh run list --repo "$REPO" --workflow "$1" --commit "${2:-$sha}" --limit 50 \
    --json databaseId,createdAt,status,conclusion,event,headBranch,headSha,url,displayTitle |
    jq -c '[.[] | select(((.displayTitle // "") | startswith("Flutter Full (partial: ")) | not)]'
}

# A run that proves the sha: a nightly, a push to main, or a dispatch on the tag
# (reported bare or as a full ref).
proving='.headSha == $sha and (.event == "schedule" or (.event == "push" and .headBranch == "main") or (.event == "workflow_dispatch" and (.headBranch == $tag or .headBranch == ("refs/tags/" + $tag))))'

# proof <runs>: "<event> <url>" of the newest successful proving run, or empty.
proof() {
  jq -r --arg sha "$sha" --arg tag "$tag" "[.[] | select($proving and .conclusion == \"success\")] | sort_by(.createdAt) | last | if . == null then empty else \"\\(.event) \\(.url)\" end" <<<"$1"
}

# main_in_progress <runs>: URL of a nightly or main-push run on the sha that has
# not completed yet, or empty.
main_in_progress() {
  jq -r --arg sha "$sha" '[.[] | select(.headSha == $sha and .status != "completed" and (.event == "schedule" or (.event == "push" and .headBranch == "main")))] | sort_by(.createdAt) | last | .url // empty' <<<"$1"
}

# dispatch_run <runs>: the newest workflow_dispatch run on the tag and sha. The
# tag may be reported bare or as a full ref; either names the same dispatch.
dispatch_run() {
  jq -c --arg tag "$tag" --arg sha "$sha" '[.[] | select(.event == "workflow_dispatch" and (.headBranch == $tag or .headBranch == ("refs/tags/" + $tag)) and .headSha == $sha)] | sort_by(.createdAt) | last // empty' <<<"$1"
}

# summary <line>: appends to the job summary when there is one.
summary() {
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$1" >>"$GITHUB_STEP_SUMMARY"; fi
}

# step_output <key> <value>: appends to the step's outputs when there are any (the release job
# reads `macos-proof` into its notes: "<S0> <run url>" of the ancestor proof).
step_output() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1=$2" >>"$GITHUB_OUTPUT"; fi
}

# describe_run <url>: one line on the run's jobs (counts by status and the queued
# ones), so a long wait shows whether the run is stuck for a runner. Failing to
# read the jobs is said, not hidden, and never fails the gate.
describe_run() {
  local id="${1##*/}" jobs
  if ! jobs="$(gh run view "$id" --repo "$REPO" --json jobs 2>/dev/null)"; then
    echo "release_gate:   run $id: job states unavailable (gh run view failed)"
    return 0
  fi
  jq -r --arg id "$id" '
    .jobs as $j
    | ([$j[] | select(.status == "queued")] | map(.name)) as $q
    | "release_gate:   run \($id): \([$j[] | select(.status == "completed")] | length) jobs done, \([$j[] | select(.status == "in_progress")] | length) running, \($q | length) queued"
      + (if ($q | length) > 0 then " (queued: \($q | join(", ")))" else "" end)' <<<"$jobs"
}

# failed_on_sha <runs>: URL of a completed main-push or nightly run on the sha that
# failed (not cancelled), or empty: a real failure on the commit itself is not
# overridden by an ancestor's proof.
failed_on_sha() {
  jq -r --arg sha "$sha" '[.[] | select(.headSha == $sha and .status == "completed" and .conclusion == "failure" and (.event == "schedule" or (.event == "push" and .headBranch == "main")))] | sort_by(.createdAt) | last | .url // empty' <<<"$1"
}

# ancestor_proof <workflow>: for the Full workflow, "<S0> <url>" of the nearest
# first-parent ancestor with a passing nightly or main-push run whose diff to the
# sha is macOS-inert; empty when there is none. Says why on stdout lines starting
# with "release_gate:" through stderr so the caller's capture stays clean.
ancestor_proof() {
  local wf="$1" relevance max s n=0 rc out runs url
  relevance="${RELEASE_GATE_RELEVANCE:-$(git rev-parse --show-toplevel)/.github/macos_relevance.sh}"
  max="${RELEASE_GATE_ANCESTORS:-50}"
  if [ ! -f "$relevance" ]; then
    echo "release_gate: $wf: no ancestor proof: $relevance does not exist at this commit" >&2
    return 0
  fi
  if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
    echo "release_gate: $wf: no ancestor proof: the checkout is shallow (the gate job needs fetch-depth: 0)" >&2
    return 0
  fi
  while read -r s; do
    [ "$s" = "$sha" ] && continue
    n=$((n + 1))
    rc=0
    out="$(bash "$relevance" "$s" "$sha" --module "$module" 2>&1)" || rc=$?
    if [ "$rc" -eq 1 ]; then
      echo "release_gate: $wf: no ancestor proof: the diff from ${s:0:12} to ${sha:0:12} is relevant to the macOS legs ($(grep -c . <<<"$out") paths, first: $(head -n 1 <<<"$out"))" >&2
      return 0
    elif [ "$rc" -ne 0 ]; then
      echo "release_gate: $wf: no ancestor proof: macos_relevance.sh failed (exit $rc): $out" >&2
      return 0
    fi
    if ! runs="$(list_runs "$wf" "$s")"; then
      echo "release_gate: $wf: listing runs of ancestor ${s:0:12} failed; no ancestor proof this poll" >&2
      return 0
    fi
    url="$(jq -r --arg sha "$s" '[.[] | select(.headSha == $sha and .conclusion == "success" and (.event == "schedule" or (.event == "push" and .headBranch == "main")))] | sort_by(.createdAt) | last | .url // empty' <<<"$runs")"
    if [ -n "$url" ]; then
      echo "$s $url"
      return 0
    fi
  done < <(git rev-list --first-parent --max-count="$((max + 1))" "$sha")
  echo "release_gate: $wf: no ancestor proof within $n commits of $sha" >&2
}


# --- Infrastructure failures (REL-01) ---------------------------------------------------------------------------
# A required run that failed only because of infrastructure has its failed jobs rerun (`gh run rerun --failed`), at most
# RELEASE_GATE_MAX_RETRIES times per workflow (default 2), and only while at least RELEASE_GATE_RETRY_MIN_MINUTES
# (default 30) are left before the deadline: the job cap is 6 h, so a retry that cannot finish is not started.
# Every failed job of the run, except the workflow's fan-in job, is classified by its annotations:
#   - "lost communication with the server": the runner was lost, infrastructure, retried (up to the cap above); so is
#     "received a shutdown signal" when the run itself was not cancelled (a person's cancel leaves it too);
#   - "exceeded the maximum execution time" (a job-level time limit): a hang that is flaky more often than a code
#     failure; retried at most ONCE per workflow, logged as "timeout, retrying once"; a second one is real;
#   - a job `cancelled` with none of those, in a run that is not itself `cancelled`: infrastructure (a run cancelled
#     as a whole is a person's cancel);
#   - anything else, a step-level "The operation was canceled." included: a real failure, and the gate fails at once.
# The fan-in job of a workflow (`conclusion`, named `Conclusion` in the Flutter workflows: "Fail if any job failed") fails
# whenever any other job does and says only "Process completed with exit code 1."; it is found by name in the
# workflow file and set aside, so it neither makes the failure real nor counts as the cause. A run whose only failed job
# is the fan-in is a real failure (nothing explains it).
max_retries="${RELEASE_GATE_MAX_RETRIES:-2}"
retry_min_minutes="${RELEASE_GATE_RETRY_MIN_MINUTES:-30}"
workflow_dir="${RELEASE_GATE_WORKFLOW_DIR:-}"
runner_lost_re='lost communication with the server'
shutdown_re='received a shutdown signal'
timeout_re='exceeded the maximum execution time'

# fan_in_names <workflow file name> [prefix] [depth]: the display names of the workflow's fan-in job (key `conclusion`), one
# per line, and those of the local reusable workflows it calls, prefixed the way GitHub names their jobs
# ("full / Conclusion": the caller job's name, then the called workflow's job).
fan_in_names() {
  local dir="$workflow_dir" file name caller called prefix="${2:-}" depth="${3:-0}"
  [ -n "$dir" ] || dir="$(git rev-parse --show-toplevel 2>/dev/null)/.github/workflows"
  file="$dir/$1"
  if [ ! -f "$file" ]; then
    echo "release_gate:   $1: no workflow file at $file; no fan-in job is set aside" >&2
    return 0
  fi
  name="$(awk '/^  conclusion:/ {in_job = 1; next} in_job && /^  [A-Za-z0-9_-]+:/ {in_job = 0} in_job && /^    name:/ {sub(/^    name: */, ""); gsub(/"/, ""); print; exit}' "$file")"
  echo "${prefix}${name:-conclusion}"
  [ "$depth" -lt 2 ] || return 0
  # callers: "<job display name>\t<called workflow file>" for every job that `uses:` a local workflow
  while IFS=$'\t' read -r caller called; do
    [ -n "$called" ] || continue
    fan_in_names "$called" "${prefix}${caller} / " "$((depth + 1))"
  done < <(awk '/^  [A-Za-z0-9_-]+:/ {key = $1; sub(/:$/, "", key); disp = key} /^    name:/ && key != "" {n = $0; sub(/^    name: */, "", n); gsub(/"/, "", n); disp = n} /^    uses: \.\/\.github\/workflows\// {u = $2; sub(/^\.\/\.github\/workflows\//, "", u); print disp "\t" u}' "$file")
}

# classify_failed_jobs <run id> <run conclusion> <workflow>: 0 when the run's failed jobs (the fan-in set aside) are all
# infrastructure or timeouts; sets CLASS_KIND to `timeout` when one of them is a timeout, else `infra`. Says each decision
# on stdout, with the job ids it would rerun.
CLASS_KIND=infra
classify_failed_jobs() {
  local id="$1" run_conclusion="$2" wf="$3" jobs_json row job_id job_name job_conclusion annotations total=0 ok=0 fan_in
  CLASS_KIND=infra
  fan_in="$(fan_in_names "$wf")"
  if ! jobs_json="$(gh run view "$id" --repo "$REPO" --json jobs)"; then
    echo "release_gate:   run $id: cannot read its jobs (gh run view failed); treating the failure as real"
    return 1
  fi
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    job_id="$(jq -r .databaseId <<<"$row")"
    job_name="$(jq -r .name <<<"$row")"
    job_conclusion="$(jq -r .conclusion <<<"$row")"
    if grep -qxF -- "$job_name" <<<"$fan_in"; then
      echo "release_gate:   job '$job_name' ($job_id): the fan-in job; set aside"
      continue
    fi
    total=$((total + 1))
    if ! annotations="$(gh api "repos/$REPO/check-runs/$job_id/annotations" --paginate)"; then
      echo "release_gate:   job '$job_name' ($job_id): cannot read its annotations; treating it as a real failure"
      continue
    fi
    # Order matters. A job-level time limit and a lost runner are infrastructure even in a run that ended `cancelled`
    # (the real 47615025930 was cancelled by its time limit). A shutdown signal is what a person's cancel of a
    # self-hosted run leaves too, so it counts only when the run itself was not cancelled; so does a bare `cancelled` job.
    if jq -e --arg re "$timeout_re" 'any(.[]?; (.message // "") | test($re))' <<<"$annotations" >/dev/null; then
      echo "release_gate:   job '$job_name' ($job_id): exceeded its time limit: timeout, retrying once"
      CLASS_KIND=timeout
      ok=$((ok + 1))
      RERUN_IDS="$RERUN_IDS $job_id"
    elif jq -e --arg re "$runner_lost_re" 'any(.[]?; (.message // "") | test($re))' <<<"$annotations" >/dev/null; then
      echo "release_gate:   job '$job_name' ($job_id): runner lost ('$(jq -r --arg re "$runner_lost_re" '[.[] | select((.message // "") | test($re)) | .message][0] | .[0:70]' <<<"$annotations")'): infrastructure"
      ok=$((ok + 1))
      RERUN_IDS="$RERUN_IDS $job_id"
    elif [ "$run_conclusion" = cancelled ]; then
      echo "release_gate:   job '$job_name' ($job_id): the run is cancelled and the job shows no runner loss or time limit: a cancel by a person, not infrastructure"
    elif jq -e --arg re "$shutdown_re" 'any(.[]?; (.message // "") | test($re))' <<<"$annotations" >/dev/null; then
      echo "release_gate:   job '$job_name' ($job_id): the runner received a shutdown signal in a run that is not cancelled: infrastructure"
      ok=$((ok + 1))
      RERUN_IDS="$RERUN_IDS $job_id"
    elif [ "$job_conclusion" = cancelled ]; then
      echo "release_gate:   job '$job_name' ($job_id): cancelled while the run was not: infrastructure"
      ok=$((ok + 1))
      RERUN_IDS="$RERUN_IDS $job_id"
    else
      echo "release_gate:   job '$job_name' ($job_id): concluded '$job_conclusion' with no runner-loss or time-limit annotation: a real failure"
    fi
  done < <(jq -c '.jobs[] | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out")' <<<"$jobs_json")
  [ "$total" -gt 0 ] && [ "$ok" -eq "$total" ]
}

retries=()
timeout_retries=()
rerun_url=()
rerun_until=()
RERUN_IDS=""
dry_run="${RELEASE_GATE_DRY_RUN:-0}"
dry_stop=0

# retry_infra <workflow index> <run url> <run conclusion>: 0 when the run's failure is infrastructure and its failed
# jobs were rerun (or a rerun asked a moment ago has not shown yet), 1 when the failure stands. With
# RELEASE_GATE_DRY_RUN=1 (`--dry-run`) every read call is made and the decision is printed, but nothing is rerun.
retry_infra() {
  local i="$1" url="$2" run_conclusion="$3" id now remaining
  id="${url##*/}"
  now="$(date +%s)"
  if [ "${rerun_url[i]:-}" = "$url" ] && [ "$now" -lt "${rerun_until[i]:-0}" ]; then
    echo "release_gate: ${workflows[$i]}: the rerun of $url was requested; waiting for it to start"
    return 0
  fi
  echo "release_gate: ${workflows[$i]}: run $url concluded '$run_conclusion'; looking at its failed jobs"
  if [ "${retries[i]:-0}" -ge "$max_retries" ]; then
    echo "release_gate: ${workflows[$i]}: already rerun ${retries[i]:-0} times (RELEASE_GATE_MAX_RETRIES=$max_retries); the failure stands"
    return 1
  fi
  RERUN_IDS=""
  classify_failed_jobs "$id" "$run_conclusion" "${workflows[$i]}" || { echo "release_gate: ${workflows[$i]}: the failure is real; no rerun"; return 1; }
  if [ "$CLASS_KIND" = timeout ] && [ "${timeout_retries[i]:-0}" -ge 1 ]; then
    echo "release_gate: ${workflows[$i]}: a job hit its time limit again after a rerun: a real failure; no rerun"
    return 1
  fi
  remaining=$(((deadline - now) / 60))
  if [ "$remaining" -lt "$retry_min_minutes" ]; then
    echo "release_gate: ${workflows[$i]}: only $remaining minutes left before the deadline (a rerun needs $retry_min_minutes); not rerunning"
    return 1
  fi
  if [ "$dry_run" = 1 ]; then
    echo "release_gate: dry-run: ${workflows[$i]}: would run 'gh run rerun $id --failed' (failed job ids to rerun:$RERUN_IDS; $CLASS_KIND; $remaining minutes left)"
    dry_stop=1
    return 0
  fi
  if ! gh run rerun "$id" --repo "$REPO" --failed; then
    echo "release_gate: ${workflows[$i]}: gh run rerun $id --failed failed; the failure stands"
    return 1
  fi
  retries[i]=$((${retries[i]:-0} + 1))
  if [ "$CLASS_KIND" = timeout ]; then timeout_retries[i]=$((${timeout_retries[i]:-0} + 1)); fi
  rerun_url[i]="$url"
  rerun_until[i]=$((now + appear_seconds))
  echo "release_gate: ${workflows[$i]}: failed jobs are infrastructure ($CLASS_KIND:$RERUN_IDS); reran the failed jobs of $url (retry ${retries[i]} of $max_retries, $remaining minutes left)"
  summary "release gate: reran the failed jobs of $url after an infrastructure failure ($CLASS_KIND; retry ${retries[i]} of $max_retries)"
}

passed=()
dispatched_at=()
for _ in "${workflows[@]}"; do
  passed+=(0)
  dispatched_at+=("")
done

while true; do
  waiting=""
  for i in "${!workflows[@]}"; do
    wf="${workflows[$i]}"
    if [ "${passed[$i]}" = 1 ]; then
      continue
    fi
    if ! runs="$(list_runs "$wf")"; then
      echo "release_gate: $wf: listing runs failed; retrying"
      waiting="$waiting $wf"
      continue
    fi
    found="$(proof "$runs")"
    if [ -n "$found" ]; then
      case "${found%% *}" in
        schedule) kind="nightly" ;;
        push) kind="main push" ;;
        *) kind="dispatched" ;;
      esac
      echo "release_gate: $wf: reusing $kind run ${found#* }"
      passed[i]=1
      continue
    fi
    busy="$(main_in_progress "$runs")"
    if [ -n "$busy" ]; then
      echo "release_gate: $wf: waiting for run $busy on this commit"
      describe_run "$busy"
      waiting="$waiting $wf"
      continue
    fi
    run="$(dispatch_run "$runs")"
    if [ -z "$run" ]; then
      # A failed push or nightly run on the sha whose failures are all infrastructure is rerun before a dispatch
      # starts a second one.
      failed_main="$(failed_on_sha "$runs")"
      if [ -z "${dispatched_at[i]}" ] && [ -n "$failed_main" ] && retry_infra "$i" "$failed_main" failure; then
        waiting="$waiting $wf"
        continue
      fi
      from_ancestor=""
      if [ -z "${dispatched_at[i]}" ] && [[ "$wf" == *full.yaml ]]; then
        if [ -n "$(failed_on_sha "$runs")" ]; then
          echo "release_gate: $wf: no ancestor proof: a run on this commit failed ($(failed_on_sha "$runs"))"
        else
          from_ancestor="$(ancestor_proof "$wf")"
        fi
      fi
      if [ -n "$from_ancestor" ]; then
        echo "release_gate: $wf: no run on ${sha:0:12}; macOS proof from ancestor ${from_ancestor%% *} (${from_ancestor#* }): the diff to $sha is macOS-inert"
        summary "macOS proof: ${from_ancestor%% *} (${from_ancestor#* }) for $wf; diff to $sha is macOS-inert (.github/macos_relevance.sh --module $module)"
        step_output macos-proof "${from_ancestor%% *} ${from_ancestor#* }"
        passed[i]=1
        continue
      fi
      if [ "$dry_run" = 1 ] && [ -z "${dispatched_at[i]}" ]; then
        echo "release_gate: dry-run: $wf: no run on $tag to judge; would dispatch it"
        passed[i]=1
        continue
      fi
      if [ -z "${dispatched_at[i]}" ]; then
        gh workflow run "$wf" --repo "$REPO" --ref "$tag"
        echo "release_gate: $wf: dispatched run on $tag ($sha)"
        dispatched_at[i]="$(date +%s)"
      elif [ "$(date +%s)" -ge $(( dispatched_at[i] + appear_seconds )) ]; then
        echo "release_gate: $wf: the dispatched run did not appear within ${appear_seconds}s"
        exit 1
      fi
      waiting="$waiting $wf"
      continue
    fi
    status="$(jq -r .status <<<"$run")"
    conclusion="$(jq -r '.conclusion // ""' <<<"$run")"
    url="$(jq -r .url <<<"$run")"
    if [ "$status" != completed ]; then
      waiting="$waiting $wf"
    elif [ "$conclusion" = success ]; then
      echo "release_gate: $wf: dispatched run passed: $url"
      passed[i]=1
    elif retry_infra "$i" "$url" "$conclusion"; then
      waiting="$waiting $wf"
    else
      echo "release_gate: $wf: run $url concluded '$conclusion'; refusing to release $tag"
      echo "$runs" | jq .
      exit 1
    fi
  done
  if [ "$dry_stop" = 1 ]; then
    echo "release_gate: dry-run: stopping after the decision above; nothing was rerun or dispatched"
    exit 0
  fi
  if [ -z "$waiting" ]; then
    echo "release_gate: ${workflows[*]} passed for $tag ($sha)"
    exit 0
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "release_gate: timed out waiting for:$waiting (tag $tag, $sha)"
    summary "release gate timed out for:$waiting (tag $tag, $sha); see the job log for the awaited runs' job states"
    exit 1
  fi
  echo "release_gate: waiting for:$waiting ..."
  sleep "$poll_seconds"
done
