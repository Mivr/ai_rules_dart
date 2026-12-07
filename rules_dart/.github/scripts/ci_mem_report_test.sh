#!/usr/bin/env bash
# Tests of ci_mem_report.sh against fake cgroup directories. Offline.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if grep -qF -- "$2" <<<"$3"; then echo "ok   $1"; else echo "FAIL $1: missing [$2] in:"; echo "$3"; fail=1; fi; }

cg="$tmp/cg"; mkdir "$cg"
echo 1048576 >"$cg/memory.current"; echo 2097152 >"$cg/memory.peak"; echo max >"$cg/memory.max"
printf 'anon 10\nfile 20\nslab 5\npgscan 3\npgsteal 2\nworkingset_refault_file 7\n' >"$cg/memory.stat"
printf 'some avg10=0.10 avg60=0.00 avg300=0.00 total=99\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=1\n' >"$cg/memory.pressure"
printf 'some avg10=1.50 avg60=0.00 avg300=0.00 total=99\n' >"$cg/cpu.pressure"
echo "200000 100000" >"$cg/cpu.max"; echo "0-3" >"$cg/cpuset.cpus.effective"
out="$(CI_CGROUP_DIR="$cg" "$here/ci_mem_report.sh" t 2>&1)"; rc=$?
check "full: exits 0" "memory report: t" "$out"; [ "$rc" = 0 ] || { echo "FAIL rc=$rc"; fail=1; }
check "full: memory" "memory.current=1048576 memory.peak=2097152 memory.max=max" "$out"
check "full: stat" "anon=10 file=20 pgscan=3 pgsteal=2 workingset_refault_file=7" "$out"
check "full: slab left out" "memory.stat: anon" "$out"
check "full: memory pressure" "memory.pressure: some avg10=0.10 avg60=0.00 avg300=0.00;full" "$out"
check "full: cpu pressure" "cpu.pressure: some avg10=1.50" "$out"
check "full: missing io pressure" "io.pressure: n/a" "$out"
check "full: cpu" "cpu.max=200000 100000 cpuset.cpus.effective=0-3" "$out"

mkdir "$tmp/empty"
out="$(CI_CGROUP_DIR="$tmp/empty" "$here/ci_mem_report.sh" t 2>&1)"; rc=$?
check "absent: says not available" "cgroup: not available" "$out"; [ "$rc" = 0 ] || { echo "FAIL absent rc=$rc"; fail=1; }

[ "$fail" = 0 ] && echo "ci_mem_report_test: all passed"
exit "$fail"
