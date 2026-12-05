#!/usr/bin/env bash
# /usr/local/bin/sudo inside the CI runner image. There is no real sudo and no root: the workflows' few sudo calls
# are answered here, and everything else is refused with a message naming the command. Nothing is skipped silently:
# every no-op prints "aird sudo shim:" and the reason, so the job log shows it.
set -euo pipefail

say() { printf 'aird sudo shim: %s\n' "$*" >&2; }
refuse() { say "refused: sudo $* (this runner has no root; route the job to a hosted runner)"; exit 1; }

[ "$#" -gt 0 ] || refuse "(no command)"
cmd="$1"; shift

case "$cmd" in
    sysctl)
        # enable_linux_sandbox.sh: userns must already be on; the host sets it, so verify instead of writing.
        [ "$#" -eq 2 ] && [ "$1" = "-w" ] || refuse sysctl "$@"
        key="${2%%=*}"
        case "$key" in
            kernel.apparmor_restrict_unprivileged_userns) want=0 ;;
            kernel.unprivileged_userns_clone) want=1 ;;
            *) refuse sysctl -w "$2" ;;
        esac
        file="/proc/sys/$(printf '%s' "$key" | tr . /)"
        [ -r "$file" ] || { say "$key is not present here; nothing to set"; exit 0; }
        [ "$(cat "$file")" = "$want" ] || { say "$key is $(cat "$file"), the host must set it to $want"; exit 1; }
        say "$key is already $want"
        ;;
    install)
        # android-ndk action: `sudo install -m 0644 <tmp> /etc/bazel.bazelrc` (the file is pre-created, mode 0666).
        [ "$#" -eq 4 ] && [ "$1" = "-m" ] && [ "$4" = "/etc/bazel.bazelrc" ] || refuse install "$@"
        cat "$3" > /etc/bazel.bazelrc
        ;;
    udevadm|swapon|mkswap|fallocate|chmod|tee)
        # KVM udev rule and swap file steps of the emulator legs: /dev/kvm is passed in by the host with the right
        # permissions and the container has 24 GB, so these are skipped, loudly.
        case "$cmd:$*" in
            udevadm:*|swapon:*/extra.swap|swapon:*/bazel.swap|mkswap:*/extra.swap|mkswap:*/bazel.swap|fallocate:*/extra.swap|fallocate:*/bazel.swap|chmod:*/extra.swap|chmod:*/bazel.swap) ;;
            tee:/etc/udev/rules.d/*) cat > /dev/null ;;
            *) refuse "$cmd" "$@" ;;
        esac
        say "skipped: sudo $cmd $* (kvm is passed through by the host, memory is fixed by the container limit)"
        ;;
    *) refuse "$cmd" "$@" ;;
esac
