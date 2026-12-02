"""Pod resolution records and the hub's `Podfile.lock` check for CocoaPods native dependencies."""

load("//flutter/private:podfile_lock.bzl", "read_podfile_lock")

visibility(["//flutter/..."])

def make_pod_resolution(
        kind,
        label = "",
        package = "",
        hub = "",
        pod = "",
        version = "",
        lock_label = "",
        reason = ""):
    """Create a pod resolution result struct.

    Args:
        kind: One of "skip", "label", "plugin", "drop", "unresolved".
        label: Resolved Bazel target label string, or "".
        package: Flutter plugin pub package name, or "".
        hub: Hub name, or "".
        pod: CocoaPods pod name, or "".
        version: Locked version string, or "".
        lock_label: Label string of the Podfile.lock, or "".
        reason: Refusal reason string, or "".

    Returns:
        A struct with the resolution fields.
    """
    return struct(
        kind = kind,
        label = label,
        package = package,
        hub = hub,
        pod = pod,
        version = version,
        lock_label = lock_label,
        reason = reason,
        ok = (kind != "unresolved"),
        error = reason,
    )

def pod_resolution_to_dict(res):
    """Convert a pod resolution struct to a deterministic JSON dict.

    Args:
        res: The resolution struct from `make_pod_resolution`.

    Returns:
        A dict with sorted keys suitable for JSON encoding.
    """
    return {
        "hub": res.hub,
        "kind": res.kind,
        "label": res.label,
        "lock_label": res.lock_label,
        "package": res.package,
        "pod": res.pod,
        "reason": res.reason,
        "version": res.version,
    }

def pod_resolution_from_dict(d):
    """Convert a validated JSON dict into a pod resolution struct.

    Args:
        d: A dict from `pod_resolution_to_dict`.

    Returns:
        The resolution struct.
    """
    kind = d.get("kind", "")
    reason = d.get("reason", "")
    return struct(
        hub = d.get("hub", ""),
        kind = kind,
        label = d.get("label", ""),
        lock_label = d.get("lock_label", ""),
        package = d.get("package", ""),
        pod = d.get("pod", ""),
        reason = reason,
        version = d.get("version", ""),
        ok = (kind != "unresolved"),
        error = reason,
    )

def hub_podfile_lock(pub_tag, pub_yaml):
    """Validate `pub_tag.ios_podfile_lock` when configured on the hub.

    Args:
        pub_tag: The `flutter.pub` tag struct.
        pub_yaml: Dict of label string to decoded YAML data; holds the
            tag's `Podfile.lock` when the tag sets one.

    Returns:
        `(podfile, lock_label)` tuple, or `(None, "")` when unset.
    """
    if getattr(pub_tag, "ios_podfile_lock", None) == None:
        return None, ""
    lock_label = str(pub_tag.ios_podfile_lock)
    podfile = read_podfile_lock(pub_yaml[lock_label], lock_label)
    if not podfile.ok:
        fail(podfile.error)
    return podfile, lock_label
