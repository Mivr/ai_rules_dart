#!/usr/bin/env bash
# Build aird-ci-runner:<image id> from ops/ci-runner with the pins in pins.json and the host user's uid/gid.
#
# The image id is the first 12 hex digits of sha256 over pins.json, Dockerfile, sudo-shim.sh, entrypoint.sh, install-pinned-archive.sh and android-licenses/*.
# It is baked into /etc/aird-image-id and names the remote-cache keyspace. Nothing is downloaded here: docker does
# that inside the build and checks every file against the sha256 passed below. Prints the image name on the last
# line of stdout.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

die() { printf 'build.sh: %s\n' "$*" >&2; exit 1; }

command -v docker >/dev/null 2>&1 || die "docker is not installed or not on PATH"
command -v python3 >/dev/null 2>&1 || die "python3 is not installed or not on PATH"

pins_env="$(python3 pins.py shell)" || die "pins.json is not usable; see the error above"
eval "$pins_env"

dockerfile_from="$(sed -n -E 's/^FROM ubuntu@sha256:([0-9a-f]{64})$/\1/p' Dockerfile)"
[ -n "$dockerfile_from" ] || die "Dockerfile has no 'FROM ubuntu@sha256:<64 lowercase hex>' line"
[ "$dockerfile_from" = "$UBUNTU_SHA256" ] || die "Dockerfile pins ubuntu@sha256:${dockerfile_from} but pins.json pins ${UBUNTU_SHA256}; update both"

uid="$(id -u)"
gid="$(id -g)"
[ "$uid" -ne 0 ] || die "do not build as root: the image user must own the cache directory on the host"

id="$(cat pins.json Dockerfile sudo-shim.sh entrypoint.sh install-pinned-archive.sh android-licenses/* | sha256sum | cut -c1-12)"
image="aird-ci-runner:${id}"
printf 'build.sh: building %s (uid=%s, gid=%s)\n' "$image" "$uid" "$gid" >&2
docker build \
    --build-arg "UID=${uid}" --build-arg "GID=${gid}" --build-arg "AIRD_IMAGE_ID=${id}" \
    --build-arg "RUNNER_VERSION=${RUNNER_VERSION}" --build-arg "RUNNER_URL=${RUNNER_URL}" --build-arg "RUNNER_SHA256=${RUNNER_SHA256}" \
    --build-arg "GH_VERSION=${GH_VERSION}" --build-arg "GH_URL=${GH_URL}" --build-arg "GH_SHA256=${GH_SHA256}" \
    --build-arg "BAZELISK_VERSION=${BAZELISK_VERSION}" --build-arg "BAZELISK_URL=${BAZELISK_URL}" --build-arg "BAZELISK_SHA256=${BAZELISK_SHA256}" \
    --build-arg "ACTIONLINT_VERSION=${ACTIONLINT_VERSION}" --build-arg "ACTIONLINT_URL=${ACTIONLINT_URL}" --build-arg "ACTIONLINT_SHA256=${ACTIONLINT_SHA256}" \
    --build-arg "YQ_VERSION=${YQ_VERSION}" --build-arg "YQ_URL=${YQ_URL}" --build-arg "YQ_SHA256=${YQ_SHA256}" \
    --build-arg "JDK_VERSION=${JDK_VERSION}" --build-arg "JDK_URL=${JDK_URL}" --build-arg "JDK_SHA256=${JDK_SHA256}" \
    --build-arg "ANDROID_CMDLINE_TOOLS_VERSION=${ANDROID_CMDLINE_TOOLS_VERSION}" --build-arg "ANDROID_CMDLINE_TOOLS_URL=${ANDROID_CMDLINE_TOOLS_URL}" --build-arg "ANDROID_CMDLINE_TOOLS_SHA256=${ANDROID_CMDLINE_TOOLS_SHA256}" \
    --build-arg "ANDROID_PLATFORM_TOOLS_VERSION=${ANDROID_PLATFORM_TOOLS_VERSION}" --build-arg "ANDROID_PLATFORM_TOOLS_URL=${ANDROID_PLATFORM_TOOLS_URL}" --build-arg "ANDROID_PLATFORM_TOOLS_SHA256=${ANDROID_PLATFORM_TOOLS_SHA256}" \
    --build-arg "ANDROID_PLATFORM_34_VERSION=${ANDROID_PLATFORM_34_VERSION}" --build-arg "ANDROID_PLATFORM_34_URL=${ANDROID_PLATFORM_34_URL}" --build-arg "ANDROID_PLATFORM_34_SHA256=${ANDROID_PLATFORM_34_SHA256}" \
    --build-arg "ANDROID_PLATFORM_35_VERSION=${ANDROID_PLATFORM_35_VERSION}" --build-arg "ANDROID_PLATFORM_35_URL=${ANDROID_PLATFORM_35_URL}" --build-arg "ANDROID_PLATFORM_35_SHA256=${ANDROID_PLATFORM_35_SHA256}" \
    --build-arg "ANDROID_PLATFORM_36_VERSION=${ANDROID_PLATFORM_36_VERSION}" --build-arg "ANDROID_PLATFORM_36_URL=${ANDROID_PLATFORM_36_URL}" --build-arg "ANDROID_PLATFORM_36_SHA256=${ANDROID_PLATFORM_36_SHA256}" \
    --build-arg "ANDROID_BUILD_TOOLS_35_VERSION=${ANDROID_BUILD_TOOLS_35_VERSION}" --build-arg "ANDROID_BUILD_TOOLS_35_URL=${ANDROID_BUILD_TOOLS_35_URL}" --build-arg "ANDROID_BUILD_TOOLS_35_SHA256=${ANDROID_BUILD_TOOLS_35_SHA256}" \
    --build-arg "ANDROID_BUILD_TOOLS_36_VERSION=${ANDROID_BUILD_TOOLS_36_VERSION}" --build-arg "ANDROID_BUILD_TOOLS_36_URL=${ANDROID_BUILD_TOOLS_36_URL}" --build-arg "ANDROID_BUILD_TOOLS_36_SHA256=${ANDROID_BUILD_TOOLS_36_SHA256}" \
    --build-arg "ANDROID_NDK_VERSION=${ANDROID_NDK_VERSION}" --build-arg "ANDROID_NDK_URL=${ANDROID_NDK_URL}" --build-arg "ANDROID_NDK_SHA256=${ANDROID_NDK_SHA256}" \
    -t "$image" . >&2
printf 'build.sh: built %s\n' "$image" >&2
printf '%s\n' "$image"
