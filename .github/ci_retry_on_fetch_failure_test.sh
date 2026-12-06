#!/usr/bin/env bash
# Tests of scripts/ci_retry_on_fetch_failure.sh and scripts/ci_fetch_resilience.sh. Offline: the "bazel" is a function.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/ci_retry_on_fetch_failure.sh
source "$here/scripts/ci_retry_on_fetch_failure.sh"
export RETRY_FETCH_SLEEP=0
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail=0
check() { # name expected actual
    if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$2] got [$3]"; fail=1; fi
}
# flaky <failing attempts> <fixture file>: prints the fixture and fails until the Nth call.
calls=0
flaky() { calls=$((calls + 1)); if [ "$calls" -le "$1" ]; then cat "$2"; return 1; fi; echo "built"; return 0; }
run() { # name failing-attempts fixture expected-calls expected-status [attempts]
    : >"$tmp/log"; calls=0
    RETRY_FETCH_ATTEMPTS="${6:-2}" retry_on_fetch_failure "$tmp/log" flaky "$2" "$3"; local st=$?
    check "$1: calls" "$4" "$calls"; check "$1: status" "$5" "$st"
}

# --- Fixtures. The first is the real log of Dart CI 47603001670 (attempt 1), `dev` folder of
# test (windows-latest, shard 4), colours removed.
cat >"$tmp/real_go_proxy.txt" <<'EOF'
INFO: Repo gazelle++go_deps+org_golang_x_tools defined by rule go_repository in @@gazelle+//internal:go_repository.bzl
ERROR: D:/a/_temp/bazel-servers/dev/external/gazelle+/internal/go_repository.bzl:333:13: An error occurred during the fetch of repository 'gazelle++go_deps+org_golang_x_tools':
   Traceback (most recent call last):
	File "D:/a/_temp/bazel-servers/dev/external/gazelle+/internal/go_repository.bzl", line 333, column 13, in _go_repository_impl
		fail("%s: %s" % (ctx.name, result.stderr))
Error in fail: gazelle++go_deps+org_golang_x_tools: fetch_repo: golang.org/x/tools@v0.48.0: Get "https://proxy.golang.org/golang.org/x/tools/@v/v0.48.0.info": net/http: TLS handshake timeout
exit status 1
ERROR: no such package '@@gazelle++go_deps+org_golang_x_tools//cmd/goyacc': gazelle++go_deps+org_golang_x_tools: fetch_repo: golang.org/x/tools@v0.48.0: Get "https://proxy.golang.org/golang.org/x/tools/@v/v0.48.0.info": net/http: TLS handshake timeout
exit status 1
ERROR: D:/a/_temp/bazel-servers/dev/external/gazelle++go_deps+com_github_bazelbuild_buildtools/build/BUILD.bazel:5:8: @@gazelle++go_deps+com_github_bazelbuild_buildtools//build:parse.y.go_yacc depends on @@gazelle++go_deps+org_golang_x_tools//cmd/goyacc:goyacc in repository @@gazelle++go_deps+org_go
exit status 1
Analyzing: 10 targets (194 packages loaded, 10001 targets configured, 1 aspect application)
[16 / 16] no actions running
Target //import_check_export:clean up-to-date:
  bazel-bin/import_check_export/clean.sh
ERROR: Analysis of target '//:gazelle_bin_main' failed; build aborted: Analysis failed
INFO: Elapsed time: 70.228s, Critical Path: 0.61s
INFO: 16 processes: 4 disk cache hit, 10 internal, 2 local.
ERROR: Build did NOT complete successfully
EOF
# Modelled on Bazel's downloader error (not a captured log): a 503 from BCR while loading a module.
cat >"$tmp/downloader_503.txt" <<'EOF'
ERROR: An error occurred during the fetch of repository 'bazel_skylib+':
   Traceback (most recent call last):
Error in download_and_extract: java.io.IOException: Error downloading [https://github.com/bazelbuild/bazel-skylib/releases/download/1.9.0/x.tar.gz] to /tmp/x: GET returned 503 Service Unavailable
ERROR: Build did NOT complete successfully
EOF
cat >"$tmp/downloader_404.txt" <<'EOF'
ERROR: An error occurred during the fetch of repository 'x+':
Error in download_and_extract: java.io.IOException: Error downloading [https://example.com/x.tar.gz] to /tmp/x: GET returned 404 Not Found
ERROR: Build did NOT complete successfully
EOF
# Ordinary test output that shares words with the network errors: none of it may run the folder again.
cat >"$tmp/test_timeout.txt" <<'EOF'
//dart/tests:a_test                                                      PASSED in 1.2s
//dart/tests:net_test                                                    FAILED in 31.0s
  /out/testlogs/dart/tests/net_test/test.log
00:30 +3 -1: socket test [E]
  TimeoutException after 0:00:30.000000: Test timed out after 30 seconds.
  SocketException: Connection refused (OS Error: Connection refused, errno = 111), address = localhost
  dial tcp 127.0.0.1:8080: i/o timeout
  Error downloading [https://example.com/x]: GET returned 503 Service Unavailable
  fetch_repo: golang.org/x/tools@v0.48.0: Get "https://proxy.golang.org/": TLS handshake timeout
Executed 2 out of 2 tests: 1 test passes and 1 fails locally.
EOF
cat >"$tmp/build_error_with_words.txt" <<'EOF'
ERROR: /w/BUILD.bazel:3:8: Compiling Dart kernel //x:y failed: (Exit 1)
lib/net.dart:10:5: Error: connection refused is not a defined name; dial tcp i/o timeout
ERROR: Build did NOT complete successfully
EOF
cat >"$tmp/test_with_fetch_text_and_results.txt" <<'EOF'
//x:fetch_test                                                          FAILED in 2.0s
  expected the output to contain: fetch_repo: Get "https://proxy.golang.org/x": TLS handshake timeout
Executed 1 out of 1 test: 1 fails locally.
EOF
cat >"$tmp/fetch_error_then_tests.txt" <<'EOF'
ERROR: An error occurred during the fetch of repository 'y':
Error in fail: y: fetch_repo: golang.org/x/y@v1: Get "https://proxy.golang.org/": TLS handshake timeout
//x:other_test                                                          PASSED in 1.0s
Executed 1 out of 2 tests: 1 test passes and 1 was skipped.
EOF
# The real error of Dart CI job 146145969948 (test (windows-latest, shard 5), #157), hash and uuid shortened.
cat >"$tmp/recorded_inputs.txt" <<'EOF'
ERROR: no such package '@@ai_rules_dart++pub+ext_pub_deps__logging//': D:\_bazel-repobuild\contents\0123abcd\4f6e0b3a-1111-2222-3333-444455556666.recorded_inputs (The process cannot access the file because it is being used by another process)
ERROR: Build did NOT complete successfully
EOF
# Real lines of e2e-floor shard 3 (Dart CI 47579801114 and 47578639775), paths shortened.
cat >"$tmp/network_unreachable.txt" <<'EOF'
ERROR: no such package '@@ai_rules_dart++dart+dart_linux-x64//': java.io.IOException: Error downloading [https://storage.googleapis.com/dart-archive/channels/stable/release/3.14.0/sdk/dartsdk-linux-x64-release.zip] to /tmp/x/dartsdk-linux-x64-release.zip: Network is unreachable
EOF
cat >"$tmp/bcr_connect.txt" <<'EOF'
ERROR: Error computing the main repository mapping: Error accessing registry https://bcr.bazel.build/: Failed to fetch registry file https://bcr.bazel.build/modules/gazelle/0.54.0/MODULE.bazel: Connect timed out
EOF
# The same words on another file are not that blip.
cat >"$tmp/other_sharing.txt" <<'EOF'
ERROR: D:\a\x\BUILD.bazel (The process cannot access the file because it is being used by another process)
ERROR: Build did NOT complete successfully
EOF
echo ok >"$tmp/empty.txt"

# --- Runs again: a fetch failed on the network before any test ran.
run "real Go proxy TLS timeout"            1 "$tmp/real_go_proxy.txt"    2 0
run "Bazel downloader 503"                 1 "$tmp/downloader_503.txt"   2 0
run "persistent fetch blip stops at limit" 9 "$tmp/real_go_proxy.txt"    2 1
run "three attempts allowed"               2 "$tmp/real_go_proxy.txt"    3 0 3
check "warning names the cause" 1 "$(grep -c "::warning::fetch failed on a network error ('TLS handshake timeout'): running again, attempt 2 of 3" "$tmp/log")"
run "Windows contents-cache sharing violation" 1 "$tmp/recorded_inputs.txt" 2 0
check "warning names the sharing violation" 1 "$(grep -c "::warning::fetch failed on a network error ('.recorded_inputs (The process cannot access" "$tmp/log")"
run "Dart SDK download, network unreachable" 1 "$tmp/network_unreachable.txt" 2 0
run "BCR registry connect timeout"         1 "$tmp/bcr_connect.txt"      2 0
# --- Never runs again.
run "sharing violation on another file"    9 "$tmp/other_sharing.txt"    1 1
run "success is not retried"               0 "$tmp/empty.txt"            1 0
run "HTTP 404 on a fetch"                  9 "$tmp/downloader_404.txt"   1 1
run "test timeout / refused / dial / i-o"  9 "$tmp/test_timeout.txt"     1 1
run "build error that says refused"        9 "$tmp/build_error_with_words.txt" 1 1
run "test that prints fetch text"          9 "$tmp/test_with_fetch_text_and_results.txt" 1 1
run "fetch error but tests ran"            9 "$tmp/fetch_error_then_tests.txt" 1 1
run "plain failure"                        9 "$tmp/empty.txt"            1 1
# A bad RETRY_FETCH_ATTEMPTS ends the script with status 2 and names the variable, at once (not an endless loop).
for bad in abc 0 -1 1.5 "2 3"; do
    : >"$tmp/log"; calls=0
    msg="$( (RETRY_FETCH_ATTEMPTS="$bad" timeout 10 bash -c 'source "$1"; flaky() { return 1; }; retry_on_fetch_failure "$2" flaky' _ "$here/scripts/ci_retry_on_fetch_failure.sh" "$tmp/log") 2>&1 )"; st=$?
    check "bad attempts '$bad': status" 2 "$st"
    check "bad attempts '$bad': names the variable" 1 "$(grep -c 'RETRY_FETCH_ATTEMPTS must be a positive integer' <<<"$msg")"
done
# An old blip in the log, before this attempt, is not this attempt's.
cp "$tmp/real_go_proxy.txt" "$tmp/log"; calls=0
retry_on_fetch_failure "$tmp/log" flaky 9 "$tmp/empty.txt"; check "old blip in the log: status" 1 $?; check "old blip in the log: calls" 1 "$calls"

# ci_fetch_resilience.sh: writes the block, replaces it, keeps the rest of the file.
rc="$tmp/home/.bazelrc"; mkdir -p "$tmp/home"; printf 'build --disk_cache=/x\n' >"$rc"
"$here/scripts/ci_fetch_resilience.sh" "$rc" >/dev/null; "$here/scripts/ci_fetch_resilience.sh" "$rc" >/dev/null
check "resilience: one block after two runs" 1 "$(grep -c '^# >>> fetch resilience' "$rc")"
check "resilience: GOPROXY falls back" 1 "$(grep -c '^common --repo_env=GOPROXY=https://proxy.golang.org|direct$' "$rc")"
check "resilience: downloader retries" 1 "$(grep -c '^common --experimental_repository_downloader_retries=5$' "$rc")"
check "resilience: the rest of the file is kept" 1 "$(grep -c '^build --disk_cache=/x$' "$rc")"

[ "$fail" -eq 0 ] && echo "RETRY TESTS OK"
exit "$fail"
