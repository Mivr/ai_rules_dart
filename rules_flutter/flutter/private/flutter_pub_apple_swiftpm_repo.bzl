"""The repository rule of one `swiftpm_model.json` package (slice 3 of docs/swiftpm-model.md).

Lazy: the extension declares one per package the model's plugins reach, and Bazel fetches it only when a
target of it is reached. It downloads the archive named in the model by its sha256, writes the BUILD file
`swiftpm_model_package_build` makes from the model entry and the module maps it generates. It runs no
`swift` and reads no `Package.swift`.
"""

load(":download.bzl", "pinned_download_and_extract")
load(":flutter_pub_apple_swiftpm.bzl", "swiftpm_model_package_build")
load(":flutter_pub_walk.bzl", "PUB_WALK_BOUND")
load(":swiftpm_header_reach.bzl", "swiftpm_reachable_headers")
load(":swiftpm_package.bzl", "swiftpm_hoist_package_root")
load(":swiftpm_paths.bzl", "swiftpm_join_path", "swiftpm_normalize_relative_path")
load(":swiftpm_resources.bzl", "swiftpm_list_resource_files")

visibility(["//flutter/..."])

_EXTRACT_DIR = ".swiftpm_extract"
_HEADER_EXTENSIONS = ["h", "hh", "hpp", "hxx", "inc"]

def _private_headers(ctx, package):
    """The headers of each clang target outside its public-headers directory.

    The model lists the public headers only; the sources include the others, so they must be inputs.
    Two sets: the headers in the target's own directory (all of them, bounded), and the headers
    outside it that the target reaches. A `header_search_path` may leave the target's directory and
    stay in the package (`FirebaseCore` names the package root, `../..`); the headers under such a
    directory are not all inputs of the target: `swiftpm_reachable_headers` reads the includes of the
    target's sources and headers, and lists the files they resolve to in the target's directory, the
    public-headers directory and each search path.
    """
    found = {}

    def is_file(path):
        entry = ctx.path(path)
        return entry.exists and not entry.is_dir

    for name, target in package["targets"].items():
        if target["kind"] != "clang":
            continue
        root = swiftpm_normalize_relative_path(target["path"]).path
        public = swiftpm_join_path(root, swiftpm_normalize_relative_path(target.get("public_headers", "include")).path)
        prefix = public + "/" if public else ""
        own = {}
        stack = [root if root else "."]
        for _ in range(PUB_WALK_BOUND):
            if not stack:
                break
            current = stack.pop()
            for child in ctx.path(current).readdir():
                full = child.basename if current == "." else swiftpm_join_path(current, child.basename)
                if child.is_dir:
                    stack.append(full)
                elif full.rsplit(".", 1)[-1] in _HEADER_EXTENSIONS and not (prefix and full.startswith(prefix)) and full != "Package.swift":
                    own[full] = True
        search = [root, public]
        for setting in target.get("settings", []):
            if setting["kind"] == "header_search_path":
                joined = swiftpm_normalize_relative_path(swiftpm_join_path(root, setting["path"]))
                if joined.ok and joined.path not in search:
                    search.append(joined.path)
        starts = [swiftpm_join_path(root, source) for source in target.get("sources", [])]
        starts += sorted(own.keys())
        starts += [swiftpm_join_path(public, header) for header in target.get("public_header_files", [])]
        reached = swiftpm_reachable_headers(starts, search, is_file, ctx.read, PUB_WALK_BOUND)
        if not reached.ok:
            fail("SwiftPM package {identity}: target {name}: {error}.".format(identity = repr(ctx.attr.identity), name = repr(name), error = reached.error))
        headers = dict(own)
        for path in reached.files:
            if not (prefix and path.startswith(prefix)) and path != "Package.swift":
                headers[path] = True
        found[name] = sorted(headers.keys())
    return found

def _resource_files(ctx, package):
    """What each target with resources has on disk, for `swiftpm_resource_plan`."""
    found = {}
    for name, target in package["targets"].items():
        if target.get("resources"):
            found[name] = swiftpm_list_resource_files(ctx, swiftpm_normalize_relative_path(target["path"]).path, target)
    return found

def _impl(ctx):
    package = json.decode(ctx.attr.package_json)
    identity = ctx.attr.identity
    if ctx.attr.source_unused:
        # Every reached target is binary: the source archive is never fetched.
        built = swiftpm_model_package_build(identity, package, ctx.attr.dep_repos, {}, {}, ctx.attr.binary_repos, ctx.attr.reached_targets, True)
    else:
        pinned_download_and_extract(ctx, url = package["source"]["archive"], sha256 = package["source"]["sha256"], output = _EXTRACT_DIR)
        error = swiftpm_hoist_package_root(ctx, identity)
        if error:
            fail(error)
        built = swiftpm_model_package_build(identity, package, ctx.attr.dep_repos, _private_headers(ctx, package), _resource_files(ctx, package), ctx.attr.binary_repos)
    if not built.ok:
        fail(built.error)
    for path, content in built.files.items():
        ctx.file(path, content)
    ctx.file("BUILD.bazel", built.text)
    return ctx.repo_metadata(reproducible = True)

swiftpm_model_package = repository_rule(
    implementation = _impl,
    doc = "One package of `swiftpm_model.json`: its pinned archive and a BUILD file made from the model entry.",
    attrs = {
        "binary_repos": attr.string_dict(doc = "The name of each reached binary target of the package, to its repository name."),
        "dep_repos": attr.string_dict(doc = "The identity of each package this one depends on, to its repository name."),
        "identity": attr.string(mandatory = True, doc = "The SwiftPM identity."),
        "package_json": attr.string(mandatory = True, doc = "The package's entry of the model, as JSON."),
        "reached_targets": attr.string_list(doc = "The reached targets of the package; read when `source_unused`."),
        "source_unused": attr.bool(doc = "True when every reached target is binary, so the source archive is not fetched."),
    },
)
