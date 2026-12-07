# Ephemeral CI runner image for Mivr/ai_rules_dart on the Xeon hosts: Ubuntu 24.04 + the actions runner + the
# tools the hosted ubuntu image gives the workflows (git, jq, yq, unzip, zip, rsync, python3, a C toolchain, gh,
# bazelisk, actionlint) plus the Android toolchain the hosted image has: JDK 21, the SDK (cmdline-tools,
# platform-tools, platforms 34-36, build-tools 35 and 36, NDK 28.2) in /opt/android-sdk.
#
# Built by build.sh, which reads pins.json and passes every version, URL and sha256 as a build arg. The base is
# pinned by digest here, and build.sh refuses to build unless that digest equals the "ubuntu" pin. The defaults
# below are empty on purpose: each RUN stops with a named error when a value is missing or UNPINNED.
#
# There is no docker client, no docker socket and no working sudo: /usr/local/bin/sudo is a shim that allows the
# few commands the workflows run through sudo and says so when it skips or refuses one (see sudo-shim.sh).
FROM ubuntu@sha256:a2d43bffc46670d7108bb3c0468c67c5557c4c92e83e1e34cbff1322ad1b94dc

ARG RUNNER_VERSION
ARG RUNNER_URL
ARG RUNNER_SHA256
ARG GH_VERSION
ARG GH_URL
ARG GH_SHA256
ARG BAZELISK_VERSION
ARG BAZELISK_URL
ARG BAZELISK_SHA256
ARG ACTIONLINT_VERSION
ARG ACTIONLINT_URL
ARG ACTIONLINT_SHA256
ARG YQ_VERSION
ARG YQ_URL
ARG YQ_SHA256
ARG JDK_VERSION
ARG JDK_URL
ARG JDK_SHA256
ARG ANDROID_CMDLINE_TOOLS_VERSION
ARG ANDROID_CMDLINE_TOOLS_URL
ARG ANDROID_CMDLINE_TOOLS_SHA256
ARG ANDROID_PLATFORM_TOOLS_VERSION
ARG ANDROID_PLATFORM_TOOLS_URL
ARG ANDROID_PLATFORM_TOOLS_SHA256
ARG ANDROID_PLATFORM_34_VERSION
ARG ANDROID_PLATFORM_34_URL
ARG ANDROID_PLATFORM_34_SHA256
ARG ANDROID_PLATFORM_35_VERSION
ARG ANDROID_PLATFORM_35_URL
ARG ANDROID_PLATFORM_35_SHA256
ARG ANDROID_PLATFORM_36_VERSION
ARG ANDROID_PLATFORM_36_URL
ARG ANDROID_PLATFORM_36_SHA256
ARG ANDROID_BUILD_TOOLS_35_VERSION
ARG ANDROID_BUILD_TOOLS_35_URL
ARG ANDROID_BUILD_TOOLS_35_SHA256
ARG ANDROID_BUILD_TOOLS_36_VERSION
ARG ANDROID_BUILD_TOOLS_36_URL
ARG ANDROID_BUILD_TOOLS_36_SHA256
ARG ANDROID_NDK_VERSION
ARG ANDROID_NDK_URL
ARG ANDROID_NDK_SHA256
# The container user gets the host user's ids so the bind-mounted cache directory stays owned by that user.
ARG UID=1000
ARG GID=1000

ENV DEBIAN_FRONTEND=noninteractive

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        build-essential ca-certificates curl file git jq patch pkg-config python3 python3-venv rsync \
        openssh-client unzip xz-utils zip zstd; \
    rm -rf /var/lib/apt/lists/*

# zstd is in the list above on purpose: @actions/cache (setup-bazel's caches) picks the compression from `zstd` on PATH and
# puts it in the cache version, so an image without it looked up gzip entries and never hit what hosted runners saved.
# The actions runner: a pristine distribution in /opt/actions-runner. entrypoint.sh copies it to a fresh work
# directory per container, so nothing a job leaves behind survives it.
RUN set -eux; \
    : "${RUNNER_VERSION:?RUNNER_VERSION is required}"; \
    : "${RUNNER_URL:?RUNNER_URL is required}"; \
    case "${RUNNER_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: actions/runner sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    curl -fsSL --retry 3 -o /tmp/actions-runner.tar.gz "$RUNNER_URL"; \
    echo "$RUNNER_SHA256  /tmp/actions-runner.tar.gz" | sha256sum -c -; \
    mkdir -p /opt/actions-runner; \
    tar -xzf /tmp/actions-runner.tar.gz -C /opt/actions-runner; \
    rm -f /tmp/actions-runner.tar.gz; \
    cd /opt/actions-runner; \
    ./bin/installdependencies.sh; \
    rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    : "${GH_VERSION:?GH_VERSION is required}"; \
    : "${GH_URL:?GH_URL is required}"; \
    case "${GH_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: gh sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    curl -fsSL --retry 3 -o /tmp/gh.tar.gz "$GH_URL"; \
    echo "$GH_SHA256  /tmp/gh.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/gh.tar.gz -C /tmp; \
    install -m 0755 "/tmp/gh_${GH_VERSION}_linux_amd64/bin/gh" /usr/local/bin/gh; \
    rm -rf /tmp/gh.tar.gz "/tmp/gh_${GH_VERSION}_linux_amd64"

# bazelisk answers to both names; the workflows call `bazel` and bazelisk selects the version a workspace pins.
RUN set -eux; \
    : "${BAZELISK_VERSION:?BAZELISK_VERSION is required}"; \
    : "${BAZELISK_URL:?BAZELISK_URL is required}"; \
    case "${BAZELISK_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: bazelisk sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    curl -fsSL --retry 3 -o /usr/local/bin/bazelisk "$BAZELISK_URL"; \
    echo "$BAZELISK_SHA256  /usr/local/bin/bazelisk" | sha256sum -c -; \
    chmod 0755 /usr/local/bin/bazelisk; \
    ln -sf /usr/local/bin/bazelisk /usr/local/bin/bazel

RUN set -eux; \
    : "${ACTIONLINT_VERSION:?ACTIONLINT_VERSION is required}"; \
    : "${ACTIONLINT_URL:?ACTIONLINT_URL is required}"; \
    case "${ACTIONLINT_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: actionlint sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    curl -fsSL --retry 3 -o /tmp/actionlint.tar.gz "$ACTIONLINT_URL"; \
    echo "$ACTIONLINT_SHA256  /tmp/actionlint.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/actionlint.tar.gz -C /tmp actionlint; \
    install -m 0755 /tmp/actionlint /usr/local/bin/actionlint; \
    rm -f /tmp/actionlint.tar.gz /tmp/actionlint

# The hosted image has yq; two workflow steps use it.
RUN set -eux; \
    : "${YQ_VERSION:?YQ_VERSION is required}"; \
    : "${YQ_URL:?YQ_URL is required}"; \
    case "${YQ_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: yq sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    curl -fsSL --retry 3 -o /usr/local/bin/yq "$YQ_URL"; \
    echo "$YQ_SHA256  /usr/local/bin/yq" | sha256sum -c -; \
    chmod 0755 /usr/local/bin/yq

# One non-root user with the host user's ids and no supplementary group. Created before the Android layers so they
# can be owned by it without a second copy of the SDK in a chown layer (the SDK stays writable: the android-ndk
# action runs `sdkmanager` for a package the image lacks).
RUN set -eux; \
    if getent group "${GID}" >/dev/null; then groupmod --new-name runner "$(getent group "${GID}" | cut -d: -f1)"; \
    else groupadd --gid "${GID}" runner; fi; \
    if getent passwd "${UID}" >/dev/null; then \
        usermod --login runner --gid "${GID}" --home /home/runner --move-home "$(getent passwd "${UID}" | cut -d: -f1)"; \
    else useradd --uid "${UID}" --gid "${GID}" --create-home --shell /bin/bash runner; fi; \
    usermod --groups '' runner

COPY install-pinned-archive.sh /usr/local/bin/aird-install-pinned-archive

# JDK 21 (Temurin) and the Android SDK, one layer per pin so a version bump rebuilds only its own layer and the
# layers above it are reused. Baked into the image, not mounted: the android-ndk action writes into the SDK when a
# package is missing, a mounted volume would be shared between the slots, and an image is the unit the cache
# keyspace (/etc/aird-image-id) already names. Every archive is checked against its pinned sha256 twice (here and in
# the helper). The emulator and its system image are not in the SDK: the rules fetch their own pinned copies through
# Bazel (flutter/private/android_headless_runtime_repo.bzl).
RUN set -eux; \
    : "${JDK_VERSION:?JDK_VERSION is required}"; \
    : "${JDK_URL:?JDK_URL is required}"; \
    case "${JDK_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: jdk-21 sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    aird-install-pinned-archive jdk-21 "${JDK_URL}" "${JDK_SHA256}" /opt/jdk "${UID}" "${GID}"

RUN set -eux; \
    : "${ANDROID_CMDLINE_TOOLS_VERSION:?ANDROID_CMDLINE_TOOLS_VERSION is required}"; \
    : "${ANDROID_CMDLINE_TOOLS_URL:?ANDROID_CMDLINE_TOOLS_URL is required}"; \
    case "${ANDROID_CMDLINE_TOOLS_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: cmdline-tools sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    aird-install-pinned-archive cmdline-tools "${ANDROID_CMDLINE_TOOLS_URL}" "${ANDROID_CMDLINE_TOOLS_SHA256}" /opt/android-sdk/cmdline-tools/latest "${UID}" "${GID}"

RUN set -eux; \
    : "${ANDROID_PLATFORM_TOOLS_VERSION:?ANDROID_PLATFORM_TOOLS_VERSION is required}"; \
    : "${ANDROID_PLATFORM_TOOLS_URL:?ANDROID_PLATFORM_TOOLS_URL is required}"; \
    case "${ANDROID_PLATFORM_TOOLS_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: platform-tools sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    aird-install-pinned-archive platform-tools "${ANDROID_PLATFORM_TOOLS_URL}" "${ANDROID_PLATFORM_TOOLS_SHA256}" /opt/android-sdk/platform-tools "${UID}" "${GID}"

RUN set -eux; \
    : "${ANDROID_PLATFORM_34_VERSION:?ANDROID_PLATFORM_34_VERSION is required}"; \
    : "${ANDROID_PLATFORM_34_URL:?ANDROID_PLATFORM_34_URL is required}"; \
    case "${ANDROID_PLATFORM_34_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: platform-34 sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    aird-install-pinned-archive platform-34 "${ANDROID_PLATFORM_34_URL}" "${ANDROID_PLATFORM_34_SHA256}" /opt/android-sdk/platforms/android-34 "${UID}" "${GID}"

RUN set -eux; \
    : "${ANDROID_PLATFORM_35_VERSION:?ANDROID_PLATFORM_35_VERSION is required}"; \
    : "${ANDROID_PLATFORM_35_URL:?ANDROID_PLATFORM_35_URL is required}"; \
    case "${ANDROID_PLATFORM_35_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: platform-35 sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    aird-install-pinned-archive platform-35 "${ANDROID_PLATFORM_35_URL}" "${ANDROID_PLATFORM_35_SHA256}" /opt/android-sdk/platforms/android-35 "${UID}" "${GID}"

RUN set -eux; \
    : "${ANDROID_PLATFORM_36_VERSION:?ANDROID_PLATFORM_36_VERSION is required}"; \
    : "${ANDROID_PLATFORM_36_URL:?ANDROID_PLATFORM_36_URL is required}"; \
    case "${ANDROID_PLATFORM_36_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: platform-36 sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    aird-install-pinned-archive platform-36 "${ANDROID_PLATFORM_36_URL}" "${ANDROID_PLATFORM_36_SHA256}" /opt/android-sdk/platforms/android-36 "${UID}" "${GID}"

RUN set -eux; \
    : "${ANDROID_BUILD_TOOLS_35_VERSION:?ANDROID_BUILD_TOOLS_35_VERSION is required}"; \
    : "${ANDROID_BUILD_TOOLS_35_URL:?ANDROID_BUILD_TOOLS_35_URL is required}"; \
    case "${ANDROID_BUILD_TOOLS_35_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: build-tools-35 sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    aird-install-pinned-archive build-tools-35 "${ANDROID_BUILD_TOOLS_35_URL}" "${ANDROID_BUILD_TOOLS_35_SHA256}" /opt/android-sdk/build-tools/35.0.0 "${UID}" "${GID}"

RUN set -eux; \
    : "${ANDROID_BUILD_TOOLS_36_VERSION:?ANDROID_BUILD_TOOLS_36_VERSION is required}"; \
    : "${ANDROID_BUILD_TOOLS_36_URL:?ANDROID_BUILD_TOOLS_36_URL is required}"; \
    case "${ANDROID_BUILD_TOOLS_36_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: build-tools-36 sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    aird-install-pinned-archive build-tools-36 "${ANDROID_BUILD_TOOLS_36_URL}" "${ANDROID_BUILD_TOOLS_36_SHA256}" /opt/android-sdk/build-tools/36.0.0 "${UID}" "${GID}"

RUN set -eux; \
    : "${ANDROID_NDK_VERSION:?ANDROID_NDK_VERSION is required}"; \
    : "${ANDROID_NDK_URL:?ANDROID_NDK_URL is required}"; \
    case "${ANDROID_NDK_SHA256:-}" in ""|UNPINNED) echo "Dockerfile: ndk sha256 is empty or UNPINNED; pins.json must pin it" >&2; exit 1;; esac; \
    aird-install-pinned-archive ndk "${ANDROID_NDK_URL}" "${ANDROID_NDK_SHA256}" /opt/android-sdk/ndk/28.2.13676358 "${UID}" "${GID}"

# The accepted SDK licences of the hosted image's SDK (Gradle's automatic package downloads need them).
COPY --chown=${UID}:${GID} android-licenses/ /opt/android-sdk/licenses/

ENV JAVA_HOME=/opt/jdk \
    ANDROID_HOME=/opt/android-sdk \
    ANDROID_SDK_ROOT=/opt/android-sdk \
    ANDROID_NDK_HOME=/opt/android-sdk/ndk/28.2.13676358 \
    ANDROID_NDK_ROOT=/opt/android-sdk/ndk/28.2.13676358 \
    ANDROID_NDK_LATEST_HOME=/opt/android-sdk/ndk/28.2.13676358 \
    TMPDIR=/home/runner/tmp \
    PATH=/opt/jdk/bin:/opt/android-sdk/cmdline-tools/latest/bin:/opt/android-sdk/platform-tools:${PATH}

# Identifies this image's inputs (pins, Dockerfile, shim, entrypoint). The remote-cache keyspace includes it, so an
# image change starts a fresh keyspace (.github/scripts/ci_remote_cache.sh reads /etc/aird-image-id).
ARG AIRD_IMAGE_ID
# Declared here, not at the top: with the classic builder every declared ARG is part of the cache key of every later RUN,
# and the id changes with each edit, so a top declaration rebuilt the apt layer and the SDK layers every time.
# TMPDIR is on the container's disk: the job container mounts an 8 GB tmpfs on /tmp (slot.py), too small for the
# emulator's disk check, which refuses to boot when the e2e runner's output base and AVD sit there.
# /home/runner/.cache must exist and belong to runner: slot.py mounts the seed overlay volume at
# /home/runner/.cache/aird-repos, and docker creates a missing parent of a mount point as root:root, which leaves
# bazelisk, the Bazel disk cache and every other ~/.cache user without write access.
# The image id, then the files that change most often. /etc/bazel.bazelrc exists and is writable so the android-ndk
# action's `sudo install ... /etc/bazel.bazelrc` works through the shim.
RUN set -eux; \
    : "${AIRD_IMAGE_ID:?AIRD_IMAGE_ID is required}"; \
    printf '%s\n' "$AIRD_IMAGE_ID" > /etc/aird-image-id; \
    install -m 0666 /dev/null /etc/bazel.bazelrc; \
    chown "${UID}:${GID}" /opt/android-sdk; \
    install -d -o runner -g runner -m 0755 /home/runner/work /home/runner/tmp /home/runner/.cache

COPY sudo-shim.sh /usr/local/bin/sudo
COPY entrypoint.sh /usr/local/bin/aird-entrypoint
RUN chmod 0755 /usr/local/bin/sudo /usr/local/bin/aird-entrypoint

USER runner
WORKDIR /home/runner
ENV RUNNER_ALLOW_RUNASROOT=0
ENTRYPOINT ["/usr/local/bin/aird-entrypoint"]
