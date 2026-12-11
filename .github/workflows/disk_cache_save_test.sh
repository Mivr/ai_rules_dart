#!/usr/bin/env bash
# Guards the disk-cache saves of flutter-ci.yaml (CI-QUEUE5): every job that restores a disk cache saves it on a push
# to main (or is exempt here, with a reason), and the save action's prune step deletes only the older entries of its
# own shard on the same ref (run against a fake `gh`). Offline, seconds.
set -o errexit -o nounset -o pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
wf="$here/flutter-ci.yaml"
act="$here/../../rules_flutter/.github/actions/disk-cache-save/action.yml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0
bad() { echo "FAIL $*"; fails=$((fails + 1)); }
# Jobs that restore a disk cache and do not save it: flake-sweep (pull requests only, uncached by design), unit-tests,
# e2e-linux-small and e2e-linux-android (one compressed entry of 0.5 to 1.5 GB per leg would not fit the 10 GB cap beside
# the repository entries: see the PR), the macOS jobs (hosted macOS minutes are another card), and the small Linux job examples (a few
# minutes, so not worth a share of the 10 GB cache cap); the Windows job has its own cache.
exempt=" flake-sweep e2e-linux-small e2e-linux-android unit-tests e2e-macos-apple e2e-macos-toolchain e2e-linux-examples e2e-windows "
for job in $(awk '/^  [a-z0-9-]+:$/ {gsub(/[ :]/, ""); j=$0} /key: \$\{\{ env.DISK_CACHE_KEY \}\}$/ {print j}' "$wf" | sort -u); do
  block="$(awk -v n="  $job:" '$0 == n {f=1; print; next} f && /^  [A-Za-z0-9_-]+:$/ {exit} f {print}' "$wf")"
  if grep -q 'rules_flutter/.github/actions/disk-cache-save' <<<"$block"; then
    grep -q "github.event_name == 'push' && github.ref == 'refs/heads/main'" <<<"$block" || bad "$job saves its disk cache outside pushes to main"
  elif [[ "$exempt" != *" $job "* ]]; then
    bad "$job restores a disk cache but neither saves it nor is exempt (add the save step or name it in the exemptions with a reason)"
  fi
done
for job in e2e-linux-app e2e-linux-integration; do
  awk -v n="  $job:" '$0 == n {f=1; print; next} f && /^  [A-Za-z0-9_-]+:$/ {exit} f {print}' "$wf" | grep -q disk-cache-save || bad "$job lost its disk cache save"
done
# Pull requests must not SAVE prek environments (about 30 entries of 91 MB held 2.7 GB of the 10 GB cap) but may restore
# the newest main entry: the action's own cache is off on pull requests, an actions/cache/restore (never a save) stands in.
# flutter-ci.yaml runs no prek (dart-ci.yaml's pre-commit job covers both modules).
for f in dart-ci; do
  block="$(grep -B12 -A3 'j178/prek-action' "$here/$f.yaml")"
  grep -q "cache: \${{ github.event_name != 'pull_request' }}" <<<"$block" || bad "$f.yaml: the prek step saves its cache on pull requests"
  grep -q 'actions/cache/restore@v4' <<<"$block" || bad "$f.yaml: pull requests do not restore the prek environment"
  grep -q 'restore-keys: prek-v1|' <<<"$block" || bad "$f.yaml: the prek restore does not use the action's key prefix"
  grep -q "actions/cache/save" <<<"$block" && bad "$f.yaml: a prek save step"
done
# The prune step, with a fake gh: the entries (newest first) of this shard on main and one on another ref.
awk '/Prune older disk cache entries/ {f=1} f && /^      run: \|$/ {r=1; next} r && /^        / {sub(/^        /, ""); print; next} r {exit}' "$act" > "$tmp/prune.sh"
[ -s "$tmp/prune.sh" ] || bad "cannot extract the prune step"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'G'
#!/usr/bin/env bash
# gh api [-X DELETE] <path> [--jq <expr>]: list returns the fixture through the real jq filter; DELETE logs the id.
if [ "$2" = "-X" ]; then echo "$4" >> "$FAKE_DELETES"; exit 0; fi
jq_expr=""
while [ "$#" -gt 0 ]; do if [ "$1" = "--jq" ]; then jq_expr="$2"; fi; shift; done
jq -r "$jq_expr" "$FAKE_LIST"
G
chmod +x "$tmp/bin/gh"
cat > "$tmp/list.json" <<'J'
{"actions_caches": [
 {"id": 9, "key": "ff-disk-Linux-linux-app-abc-500-1", "ref": "refs/heads/main", "created_at": "2026-12-06T10:00:00Z", "size_in_bytes": 1048576},
 {"id": 8, "key": "ff-disk-Linux-linux-app-abc-400-1", "ref": "refs/heads/main", "created_at": "2026-12-06T09:00:00Z", "size_in_bytes": 1},
 {"id": 7, "key": "ff-disk-Linux-linux-app-old-300-1", "ref": "refs/heads/main", "created_at": "2026-12-05T09:00:00Z", "size_in_bytes": 1},
 {"id": 6, "key": "ff-disk-Linux-linux-app-abc-450-1", "ref": "refs/pull/1/merge", "created_at": "2026-12-06T08:00:00Z", "size_in_bytes": 1},
 {"id": 4, "key": "ff-disk-Linux-linux-small-tools-abc-300-1", "ref": "refs/heads/main", "created_at": "2026-12-05T08:00:00Z", "size_in_bytes": 1},
 {"id": 5, "key": "ff-disk-Linux-linux-app-zzz-600-1", "ref": "refs/heads/main", "created_at": "2026-12-06T11:00:00Z", "size_in_bytes": 1}
]}
J
: > "$tmp/deletes"
FAKE_LIST="$tmp/list.json" FAKE_DELETES="$tmp/deletes" PATH="$tmp/bin:$PATH" REPO=o/r REF=refs/heads/main SAVE_KEY=ff-disk-Linux-linux-app-abc-500-1 \
  DISK_CACHE_KEY=ff-disk-Linux-linux-app-abc GH_TOKEN=x bash -e "$tmp/prune.sh" > "$tmp/out" 2>&1 || bad "prune step failed: $(cat "$tmp/out")"
# The fake ignores the server-side `?key=` filter, so only the jq filter protects entry 4 (another leg, older, same ref).
# Older entries of this shard on main: 8 and 7; not 6 (other ref), not 5 (newer), not 4 (another shard).
got="$(sed 's#.*/##' "$tmp/deletes" | sort | paste -sd, -)"
[ "$got" = "7,8" ] || bad "prune deleted [$got], want 7 and 8 only (4 is another leg: it must survive)"
grep -q 'MiB' "$tmp/out" || bad "prune does not report the saved size: $(cat "$tmp/out")"
: > "$tmp/deletes"
FAKE_LIST="$tmp/list.json" FAKE_DELETES="$tmp/deletes" PATH="$tmp/bin:$PATH" REPO=o/r REF=refs/heads/main SAVE_KEY=ff-disk-Linux-linux-app-abc-999-1 \
  DISK_CACHE_KEY=ff-disk-Linux-linux-app-abc GH_TOKEN=x bash -e "$tmp/prune.sh" > "$tmp/out" 2>&1 || true
[ ! -s "$tmp/deletes" ] || bad "prune deleted entries although this run's entry was not saved"
grep -q 'was not saved' "$tmp/out" || bad "prune does not warn when the save did not happen"
if [ "$fails" -eq 0 ]; then echo "disk_cache_save_test: ok"; else echo "disk_cache_save_test: $fails failed"; exit 1; fi
