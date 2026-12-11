#!/bin/bash
# Stop the job's Bazel servers, then, only while the SSD has under 100 GB free,
# free space in steps: the output bases (setup-bazel's ~/.bazel and the nested
# workspaces'), the disk cache, the repository contents cache, the download cache.
for pid in $(pgrep -f 'A-server.jar' 2>/dev/null); do
  ps -o command= -p "$pid" | grep -q -- "$HOME/" && kill "$pid" 2>/dev/null
done
sleep 2
rm -rf "${TMPDIR:?}"/* 2>/dev/null
free_gb() { df -g "$HOME" | awk 'NR==2 {print $4}'; }
drop() {
  for d in "$@"; do
    [ -e "$d" ] || continue
    [ "$(free_gb)" -ge 100 ] && return
    echo "job_completed: $(free_gb) GB free, removing $d"
    chmod -R u+w "$d" 2>/dev/null; rm -rf "$d"
  done
}
drop "$HOME/.bazel" "$HOME"/Library/Caches/bazel/_bazel_*/[0-9a-f]*
drop "$HOME/.cache/bazel-disk" "$HOME/.cache/bazel-repobuild" "$HOME/.cache/bazel-repo"
echo "job_completed: $(free_gb) GB free on $(df "$HOME" | awk 'NR==2 {print $NF}')"
exit 0
