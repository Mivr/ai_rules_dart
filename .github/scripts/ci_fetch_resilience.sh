#!/usr/bin/env bash
# Makes Bazel's repository fetches survive a network blip on a CI runner (CI-WIN1).
#
# Usage: ci_fetch_resilience.sh [bazelrc]       default: $HOME/.bazelrc
#
# Writes one marked block, replacing an earlier one, to the user bazelrc:
#
#   common --experimental_repository_downloader_retries=5   Bazel's own downloads (BCR, GitHub, GCS) are retried
#   common --http_timeout_scaling=2                         and given twice the time
#   common --repo_env=GOPROXY=https://proxy.golang.org|direct
#
# The last line is for gazelle's `go_repository`: it does not use Bazel's downloader but runs `fetch_repo`, which
# asks the Go module proxy itself, so the two lines above do not reach it (a hosted Windows shard failed with
# `fetch_repo: golang.org/x/tools@v0.48.0: Get "https://proxy.golang.org/...": net/http: TLS handshake timeout`).
# Go falls through a comma-separated GOPROXY list only on a 404 or 410; the `|` separator falls through on any
# error, so a proxy that times out or refuses the connection sends the fetch to the module's own repository
# (`direct`). Every module is still checked against the `sum` that `go_repository` pins.
set -euo pipefail

rc_file="${1:-${AIRD_BAZELRC:-$HOME/.bazelrc}}"
begin="# >>> fetch resilience (ci_fetch_resilience.sh)"
end="# <<< fetch resilience"

# PowerShell hands over `C:\Users\...`: Git Bash wants `/c/Users/...`.
if command -v cygpath >/dev/null 2>&1; then rc_file="$(cygpath -u "$rc_file")"; fi
mkdir -p "$(dirname "$rc_file")"
if [ -f "$rc_file" ]; then
    tmp="$(mktemp)"
    awk -v b="$begin" -v e="$end" '$0==b{skip=1} !skip{print} $0==e{skip=0}' "$rc_file" > "$tmp"
    cat "$tmp" > "$rc_file"
    rm -f "$tmp"
fi
{
    echo "$begin"
    echo "common --experimental_repository_downloader_retries=5"
    echo "common --http_timeout_scaling=2"
    echo "common --repo_env=GOPROXY=https://proxy.golang.org|direct"
    echo "$end"
} >> "$rc_file"
echo "ci_fetch_resilience.sh: downloads retried 5x, timeouts x2, GOPROXY falls back to direct ($rc_file)"
