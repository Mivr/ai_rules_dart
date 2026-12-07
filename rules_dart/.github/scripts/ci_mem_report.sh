#!/usr/bin/env bash
# Logs memory use at one point of the job. Usage: ci_mem_report.sh <label>.
# A missing `free` fails the step and names the label.
# Then it prints the job's own cgroup (v2) figures: inside a container `free` shows the host's RAM, the cgroup
# shows what this job's limit and pressure are. CI_CGROUP_DIR overrides the directory (the test uses a fake one).
# Without a cgroup v2 directory (hosted runners differ, cgroup v1) it prints "cgroup: not available" and succeeds.
set -euo pipefail
label="${1:?usage: ci_mem_report.sh <label>}"
echo "===== memory report: ${label} ====="
if ! command -v free >/dev/null 2>&1; then
  echo "ci_mem_report.sh (${label}): free not found" >&2
  exit 1
fi
free -m

cg="${CI_CGROUP_DIR:-}"
if [ -z "${cg}" ]; then
  rel="$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null | head -n1 || true)"
  cg="/sys/fs/cgroup${rel}"
  [ -f "${cg}/memory.current" ] || cg="/sys/fs/cgroup"
fi
if [ ! -f "${cg}/memory.current" ]; then
  echo "cgroup: not available (no cgroup v2 memory.current at ${cg})"
  exit 0
fi
# One "name=value" line per file; a file the kernel does not offer prints "n/a".
val() { if [ -r "${cg}/$1" ]; then tr '\n' ' ' <"${cg}/$1" | sed 's/ *$//'; else printf 'n/a'; fi; }
echo "cgroup ${cg}: memory.current=$(val memory.current) memory.peak=$(val memory.peak) memory.max=$(val memory.max)"
if [ -r "${cg}/memory.stat" ]; then
  echo "cgroup memory.stat: $(awk '$1 ~ /^(anon|file|pgscan|pgsteal|workingset_refault_file)$/ {printf "%s=%s ", $1, $2}' "${cg}/memory.stat")"
else
  echo "cgroup memory.stat: n/a"
fi
for p in memory cpu io; do
  if [ -r "${cg}/${p}.pressure" ]; then
    echo "cgroup ${p}.pressure: $(grep -E '^(some|full)' "${cg}/${p}.pressure" | sed 's/ total=.*//' | tr '\n' ';')"
  else
    echo "cgroup ${p}.pressure: n/a"
  fi
done
echo "cgroup cpu.max=$(val cpu.max) cpuset.cpus.effective=$(val cpuset.cpus.effective)"
