"""Read and validate `ops/ci-runner/pins.json`: every downloaded artifact pinned by version, URL and sha256.

`build.sh` calls this module, so a missing, empty, malformed or UNPINNED checksum stops the build before docker
runs. Nothing here touches the network.

CLI:
  python3 pins.py check     print one line and exit 0, or name the broken pin and exit 1
  python3 pins.py shell     print the shell assignments build.sh `eval`s (same validation)
"""
from __future__ import annotations

import json
import re
import shlex
import sys
from pathlib import Path

PINS = Path(__file__).resolve().parent / "pins.json"
SHA256 = re.compile(r"^[0-9a-f]{64}$")
UNPINNED = "UNPINNED"
FIELDS = ("version", "url", "sha256")
# pins.json key -> prefix of the shell variables build.sh reads
SHELL_PREFIX = {"ubuntu": "UBUNTU", "actions_runner": "RUNNER", "gh": "GH", "bazelisk": "BAZELISK",
                "actionlint": "ACTIONLINT", "yq": "YQ",
                "jdk": "JDK", "android_cmdline_tools": "ANDROID_CMDLINE_TOOLS",
                "android_platform_tools": "ANDROID_PLATFORM_TOOLS", "android_platform_34": "ANDROID_PLATFORM_34",
                "android_platform_35": "ANDROID_PLATFORM_35", "android_platform_36": "ANDROID_PLATFORM_36",
                "android_build_tools_35": "ANDROID_BUILD_TOOLS_35", "android_build_tools_36": "ANDROID_BUILD_TOOLS_36",
                "android_ndk": "ANDROID_NDK"}


class PinError(RuntimeError):
    """pins.json is unreadable, incomplete, or holds a checksum that cannot be trusted."""


def load(path: Path = PINS) -> dict:
    """The parsed pins file at `path`."""
    try:
        raw = path.read_text()
    except OSError as exc:
        raise PinError(f"cannot read {path}: {exc.strerror or exc}") from exc
    try:
        pins = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise PinError(f"{path} is not valid JSON: {exc}") from exc
    if not isinstance(pins, dict):
        raise PinError(f"{path} must hold an object keyed by artifact name")
    return pins


def checksum(name: str, entry: object) -> str:
    """The 64-hex sha256 of `name`; refuses UNPINNED, a missing value, a wrong length and non-hex digits."""
    if not isinstance(entry, dict):
        raise PinError(f"pins.json: {name} must be an object with {', '.join(FIELDS)}")
    sha = entry.get("sha256")
    if sha == UNPINNED:
        raise PinError(f"pins.json: {name}.sha256 is UNPINNED; record the real sha256 before building")
    if not isinstance(sha, str) or not SHA256.match(sha):
        raise PinError(f"pins.json: {name}.sha256 must be 64 lowercase hex digits, got {sha!r}")
    return sha


def check(pins: dict) -> None:
    """Raise PinError unless `pins` holds exactly the known artifacts, each complete and pinned."""
    missing = [name for name in SHELL_PREFIX if name not in pins]
    unknown = sorted(name for name in pins if name not in SHELL_PREFIX)
    if missing or unknown:
        raise PinError(
            f"pins.json must hold exactly {', '.join(SHELL_PREFIX)}; "
            f"missing: {', '.join(missing) or 'none'}; unknown: {', '.join(unknown) or 'none'}"
        )
    for name in SHELL_PREFIX:
        entry = pins[name]
        checksum(name, entry)
        for field in ("version", "url"):
            value = entry.get(field)
            if not isinstance(value, str) or not value:
                raise PinError(f"pins.json: {name}.{field} is missing or empty")
        if not entry["url"].startswith("https://"):
            raise PinError(f"pins.json: {name}.url must be https, got {entry['url']!r}")


def shell(pins: dict) -> str:
    """Shell assignments for build.sh; quoted so a URL never breaks the eval."""
    lines = []
    for name, prefix in SHELL_PREFIX.items():
        entry = pins[name]
        lines.append(f"{prefix}_VERSION={shlex.quote(entry['version'])}")
        lines.append(f"{prefix}_URL={shlex.quote(entry['url'])}")
        lines.append(f"{prefix}_SHA256={shlex.quote(checksum(name, entry))}")
    return "\n".join(lines)


def main(argv: list[str]) -> int:
    if len(argv) != 1 or argv[0] not in ("check", "shell"):
        print("usage: python3 pins.py check|shell", file=sys.stderr)
        return 2
    try:
        pins = load()
        check(pins)
        text = shell(pins) if argv[0] == "shell" else f"pins.py: {len(SHELL_PREFIX)} artifacts pinned in {PINS}"
    except PinError as exc:
        print(f"pins.py: {exc}", file=sys.stderr)
        return 1
    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
