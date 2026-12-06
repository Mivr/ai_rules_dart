#!/usr/bin/env bash
# Offline test of the Linux e2e relevance (linux_e2e_legs.sh, linux_e2e_legs.txt, linux_e2e_matrix.json) and
# of the `changes` job of flutter-ci.yaml that applies it. Run from anywhere in the repository.
set -o errexit -o nounset -o pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
gh_dir="$repo/.github"
wf="$gh_dir/workflows/flutter-ci.yaml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0
check() { # name, expected, actual
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: expected [$2] got [$3]"; fi
}
ok() { # name, condition result
  if [ "$2" = 0 ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1"; fi
}
all_legs="app,integration,examples,pub_scc,$(jq -r '[.small[].id, .android[].id] | join(",")' "$gh_dir/linux_e2e_matrix.json")"
legs() { printf '%s\n' "$@" | bash "$gh_dir/linux_e2e_legs.sh" "$gh_dir/ci_scope.sh" "$gh_dir/linux_e2e_legs.txt" "$all_legs" | paste -sd, -; }

# --- the classifier ---------------------------------------------------------------------------
check "one workspace" "app" "$(legs rules_flutter/e2e/hello_world/BUILD.bazel)"
check "nested file" "gradle_models_2" "$(legs rules_flutter/e2e/other_line/android/app/build.gradle.kts)"
check "two workspaces, union in leg order" "app,small_apple" "$(legs rules_flutter/e2e/smoke/MODULE.bazel rules_flutter/e2e/codegen/x.dart)"
check "a workspace of no gated leg" "" "$(legs rules_flutter/e2e/ios_example/BUILD.bazel)"
check "shared rules file runs every leg" "$all_legs" "$(legs rules_flutter/flutter/defs.bzl)"
check "rules_dart runs every leg" "$all_legs" "$(legs rules_dart/dart/defs.bzl)"
check "e2e helpers run every leg" "$all_legs" "$(legs rules_flutter/e2e/_compare/BUILD.bazel)"
check "an unknown directory runs every leg" "$all_legs" "$(legs brand_new/file.txt)"
check "a new workspace not in the file runs every leg" "$all_legs" "$(legs rules_flutter/e2e/brand_new/MODULE.bazel)"
check "the classifier itself runs every leg" "$all_legs" "$(legs .github/linux_e2e_legs.txt)"
check "the matrix runs every leg" "$all_legs" "$(legs .github/linux_e2e_matrix.json)"
check "the workflow runs every leg" "$all_legs" "$(legs .github/workflows/flutter-ci.yaml)"
check "an inert path reaches no leg" "" "$(legs rules_dart/docs/guide.md)"
check "inert plus one workspace" "pub_scc" "$(legs rules_dart/docs/guide.md rules_flutter/e2e/pub_scc/BUILD.bazel)"
check "a shared path beside a workspace wins" "$all_legs" "$(legs rules_flutter/e2e/pub_scc/BUILD.bazel rules_flutter/flutter/defs.bzl)"
rc=0
bash "$gh_dir/linux_e2e_legs.sh" "$gh_dir/ci_scope.sh" "$gh_dir/linux_e2e_legs.txt" "$all_legs" < /dev/null 2> "$tmp/err" || rc=$?
check "an empty path list is an error" "2" "$rc"
printf 'own x/* nowhere\n' > "$tmp/bad.txt"
rc=0
echo x/y | bash "$gh_dir/linux_e2e_legs.sh" "$gh_dir/ci_scope.sh" "$tmp/bad.txt" "$all_legs" 2> "$tmp/err" || rc=$?
check "a rule naming an unknown leg is an error" "2" "$rc"
ok "the error names the leg" "$(grep -q "owner 'nowhere'" "$tmp/err"; echo $?)"

# --- the guards ----------------------------------------------------------------------------
python3 -I - "$repo" "$wf" <<'PY' || fail=$((fail + 1))
import json, os, re, sys
repo, wf = sys.argv[1:3]
gh = os.path.join(repo, ".github")
rules = {}
for line in open(os.path.join(gh, "linux_e2e_legs.txt")):
    f = line.split()
    if len(f) == 3 and f[0] == "own":
        m = re.fullmatch(r"rules_flutter/e2e/(\w+)/\*", f[1])
        assert m, "own line over something other than a workspace tree: " + line
        rules[m.group(1)] = f[2].split(",")
errors = []
for d in sorted(os.listdir(os.path.join(repo, "rules_flutter", "e2e"))):
    if d.startswith("_") or not os.path.isdir(os.path.join(repo, "rules_flutter", "e2e", d)):
        continue
    if d not in rules:
        errors.append(f"workspace e2e/{d} has no line in linux_e2e_legs.txt: add `own rules_flutter/e2e/{d}/* <leg>` (or `-`)")
matrix = json.load(open(os.path.join(gh, "linux_e2e_matrix.json")))
ids = {"app", "integration", "examples", "pub_scc"} | {e["id"] for k in matrix for e in matrix[k]}
for ws, legs in rules.items():
    for leg in legs:
        if leg != "-" and leg not in ids:
            errors.append(f"e2e/{ws} is owned by unknown leg {leg}")
for e in matrix["android"]:
    owned = {w for w, l in rules.items() if e["id"] in l}
    if owned != set(e["workspaces"].split()):
        errors.append(f"android leg {e['id']} runs {sorted(e['workspaces'].split())} but the rules own {sorted(owned)}")
text = open(wf).read()
jobs = re.split(r"\n  (?=[a-z0-9-]+:\n)", text.split("\njobs:\n", 1)[1])
byjob = {j.split(":", 1)[0]: j for j in jobs}
single = {"e2e-linux-app": "app", "e2e-linux-integration": "integration", "e2e-linux-examples": "examples", "e2e-linux-pub-scc": "pub_scc"}
for job, leg in single.items():
    body = byjob[job]
    if f"contains(fromJSON(needs.changes.outputs.legs), '{leg}')" not in body:
        errors.append(f"{job} does not run on its leg {leg}")
    for ws in set(re.findall(r"--workspace=e2e/(\w+)", body)):
        if rules.get(ws) != [leg]:
            errors.append(f"{job} runs e2e/{ws} but the rules say {rules.get(ws)}")
small = {e["leg"]: e["id"] for e in matrix["small"]}
for m in re.finditer(r"if: (?:always\(\) && )?matrix\.leg == '(\w+)'\n(?:.*\n){0,3}?.*--workspace=e2e/(\w+)", byjob["e2e-linux-small"]):
    leg, ws = m.groups()
    if rules.get(ws) != [small[leg]]:
        errors.append(f"e2e-linux-small runs e2e/{ws} in leg {leg} but the rules say {rules.get(ws)}")
for ws in set(re.findall(r"--workspace=e2e/(\w+)", byjob["e2e-linux-small"])):
    if ws not in rules or rules[ws] == ["-"]:
        errors.append(f"e2e-linux-small runs e2e/{ws}, which the rules give to no leg")
for job in ("e2e-linux-small", "e2e-linux-android"):
    if "matrix: ${{ fromJSON(needs.changes.outputs." not in byjob[job]:
        errors.append(f"{job} does not take its matrix from `changes`")
conclusion = byjob["conclusion"]
for job in list(single) + ["e2e-linux-small", "e2e-linux-android"]:
    if job not in conclusion.split("if: always()")[0]:
        errors.append(f"conclusion does not need {job}")
if '.value.result != "skipped"' not in conclusion:
    errors.append("conclusion no longer treats a skipped job as success")
for e in errors:
    print("FAIL guard:", e)
print("guards: %d errors" % len(errors))
sys.exit(1 if errors else 0)
PY

# --- the `changes` job, run for real --------------------------------------------------------------
run_changes() { # event, extra diff file (empty: none) -> prints the outputs file
  local event="$1" file="$2" w="$tmp/w-$RANDOM"
  mkdir -p "$w"
  git -C "$w" init -q -b main
  git -C "$w" config user.email t@t
  git -C "$w" config user.name t
  mkdir -p "$w/.github/workflows" "$w/rules_flutter/e2e/hello_world" "$w/rules_flutter/flutter"
  cp "$gh_dir"/ci_scope.sh "$gh_dir"/linux_e2e_legs.sh "$gh_dir"/linux_e2e_legs.txt "$gh_dir"/linux_e2e_matrix.json "$w/.github/"
  echo a > "$w/rules_flutter/e2e/hello_world/a.dart"
  echo a > "$w/rules_flutter/flutter/b.bzl"
  git -C "$w" add -A
  git -C "$w" commit -q -m base
  if [ -n "$file" ]; then
    git -C "$w" checkout -q -b pr
    echo changed >> "$w/$file"
    git -C "$w" commit -q -am pr
    git -C "$w" checkout -q main
    echo side > "$w/side.txt" && git -C "$w" add side.txt && git -C "$w" commit -q -m side
    git -C "$w" merge -q --no-ff -m merge pr
  fi
  local step="$tmp/step.sh"
  awk '/^        id: diff$/ {f=1} f && /^        run: \|$/ {r=1; next} r && /^          / {sub(/^          /, ""); print; next} r {exit}' "$wf" > "$step"
  [ -s "$step" ] || { echo "FAIL could not extract the changes step"; fail=$((fail + 1)); return; }
  : > "$tmp/out"
  mkdir -p "$tmp/rt"
  (cd "$w" && EVENT_NAME="$event" GITHUB_OUTPUT="$tmp/out" RUNNER_TEMP="$tmp/rt" bash -e "$step" > "$tmp/log" 2>&1) || { echo "FAIL changes step: $(tail -3 "$tmp/log")"; fail=$((fail + 1)); }
}
out() { grep "^$1=" "$tmp/out" | tail -1 | cut -d= -f2-; }

run_changes push ""
check "push: every leg" "$(jq -cn --arg l "$all_legs" '$l | split(",")')" "$(out legs)"
check "push: both matrices whole" "2 5" "$(out small_matrix | jq -r '.include | length') $(out android_matrix | jq -r '.include | length')"
run_changes workflow_dispatch ""
check "dispatch: every leg" "true true" "$(out small_any) $(out android_any)"
run_changes pull_request rules_flutter/e2e/hello_world/a.dart
check "PR touching one workspace: only that leg" '["app"]' "$(out legs)"
check "PR touching one workspace: no small or android job" "false false" "$(out small_any) $(out android_any)"
check "PR touching one workspace: flutter is still true" "true" "$(out flutter)"
run_changes pull_request rules_flutter/flutter/b.bzl
check "PR touching shared code: every leg" "true true" "$(out small_any) $(out android_any)"
check "PR touching shared code: five android legs" "5" "$(out android_matrix | jq -r '.include | length')"
rm -rf "$tmp/w-"*
# The base commit has no classifier (the PR that adds it): every leg runs.
w2="$tmp/nobase"
mkdir -p "$w2/.github" "$w2/rules_flutter/e2e/hello_world"
git -C "$w2" init -q -b main && git -C "$w2" config user.email t@t && git -C "$w2" config user.name t
cp "$gh_dir/ci_scope.sh" "$gh_dir/linux_e2e_matrix.json" "$w2/.github/"
echo a > "$w2/rules_flutter/e2e/hello_world/a.dart"
git -C "$w2" add -A && git -C "$w2" commit -q -m base
git -C "$w2" checkout -q -b pr && echo c >> "$w2/rules_flutter/e2e/hello_world/a.dart" && git -C "$w2" commit -q -am pr
git -C "$w2" checkout -q main && echo s > "$w2/s" && git -C "$w2" add s && git -C "$w2" commit -q -m s && git -C "$w2" merge -q --no-ff -m m pr
awk '/^        id: diff$/ {f=1} f && /^        run: \|$/ {r=1; next} r && /^          / {sub(/^          /, ""); print; next} r {exit}' "$wf" > "$tmp/step2.sh"
: > "$tmp/out"
(cd "$w2" && EVENT_NAME=pull_request GITHUB_OUTPUT="$tmp/out" RUNNER_TEMP="$tmp/rt" bash -e "$tmp/step2.sh" > "$tmp/log" 2>&1) || echo "FAIL no-base step: $(tail -3 "$tmp/log")"
check "no classifier on the base: every leg" "true true" "$(out small_any) $(out android_any)"

# The release gate counts only schedule, push-to-main and dispatch runs as proof, never a pull request run
# (the runs that are gated per leg).
proving="$(grep -E "^proving=" "$repo/rules_flutter/.github/workflows/release_gate.sh" | head -1)"
ok "the release gate's proving runs name no pull_request" "$([ -n "$proving" ] && ! grep -q pull_request <<< "$proving"; echo $?)"

echo "linux_e2e_legs_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
