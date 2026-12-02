"""The project index: what each project of the main repository says about itself, known before analysis.

A project is a directory with a `pubspec.yaml` that a lock of the root module
names: the lock's own directory, the members of the pub workspace its
pubspec declares, and the lock's relative `path:` packages. One repository
(`project_index_scan`) reads every project's pubspec through the pinned
`yaml2json`, in one process, and writes the text of `index.bzl`: `PROJECTS`,
each project's facts by Bazel package, as a struct:

- `name` and `language_version`: the pubspec's `name`, and the
  `languageVersion` pub writes for it (its `environment: sdk:` lower bound);
- `license`: `NOTICES`, else `LICENSE`, at the project's root.

Only these: names and versions, never a directory listing. What a project's
directory holds beyond them the macros glob in the package itself (the test
tree: `project_test_tree` in `//dart/private:project_defaults.bzl`), so a
fixture added or removed loads that package again and not every package that
loads the index.

The scan is fetched again whenever a file it read changes. The index the
macros load (`project_index`) is another repository, which copies the scan's
text: Bazel fetches it again only when that text changes, so a pubspec edit
that changes no fact (a new dependency, say) loads no BUILD file again. A
repository's files are new whenever it is fetched, and every package that
loads one of them is loaded again, whatever the bytes.

The `pub` extension declares `@dart_projects` for rules_dart's macros, and
the `flutter` extension its own index, which adds what only Flutter reads
(`flutter_l10n_repo.bzl`).
"""

load("//dart/pub/private:language_version.bzl", "derive_language_version")
load("//dart/pub/private:pub_sources.bzl", "lock_dir_segments", "path_package_dir")
load("//dart/pub/private:yaml2json.bzl", "yaml_to_json", "yaml_to_json_or_error")

visibility(["//dart/..."])

def pubspec_language_version(spec):
    """The `languageVersion` pub writes for a project: its `environment: sdk:` lower bound.

    pub's `LanguageVersion.fromSdkConstraint`, as `derive_language_version`
    mirrors it (2.7 for a missing or unbounded constraint).

    Args:
      spec: The project's decoded `pubspec.yaml`.

    Returns:
      A `<major>.<minor>` language version.
    """
    environment = spec.get("environment") if type(spec) == "dict" else None
    sdk = environment.get("sdk") if type(environment) == "dict" else None
    return derive_language_version(sdk if type(sdk) == "string" else "")

def project_facts(rctx, project_dir, spec):
    """What a project says about itself, for `project_bzl`.

    Args:
      rctx: The repository context; the files read are watched.
      project_dir: The project's directory, a path.
      spec: The project's decoded `pubspec.yaml`, or None without one.

    Returns:
      `struct(name, language_version, license)`.
    """
    if spec == None:
        return struct(name = "", language_version = "", license = "")
    license = ""
    for name in ("NOTICES", "LICENSE"):
        path = project_dir.get_child(name)
        rctx.watch(path)
        if path.exists and not path.is_dir:
            license = name
            break
    name = spec.get("name") if type(spec) == "dict" else None
    return struct(
        name = name if type(name) == "string" else "",
        language_version = pubspec_language_version(spec),
        license = license,
    )

def project_struct(facts, extra = ""):
    """A project's entry of `index.bzl`: a struct of `facts` and the `extra` fields, as Starlark text.

    Args:
      facts: The project's facts, as `project_facts` returns them.
      extra: More fields, each a line `    <name> = <value>,\\n`.

    Returns:
      The text of a `struct(...)` expression.
    """
    fields = ["name", "language_version", "license"]
    return "struct(\n%s%s)" % ("".join(["    %s = %r,\n" % (f, getattr(facts, f)) for f in fields]), extra)

# How many characters of file names one `yaml2json` process takes on Windows,
# whose command line is at most 32767 characters long; elsewhere one process
# takes them all.
_WINDOWS_ARGS = 24000

def yaml_to_json_batches(rctx, paths, names):
    """`yaml_to_json` over many files: one process, or on Windows as few as its command line allows.

    Args:
      rctx: The repository context.
      paths: The files, as paths.
      names: Names for diagnostics, one per path.

    Returns:
      One top-level mapping per path, in order.
    """
    if not rctx.os.name.lower().startswith("windows"):
        return yaml_to_json(rctx, paths, names)
    data = []
    start = 0
    for _ in range(len(paths)):
        if start >= len(paths):
            break
        end = start
        size = 0
        for i in range(start, len(paths)):
            size += len(str(paths[i])) + 3
            if size > _WINDOWS_ARGS and i > start:
                break
            end = i + 1
        data.extend(yaml_to_json(rctx, paths[start:end], names[start:end]))
        start = end
    return data

def projects_facts(rctx, projects):
    """Every project's facts and decoded pubspec, the pubspecs read in one `yaml2json` process.

    Args:
      rctx: The repository context; the files read are watched.
      projects: The projects' directories, relative to the main repository's root.

    Returns:
      Each project's directory to `struct(dir, spec, facts)`: its path, its
      decoded `pubspec.yaml` (None without one) and `project_facts`.
    """
    root = str(rctx.workspace_root)
    dirs = {p: rctx.path(root + ("/" + p if p else "")) for p in projects}
    pubspecs = {p: dirs[p].get_child("pubspec.yaml") for p in projects}
    for p in projects:
        rctx.watch(pubspecs[p])
    present = [p for p in projects if pubspecs[p].exists]
    decoded = yaml_to_json_batches(rctx, [pubspecs[p] for p in present], [(p + "/" if p else "") + "pubspec.yaml" for p in present])
    specs = {present[i]: decoded[i] for i in range(len(present))}
    return {
        p: struct(dir = dirs[p], spec = specs.get(p), facts = project_facts(rctx, dirs[p], specs.get(p)))
        for p in projects
    }

def index_bzl(entries, origin):
    """The text of `index.bzl`: `PROJECTS`, each entry by Bazel package.

    Args:
      entries: Each project's directory (its Bazel package) to its `struct(...)` text.
      origin: Who writes it, for the docstring.

    Returns:
      The file's text.
    """
    lines = ['"""Each project of the main repository, by Bazel package (%s)."""' % origin, "", "PROJECTS = {"]
    for package in sorted(entries):
        lines.append("    %r: %s," % (package, entries[package].replace("\n", "\n    ")))
    return "\n".join(lines + ["}", ""])

# The BUILD file of a project index.
INDEX_BUILD = """\
load("@bazel_skylib//:bzl_library.bzl", "bzl_library")

bzl_library(
    name = "index",
    srcs = ["index.bzl"],
    visibility = ["//visibility:public"],
)
"""

# The file of a scan that holds the text of `index.bzl`.
SCAN_FILE = "index.bzl.txt"

# The BUILD file of a scan.
SCAN_BUILD = 'exports_files(["%s"])\n' % SCAN_FILE

def _project_index_scan_impl(rctx):
    facts = projects_facts(rctx, rctx.attr.projects)
    rctx.file(SCAN_FILE, index_bzl({p: project_struct(facts[p].facts) for p in facts}, "rules_dart's project.bzl"))
    rctx.file("BUILD.bazel", SCAN_BUILD)

project_index_scan = repository_rule(
    implementation = _project_index_scan_impl,
    doc = "The text of a project index's `index.bzl`, from every project's pubspec (see `project.bzl`).",
    attrs = {"projects": attr.string_list(doc = "The projects' directories, relative to the main repository's root: their Bazel packages.")},
)

def _project_index_impl(rctx):
    # Read through a label, the scan's text is a recorded input: when the
    # scan is fetched again and writes the same text, this repository is not.
    rctx.file("index.bzl", rctx.read(rctx.attr.scan))
    rctx.file("projects.json", json.encode(sorted(rctx.attr.projects)))
    rctx.file("BUILD.bazel", INDEX_BUILD)

project_index = repository_rule(
    implementation = _project_index_impl,
    doc = "`index.bzl`: `PROJECTS`, every project's facts by Bazel package, as its scan wrote them; `projects.json`: their packages, for an extension to read.",
    attrs = {
        "projects": attr.string_list(doc = "The projects' directories, relative to the main repository's root: their Bazel packages."),
        "scan": attr.label(doc = "The scan's `index.bzl.txt`.", allow_single_file = True),
    },
)

def _norm(path):
    parts = []
    for p in path.replace("\\", "/").split("/"):
        if p in ("", "."):
            continue
        if p == ".." and parts and parts[-1] != "..":
            parts.pop()
        else:
            parts.append(p)
    return "/".join(parts)

def _child(root, rel, name):
    return root.get_child(rel + "/" + name if rel else name)

def project_dirs(module_ctx, locks):
    """The projects the root module's locks name, each with the locks that name it.

    Args:
      module_ctx: The extension's context; the pubspecs read are watched.
      locks: `(Label, packages)` for each lock of the root module, in
        declaration order; `packages` is the lock's decoded `packages`.

    Returns:
      Each project directory with a `pubspec.yaml` (relative to the main
      repository's root) to `struct(is_root, locks)`: whether it is a lock's
      own directory or a member of its pub workspace, rather than a `path:`
      package, and the indices of the locks that name it, in order.
    """
    found = {}
    root = None
    for i, (lock, packages) in enumerate(locks):
        project = "/".join(lock_dir_segments(lock))
        if root == None:
            root = module_ctx.path(lock).dirname
            for _ in project.split("/") if project else []:
                root = root.dirname
        found.setdefault(project, struct(is_root = [], locks = []))
        found[project].is_root.append(True)
        found[project].locks.append(i)
        for name, info in packages.items() if type(packages) == "dict" else []:
            if type(info) == "dict" and info.get("source") == "path":
                path = path_package_dir(name, info, lock).dir
                if path != None:
                    found.setdefault(path, struct(is_root = [], locks = []))
                    found[path].locks.append(i)
    if root == None:
        return {}

    # The members of the workspaces the lock directories' pubspecs declare.
    owners = sorted([p for p in found if found[p].is_root])
    specs = [_child(root, p, "pubspec.yaml") for p in owners]
    for spec in specs:
        module_ctx.watch(spec)
    present = [i for i in range(len(specs)) if specs[i].exists]
    decoded = yaml_to_json_or_error(module_ctx, [specs[i] for i in present])
    for k in range(len(present)):
        data = decoded.data[k] if decoded.data != None else {}
        members = data.get("workspace") if type(data) == "dict" else None
        owner = owners[present[k]]
        for member in members if type(members) == "list" else []:
            if type(member) == "string" and member and "*" not in member and not member.startswith("/") and member[1:2] != ":":
                path = _norm((owner + "/" if owner else "") + member)
                found.setdefault(path, struct(is_root = [], locks = []))
                found[path].is_root.append(True)
                found[path].locks.extend(found[owner].locks)
    result = {}
    for project in sorted(found):
        pubspec = _child(root, project, "pubspec.yaml")
        module_ctx.watch(pubspec)
        if pubspec.exists:
            result[project] = struct(is_root = bool(found[project].is_root), locks = found[project].locks)
    return result

def register_dart_projects(module_ctx, locks):
    """Declares `@dart_projects`, the index of the projects of the root module's locks.

    Args:
      module_ctx: The `pub` extension's context.
      locks: `(Label, packages)` for each `from_lock` and `project` lock of
        the root module; a project two of them name is one entry.
    """
    projects = sorted(project_dirs(module_ctx, locks))
    project_index_scan(name = "dart_projects_scan", projects = projects)
    project_index(name = "dart_projects", projects = projects, scan = "@dart_projects_scan//:" + SCAN_FILE)
