"""One SDK reached through both models: a pod of `apple_model.json` and a package of `swiftpm_model.json`.

Detected by source identity, not by name (ADR 0008, point 4): each entry is reduced to a normalised
repository URL, and equal keys are one SDK. A pod without a git source is linked by `sdk_aliases`;
where neither works it is recorded in `overlap_unchecked` and nothing fails.
"""

visibility(["//flutter/...", "//tests/swiftpm_model/..."])

def source_key(url):
    """Reduces a repository URL to its identity: lower-case host and path, no scheme, no `.git`, no trailing `/`.

    Args:
        url: A git URL (`https://`, `http://`, `git://`, `ssh://`, or scp-like `git@host:path`).

    Returns:
        The key, or None when `url` is not a string with a host and a path.
    """
    if type(url) != "string":
        return None
    key = url.strip().lower()
    scheme_end = key.find("://")
    if scheme_end >= 0:
        key = key[scheme_end + 3:]
    else:
        # scp-like: `git@github.com:owner/repo.git`
        head = key.split("/")[0]
        if "@" in head and ":" in head:
            key = key.replace(":", "/", 1)
    if "@" in key.split("/")[0]:
        key = key.split("@", 1)[1]
    key = key.rstrip("/")
    key = key.removesuffix(".git").rstrip("/")
    if "/" not in key:
        return None
    return key

def find_overlaps(swiftpm_model, apple_model, swiftpm_file = "swiftpm_model.json", apple_file = "apple_model.json"):
    """Finds one SDK reached through both models.

    Linear in the two models: the packages are indexed by key once, then each pod is looked up.

    Args:
        swiftpm_model: The decoded `swiftpm_model.json`.
        apple_model: The decoded `apple_model.json`.
        swiftpm_file: The first file's name or label, for messages.
        apple_file: The second file's name or label, for messages.

    Returns:
        A struct: `errors` (one message per overlap, naming both entries, their files, the key and
        the fix) and `unchecked` (the pods that could not be compared: no git source and no alias).
    """
    by_key = {}
    for identity, package in swiftpm_model.get("packages", {}).items():
        key = source_key(package.get("source", {}).get("url"))
        if key != None:
            by_key.setdefault(key, []).append(identity)
    aliased = {}
    for identity, pods in swiftpm_model.get("sdk_aliases", {}).items():
        for pod in pods:
            aliased.setdefault(pod, []).append(identity)

    errors = []
    unchecked = []
    for pod_name, pod in apple_model.get("pods", {}).items():
        source = pod.get("source", {})
        identities = []
        how = ""
        key = source_key(source.get("git"))
        if key != None:
            identities = by_key.get(key, [])
            how = "the same source `%s`" % key
        if not identities and pod_name in aliased:
            identities = [i for i in aliased[pod_name] if i in swiftpm_model.get("packages", {})]
            how = "`sdk_aliases` of %s" % swiftpm_file
        if not identities and key == None and pod_name not in aliased and "path" not in source:
            # An `http` archive, or a source we cannot reduce: it cannot be compared.
            unchecked.append(pod_name)
        for identity in identities:
            errors.append(
                ("one SDK is linked through both models: pod `%s` of %s and package `%s` of %s (%s). " +
                 "Two copies of it would be linked into the app. Fix: take it from one model: " +
                 "remove the plugin that needs the pod, or the package, and pin again " +
                 "(`bazel run //:apple_pin` or `bazel run //:swiftpm_pin`).") %
                (pod_name, apple_file, identity, swiftpm_file, how),
            )
    return struct(errors = errors, unchecked = sorted(unchecked))
