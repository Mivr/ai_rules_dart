"""Targets of the pods of a plugin of the workspace: a Flutter plugin the app takes by `path:`.

The plugin's own `BUILD.bazel` calls `flutter_ios_plugin_pods()` of the pin's `@apple_model//:defs.bzl`,
which calls `path_pod_targets` here with what the pin holds for the plugin's directory. The targets are
those of every other pod (`pod_library` of `targets.bzl`, the same flags, module maps, `Info.plist`
files and linkage), over the plugin's own files: they are files of this package, so that an edit of
one of them is an ordinary build. What CocoaPods generates for a pod (the header stores, the module
map and umbrella header, the prefix header, the `Info.plist` files) is written by actions of this
package instead of by a repository rule (`store.bzl` has the layout).

The model is the only description: no podspec is read. A file the model lists that is not on disk, and
a file beside the pod's sources that the model does not list, stop the pod's library at analysis with
the pin command: stock builds a new file of a path plugin only after `pod install`, and these rules
only after a new pin. A podspec's `prepare_command` stops it too: CocoaPods runs it in the plugin's
directory at every `pod install` (`Installer::PodSourceInstaller`, for a local pod), and these rules do
not run a script in the workspace.
"""

load(":hub.bzl", "apple_model_error")
load(":store.bzl", "pod_store")
load(":targets.bzl", "pod_library")

# Stand for the package's directory in the words of the pod's flags, until they are final: the
# header stores of a pod of the workspace are outputs, under `$(BINDIR)`, and its sources are not.
_HERE = "RDF_PATH_POD_PACKAGE"
_BINDIR = "RDF_PATH_POD_BINDIR"

# Files a pod compiles or includes: one of these beside its sources that the model does not list is
# a file added after the pin.
_COMPILED = ["c", "cc", "cpp", "cxx", "h", "hh", "hpp", "m", "mm", "swift"]

_PLAIN = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_+=:,./-"

def _path_pod_store_impl(ctx):
    package = ctx.label.package
    by_path = {f.short_path.removeprefix(package + "/"): f for f in ctx.files.srcs}
    for out in ctx.outputs.outs:
        path = out.short_path.removeprefix(package + "/")
        if path in ctx.attr.links:
            ctx.actions.symlink(output = out, target_file = by_path[ctx.attr.links[path]])
        else:
            ctx.actions.write(out, ctx.attr.files[path])
    return [DefaultInfo(files = depset(ctx.outputs.outs))]

path_pod_store = rule(
    doc = "What CocoaPods generates into the Pods directory for a pod of the workspace, as outputs of its package.",
    implementation = _path_pod_store_impl,
    attrs = {
        "files": attr.string_dict(doc = "An output's path in the package to its text."),
        "links": attr.string_dict(doc = "An output's path in the package to the path of the plugin's file it stands for."),
        "outs": attr.output_list(mandatory = True, doc = "Every path of `links` and `files`."),
        "srcs": attr.label_list(allow_files = True, doc = "The plugin's files that `links` names."),
    },
)

def _listed(pod):
    """Every path of the pod the model names, relative to its root; a directory ends in `/`."""
    paths = list(pod["sources"]) + pod["non_arc_sources"] + pod["headers"]["all"]
    paths += pod["headers"]["mapped"].values() + pod["headers"]["public"].values()
    paths += pod["resources"]
    for info in pod["resource_bundles"].values():
        paths += info["files"]
    vendored = pod["vendored"]
    paths += [xc["path"] + "/" for xc in vendored["xcframeworks"]]
    paths += [f + "/" for f in vendored["static_frameworks"] + vendored["dynamic_frameworks"]]
    paths += vendored["static_libraries"] + vendored["dynamic_libraries"]
    for key in ("module_map", "prefix_header_file"):
        if pod.get(key):
            paths.append(pod[key])
    return {path: True for path in paths}

def path_pod_refusals(pod):
    """What a pod of the workspace has that the rules refuse beside what they refuse for every pod.

    Args:
        pod: The pod's entry of the model.

    Returns:
        One line per refusal.
    """
    if pod["features"].get("prepare_command"):
        return ["its podspec has a prepare_command, which CocoaPods runs in the plugin's directory at every `pod install`; these rules do not run it in the workspace. Do what it does in the plugin's files and take it out of the podspec, then pin again"]
    return []

def disk_check(pod, root, pin_command):
    """What the model says of a pod's files against the files of the package, as refusals.

    Called where the package's BUILD file is read: it globs the pod's directory.

    Args:
        pod: The pod's entry of the model.
        root: The pod's directory in the package.
        pin_command: How the model is pinned again, for messages.

    Returns:
        One line per refusal, for the error of the pod's library: files the model lists that are not
        on disk, and files beside the pod's sources that it does not list.
    """
    on_disk = native.glob([root + "/**"], allow_empty = True)
    files = {path.removeprefix(root + "/"): True for path in on_disk}
    listed = _listed(pod)
    missing = []
    for path in sorted(listed):
        if path.endswith("/"):
            if not [f for f in files if f.startswith(path)]:
                missing.append(path)
        elif path not in files:
            missing.append(path)
    beside = {path.rpartition("/")[0]: True for path in list(pod["sources"]) + pod["headers"]["all"]}
    added = sorted([
        path
        for path in files
        if path not in listed and path.rpartition("/")[0] in beside and path.rpartition(".")[2] in _COMPILED
    ])
    cannot = []
    if missing:
        cannot.append("the model lists files of it that are not on disk: %s. %s" % (", ".join(missing[:10]), pin_command))
    if added:
        cannot.append("files beside its sources are not in the model, so they would not be built: %s. A file added to a plugin is built after a new pin, as stock builds it after `pod install`. %s" % (", ".join(added[:10]), pin_command))
    return cannot

def _path_store(name, pod, model, outs, cannot):
    """Where the generated files of a pod of the workspace are: outputs of its package."""
    package = native.package_name()
    own = model["deps"][name]["label"]
    module = pod["build"]["module_name"]
    cannot = list(cannot)
    for c in package.elems():
        if c not in _PLAIN:
            cannot.append("its directory %s has a character its flags cannot carry (%s)" % (package, c))
            break

    def workspace_root(label):
        return _HERE if label == own else native.package_relative_label(label).workspace_root

    def words(words):
        return [
            w.replace(_HERE + "/hdr/", _BINDIR + "/" + package + "/hdr/")
                .replace(_HERE + "/gen/", _BINDIR + "/" + package + "/gen/")
                .replace(_HERE + "/", package + "/")
                .replace(_BINDIR, "$(BINDIR)")
            for w in words
        ]

    module_map = "hdr/%s/public/%s/module.modulemap" % (name, module)
    return struct(
        public = [p for p in outs if p.startswith("hdr/%s/public/" % name)],
        private = [p for p in outs if p.startswith("hdr/%s/private/" % name)],
        umbrella = [p for p in outs if p.startswith("hdr/%s/umbrella/" % name) and p.endswith(".h")],
        module_map = [module_map] if module_map in outs else [],
        here = _HERE,
        workspace_root = workspace_root,
        words = words,
        cannot = cannot,
    )

def path_pod_targets(name, spec, pin_command, visibility = None):
    """Declares the targets of the pods of one plugin of the workspace, in the plugin's package.

    Args:
        name: A target that builds every pod of the package.
        spec: What the pin holds for the package (`PATH_PODS` of the hub): `pods`, `deps` (label
            and root of each pod and of what they depend on), `engine`, `min_os`, `model`,
            `project`; None when the pin has no pod of this directory.
        pin_command: How the model is pinned again, for messages.
        visibility: Of the pods' libraries and frameworks; the pin's aggregate targets depend on them.
    """
    if spec == None:
        apple_model_error(
            name = name,
            message = "apple_model: //%s calls flutter_ios_plugin_pods(), and the pin has no pod of this directory: the plugin is not in it, or has no podspec. %s Or take the call out." % (native.package_name(), pin_command),
            tags = ["manual"],
        )
        return
    for pod_name, pod in spec["pods"].items():
        root = spec["deps"][pod_name]["root"]
        layout = pod_store(pod_name, pod, spec["model"])
        links = {path: root + "/" + target for path, target in layout.links.items()}
        outs = sorted(links) + sorted(layout.files)
        path_pod_store(
            name = pod_name + ".store",
            srcs = sorted({target: True for target in links.values()}),
            links = links,
            files = layout.files,
            outs = outs,
        )
        cannot = path_pod_refusals(pod) + disk_check(pod, root, pin_command)
        pod_library(pod_name, pod, spec, _path_store(pod_name, pod, spec, outs, cannot), visibility = visibility)
    native.filegroup(name = name, srcs = [":" + pod_name for pod_name in sorted(spec["pods"])], tags = ["manual"])

def path_pod_placeholders(name, missing):
    """Error targets of the hub that stand for pods whose plugin's directory has no BUILD file.

    Args:
        name: Unused; a macro has a name.
        missing: A target's name to its error.
    """
    for target, message in missing.items():
        apple_model_error(name = target, message = message, tags = ["manual"])
