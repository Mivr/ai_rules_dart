#!/usr/bin/env bash
# Checks of the built app (macOS; `bazel build //:app -c dbg --ios_multi_cpus=sim_arm64` ran before):
#   symbols   the linked binary holds FirebaseCore's symbols and both plugins' registration, and the
#             runner registers both plugins
#   bundles   the .app holds the resource bundle of every reached target of the model that has resources
#   closure   no compile, archive or link action belongs to a target outside the closure of the two plugins
#   actions   the count of actions of the app's configuration, per mnemonic, is within actions_budget.txt
#   start     the app starts on the simulator and stays up, and FirebaseCore answers
set -o errexit -o nounset -o pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$here"
flags=(-c dbg --ios_multi_cpus=sim_arm64)
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

unpack() {
  # Unpacked into a directory of its own: it is data, not code.
  # `bazel-bin` is the output directory of the build before it, which built the app with `flags`.
  [ -f bazel-bin/app.ipa ] || fail "bazel-bin/app.ipa does not exist: build //:app with ${flags[*]} first"
  mkdir "$work/ipa" && unzip -q bazel-bin/app.ipa -d "$work/ipa"
  app="$work/ipa/Payload/app.app"
}

symbols() {
  unpack
  nm "$app/app" > "$work/nm.txt"
  strings -a "$app/app" > "$work/strings.txt"
  for symbol in '+[FIRApp configure]' 'FLTFirebaseCorePluginC8register4with' '+[FLTFirebaseMessagingPlugin registerWithRegistrar:]'; do
    grep -q -F -- "$symbol" "$work/nm.txt" || fail "the binary has no $symbol"
    echo "symbol $symbol"
  done
  # The Swift plugin's `register(with:)` is the mangled name above; the runner's registrant names both classes.
  for class in FLTFirebaseCorePlugin FLTFirebaseMessagingPlugin GeneratedPluginRegistrant; do
    grep -q -x -F -- "$class" "$work/strings.txt" || fail "the binary names no $class"
    echo "registrant names $class"
  done
}

bundles() {
  unpack
  # `<package identity>_<target>.bundle`, what SwiftPM names it, for every target of the model with resources.
  python3 -I - swiftpm_model.json > "$work/expected_bundles.txt" << 'PY'
import json, sys
model = json.load(open(sys.argv[1]))
for identity, package in model["packages"].items():
    for name, target in package["targets"].items():
        if target.get("resources"):
            print("%s_%s.bundle" % (identity, name))
PY
  [ -s "$work/expected_bundles.txt" ] || fail "the model has no target with resources"
  while read -r bundle; do
    [ -f "$app/$bundle/Info.plist" ] || fail "the app has no $bundle (with an Info.plist)"
    echo "bundle $bundle"
  done < "$work/expected_bundles.txt"
  [ -f "$app/firebase-ios-sdk_FirebaseCore.bundle/PrivacyInfo.xcprivacy" ] || fail "FirebaseCore's bundle has no privacy manifest"
}

aquery_app() {
  bazel aquery 'deps(//:app)' "${flags[@]}" --output=text 2> /dev/null > "$work/aquery.txt"
  # One line per action of the app's own configuration: `<mnemonic> <target>`.
  awk 'BEGIN { RS = "\n\n" } /Configuration: ios_sim_arm64/ {
    target = ""; mnemonic = ""
    n = split($0, lines, "\n")
    for (i = 1; i <= n; i++) {
      if (lines[i] ~ /^  Target: /) target = substr(lines[i], 11)
      if (lines[i] ~ /^  Mnemonic: /) mnemonic = substr(lines[i], 13)
    }
    print mnemonic, target
  }' "$work/aquery.txt" > "$work/actions.txt"
}

closure() {
  aquery_app
  [ -s "$work/actions.txt" ] || fail "aquery found no action"
  # Which of the package targets the actions belong to.
  grep -E '^(ObjcCompile|CppCompile|SwiftCompile|CppArchive|ObjcLink) .*swift_' "$work/actions.txt" | sed -E 's/_[0-9a-f]{64}//; s/@@ai_rules_flutter\+\+flutter\+//' | awk '{print $2}' | sort -u > "$work/targets.txt"
  cat "$work/targets.txt"
  for target in FirebaseCore FirebaseCoreInternal FirebaseInstallations FirebaseMessaging GoogleDataTransport nanopb FBLPromises; do
    grep -q -- "$target" "$work/targets.txt" || fail "no action of $target, which the plugins reach"
  done
  # Targets of firebase-ios-sdk that the plugins do not reach: none builds.
  if grep -E 'Analytics|Firestore|FirebaseAuth|RemoteConfig|Database|Storage|Crashlytics|AppCheck|Functions|InAppMessaging|Performance|ABTesting|AppDistribution|Sessions' "$work/targets.txt"; then
    fail "an action belongs to a target outside the closure of the two plugins"
  fi
  echo "closure: $(wc -l < "$work/targets.txt" | tr -d ' ') targets of the packages, all reached by the two plugins"
}

actions() {
  aquery_app
  awk '{print $1}' "$work/actions.txt" | sort | uniq -c | awk '{print $2, $1}' | sort > "$work/counts.txt"
  cat "$work/counts.txt"
  status=0
  while read -r mnemonic budget; do
    count="$(awk -v m="$mnemonic" '$1 == m {print $2}' "$work/counts.txt")"
    count="${count:-0}"
    if [ "$count" -gt "$budget" ]; then
      echo "FAIL: $mnemonic has $count actions, more than the budget of $budget" >&2
      status=1
    fi
  done < <(grep -v -E '^\s*(#|$)' actions_budget.txt)
  [ "$status" = 0 ] || exit 1
  echo "every counted mnemonic is within actions_budget.txt"
}

start() {
  unpack
  local device bundle_id
  device="$(xcrun simctl list devices available -j | python3 -I -c 'import json,sys; d=json.load(sys.stdin)["devices"]; print(next(x["udid"] for k in sorted(d, reverse=True) if "iOS" in k for x in d[k] if x["name"].startswith("iPhone")))')"
  bundle_id="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")"
  xcrun simctl boot "$device" 2> /dev/null || true
  xcrun simctl bootstatus "$device" > /dev/null
  xcrun simctl install "$device" "$app"
  xcrun simctl launch "$device" "$bundle_id" > "$work/launch.txt"
  sleep 10
  running="$(xcrun simctl spawn "$device" launchctl list)"
  grep -q -F "UIKitApplication:$bundle_id" <<< "$running" || fail "$bundle_id is not running 10 seconds after its launch"
  xcrun simctl spawn "$device" log show --last 30s --style compact --predicate 'process == "app"' > "$work/log.txt" 2> /dev/null || true
  xcrun simctl terminate "$device" "$bundle_id" || true
  grep -q -F '[FirebaseCore]' "$work/log.txt" || fail "FirebaseCore wrote no log line: its plugin did not start"
  echo "started and running; FirebaseCore answered:"
  grep -F '[FirebaseCore]' "$work/log.txt" | head -2 | cut -c1-200
}

"${1:?usage: check_app.sh symbols|bundles|closure|actions|start}"
