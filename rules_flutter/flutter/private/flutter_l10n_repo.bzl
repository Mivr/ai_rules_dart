"""The Flutter project index: rules_dart's project facts, and what gen-l10n writes, known before analysis.

The `flutter` module extension calls `register_l10n_repos`: for the projects
the root module's `flutter.pub` locks name (rules_dart's `project_dirs`: each
lock's directory, the members of the pub workspace its `pubspec.yaml`
declares, and the lock's `path:` packages) it declares
`@flutter_projects`, whose `index.bzl` holds each project's entry by Bazel
package for the macros (`flutter_gen_l10n.bzl`), written by
`@flutter_projects_scan`: rules_dart's facts
(`projects_facts`: the pubspec's name and language version, the licence file)
and, for a project with an `l10n.yaml`, the files gen-l10n will write, by path
under the project, and the files it reads. Every pubspec, every `l10n.yaml`
and every `.arb` file is read through the pinned `yaml2json`, a process for
each kind.

The names follow the Flutter tool: `output-dir` (by default `arb-dir`, by
default `lib/l10n`) holds `output-localization-file` (by default
`app_localizations.dart`) and one `<stem>_<language>.<extension>` per language
of the `.arb` files; `untranslated-messages-file` is written under the project.
An `.arb` file's language is that of its `@@locale`, or, without one, of its
name: the first `_`-separated part of two letters that the rest of the name can
follow as script, region and variants (`app_en`, `app_pt_BR`, `app_zh_Hant`).
The tool's own parser decides at build time; the action fails, naming the file,
when the two disagree, and `@@locale` settles it.

`@flutter_projects_scan` does the reading, and is fetched again when a
project's `l10n.yaml`, `pubspec.yaml`, licence file or anything in its
`arb-dir` changes. `@flutter_projects` copies its text (rules_dart's
`project_index`) and is fetched again only when the text changes: it holds
names, versions and the files gen-l10n reads and writes, never a directory
listing, so an edit to the text of an `.arb` file reruns the actions that
read it and loads no BUILD file again. The test tree is not read here: the test
macro globs it in its own package (rules_dart's `project_test_tree`).
"""

load("@rules_dart//dart/pub:project.bzl", "DART_PROJECTS_JSON", "SCAN_BUILD", "SCAN_FILE", "index_bzl", "project_dirs", "project_index", "project_struct", "projects_facts", "yaml_to_json_batches")
load("@rules_dart//dart/pub:yaml.bzl", "lock_packages_or_error", "yaml_to_json_or_error")
load("//flutter/private:flutter_pub_path.bzl", "is_absolute_lock_path")

visibility(["//flutter/..."])

_BUILD_FILES = ("BUILD", "BUILD.bazel")

def _is_word(c):
    return c.isalnum() or c == "_"

def _is_arb(name):
    # The tool lists `arb-dir` for names matching `(\w+)\.arb$`.
    return name.endswith(".arb") and len(name) > 4 and _is_word(name[-5])

def _follows_language(tokens):
    """Whether `tokens` can follow a language subtag: script, region, variants."""
    i = 0
    if i < len(tokens) and len(tokens[i]) == 4 and tokens[i].isalpha():
        i += 1
    if i < len(tokens) and ((len(tokens[i]) == 2 and tokens[i].isalpha()) or (len(tokens[i]) == 3 and tokens[i].isdigit())):
        i += 1
    for t in tokens[i:]:
        if not t.isalnum() or not ((5 <= len(t) and len(t) <= 8) or (len(t) == 4 and t[0].isdigit())):
            return False
    return True

# The languages of the tool's `_iso639Languages` (gen_l10n_types.dart) that
# are not two letters; every two-letter one is an ISO 639-1 code.
_THREE_LETTER_LANGUAGES = ["fil", "gsw"]

def _language_of_name(stem):
    """The language an `.arb` file's name gives, or None."""
    tokens = stem.replace("-", "_").split("_")
    for i in range(len(tokens)):
        t = tokens[i]
        is_language = (len(t) == 2 and t.isalpha()) or t.lower() in _THREE_LETTER_LANGUAGES
        if is_language and _follows_language(tokens[i + 1:]):
            return t.lower()
    return None

def _norm(path):
    """`path` as the tool normalises a file path option: no `.` or empty parts, `..` resolved."""
    parts = []
    for p in path.replace("\\", "/").split("/"):
        if p in ("", "."):
            continue
        if p == ".." and parts and parts[-1] != "..":
            parts.pop()
        else:
            parts.append(p)
    return "/".join(parts)

def _option(data, key, default = None):
    value = data.get(key)
    if value == None:
        return default
    if type(value) != "string":
        return None
    return _norm(value)

def _package_boundary(project_dir, rel_dir):
    """The first directory between the project and `rel_dir` that holds a BUILD file, or None."""
    path = project_dir
    walked = []
    for part in rel_dir.split("/") if rel_dir else []:
        path = path.get_child(part)
        walked.append(part)
        for b in _BUILD_FILES:
            if path.get_child(b).exists:
                return "/".join(walked)
    return None

# What the generated files import.
_IMPORTED = ("flutter", "flutter_localizations", "intl")

def _hub_deps(hub, hub_packages):
    return "[%s]" % ", ".join(["Label(%r)" % ("@%s//:%s" % (hub, p)) for p in _IMPORTED if p in hub_packages])

def _entry(info, facts, outputs = [], srcs = [], error = "", package = "", analysis_options = False):
    # rules_dart's project facts, and what gen-l10n writes and reads.
    # `hubs`: each hub of the project's lock, in declaration order, as its
    # canonical repository name and the packages the generated files import
    # from it; a target takes the one its own `deps` come from (`l10n_attach`).
    hubs = ["(Label(%r).repo_name, %s)" % ("@%s//:flutter" % hub, _hub_deps(hub, info["hub_packages"])) for hub in info["hubs"]]
    return project_struct(facts, "    outputs = %r,\n    srcs = %r,\n    error = %r,\n    package = %r,\n    analysis_options = %r,\n    hubs = [%s],\n" % (
        outputs,
        srcs,
        error,
        package,
        analysis_options,
        ", ".join(hubs),
    ))

def _l10n_plan(project_dir, info, found, config):
    """What a project's `l10n.yaml` says, before its `.arb` files are read.

    Returns:
      `struct(entry)`, the project's finished entry; or
      `struct(entry = None, arb_dir, output_dir, output_file, untranslated, header_file)`.
    """
    facts = found.facts
    spec = found.spec
    flutter = spec.get("flutter")
    generate = type(flutter) == "dict" and flutter.get("generate") == True
    if not generate and not info["is_root"]:
        # A dependency's localizations are its own: the tool generates only
        # the project it builds and the members of its workspace.
        return struct(entry = _entry(info, facts))

    arb_dir = _option(config, "arb-dir", "lib/l10n")
    output_dir = _option(config, "output-dir", arb_dir)
    output_file = _option(config, "output-localization-file", "app_localizations.dart")
    if arb_dir == None or output_dir == None or output_file == None:
        # A value of the wrong type. The action still runs, so the tool
        # reports it in its own words.
        return struct(entry = _entry(info, facts, outputs = ["lib/l10n/app_localizations.dart"], package = str(spec.get("name", ""))))
    for what, rel in (("arb-dir", arb_dir), ("output-dir", output_dir)):
        if rel.startswith("..") or is_absolute_lock_path(rel):
            return struct(entry = _entry(info, facts, error = "l10n.yaml: `%s: %s` is outside the project; Bazel builds a project's localizations inside it." % (what, rel)))
        boundary = _package_boundary(project_dir, rel)
        if boundary:
            return struct(entry = _entry(info, facts, error = (
                "l10n.yaml: `%s: %s` is inside %s, which holds a BUILD file and so is a Bazel package of its own; " +
                "gen-l10n reads and writes the project's own package. Remove that BUILD file."
            ) % (what, rel, boundary)))
    return struct(
        entry = None,
        arb_dir = arb_dir,
        output_dir = output_dir,
        output_file = output_file,
        untranslated = _option(config, "untranslated-messages-file"),
        header_file = _option(config, "header-file"),
    )

def _l10n_entry(rctx, project_dir, info, found, plan, arbs, decoded):
    """A project's entry from its plan and its `.arb` files (`arbs`, their names; `decoded`, their data or None)."""
    languages = {}
    for i in range(len(arbs)):
        data = decoded[i] if decoded != None else {}
        locale = data.get("@@locale") if type(data) == "dict" else None
        if type(locale) == "string" and locale:
            language = locale.split("_")[0]
        else:
            language = _language_of_name(arbs[i][:-len(".arb")])
        if language:
            languages[language] = True

    output_file = plan.output_file
    dot = output_file.rfind("/")
    base = output_file[dot + 1:]
    stem, _, extension = base.partition(".")
    out_prefix = plan.output_dir + "/" if plan.output_dir else ""
    outputs = [out_prefix + output_file]
    if stem and extension:
        outputs.extend([out_prefix + stem + "_" + language + "." + extension for language in sorted(languages)])
    if plan.untranslated:
        outputs.append(plan.untranslated)
    prefix = plan.arb_dir + "/" if plan.arb_dir else ""
    srcs = [prefix + a for a in arbs]
    if plan.header_file:
        srcs.append(_norm(prefix + plan.header_file))

    # `dart format` reads the project's `formatter:` options from it.
    options = project_dir.get_child("analysis_options.yaml")
    rctx.watch(options)
    return _entry(
        info,
        found.facts,
        outputs = sorted(outputs),
        srcs = srcs,
        package = str(found.spec.get("name", "")),
        analysis_options = options.exists,
    )

def _decode_arbs(rctx, arbs):
    """Each project's `.arb` files decoded, or None for a project one of whose files is not valid JSON or YAML.

    One `yaml2json` process for every project (one per project on Windows,
    whose command line is short, or when a file fails): a project whose file
    fails leaves its languages to the files' names, and the tool reports the
    file at build time.
    """
    if not rctx.os.name.lower().startswith("windows"):
        every = [a for p in sorted(arbs) for a in arbs[p]]
        result = yaml_to_json_or_error(rctx, [a.path for a in every], [a.shown for a in every])
        if result.data != None:
            decoded = {}
            i = 0
            for p in sorted(arbs):
                decoded[p] = result.data[i:i + len(arbs[p])]
                i += len(arbs[p])
            return decoded
    return {p: yaml_to_json_or_error(rctx, [a.path for a in arbs[p]], [a.shown for a in arbs[p]]).data for p in arbs}

def _flutter_project_index_scan_impl(rctx):
    infos = {p: json.decode(v) for p, v in rctx.attr.projects.items()}
    projects = sorted(infos)
    found = projects_facts(rctx, projects)
    entries = {}

    # Every `l10n.yaml`, in one `yaml2json` process.
    with_l10n = []
    for p in projects:
        l10n = found[p].dir.get_child("l10n.yaml")
        rctx.watch(l10n)
        if found[p].spec == None or not l10n.exists:
            entries[p] = _entry(infos[p], found[p].facts)
        else:
            with_l10n.append(p)
    configs = yaml_to_json_batches(rctx, [found[p].dir.get_child("l10n.yaml") for p in with_l10n], [(p + "/" if p else "") + "l10n.yaml" for p in with_l10n])

    # Every `.arb` file of those projects, in one more.
    plans = {}
    arbs = {}
    for i in range(len(with_l10n)):
        p = with_l10n[i]
        plan = _l10n_plan(found[p].dir, infos[p], found[p], configs[i])
        if plan.entry != None:
            entries[p] = plan.entry
            continue
        plans[p] = plan
        arb_path = found[p].dir.get_child(plan.arb_dir) if plan.arb_dir else found[p].dir
        rctx.watch_tree(arb_path)
        prefix = (p + "/" if p else "") + (plan.arb_dir + "/" if plan.arb_dir else "")
        arbs[p] = [
            struct(name = entry.basename, path = entry, shown = prefix + entry.basename)
            for entry in sorted(arb_path.readdir() if arb_path.exists and arb_path.is_dir else [], key = lambda e: e.basename)
            if _is_arb(entry.basename) and not entry.is_dir
        ]
    decoded = _decode_arbs(rctx, arbs)
    for p, plan in plans.items():
        entries[p] = _l10n_entry(rctx, found[p].dir, infos[p], found[p], plan, [a.name for a in arbs[p]], decoded[p])

    rctx.file(SCAN_FILE, index_bzl(entries, "rules_flutter's flutter_l10n_repo.bzl"))
    rctx.file("BUILD.bazel", SCAN_BUILD)

flutter_project_index_scan = repository_rule(
    implementation = _flutter_project_index_scan_impl,
    doc = "The text of `@flutter_projects//:index.bzl`: every project's facts and the files gen-l10n writes and reads for it, from its `l10n.yaml`.",
    attrs = {
        "projects": attr.string_dict(
            doc = "Each project's directory, relative to the main repository's root, to a JSON object: " +
                  "`hubs`, the `flutter.pub` hubs of its lock in declaration order, whose packages the generated files import; " +
                  "`hub_packages`, which of `flutter`, `flutter_localizations` and `intl` the lock holds; " +
                  "`is_root`, whether the Flutter tool generates for it (a lock's own project, or a member of its workspace) " +
                  "rather than for a `path:` dependency.",
        ),
    },
)

def add_project_hub(hubs, project, hub):
    """Adds `hub` to the project's hubs, after the ones declared before it.

    The first one is the project's default, as for `PUB_HUBS`: the first hub
    declared with the lock.

    Args:
      hubs: Each project's list of hub structs; changed in place.
      project: The project's directory.
      hub: The hub, a struct with `name` and `packages`.
    """
    own = hubs.setdefault(project, [])
    if hub.name not in [h.name for h in own]:
        own.append(hub)

def _uses_flutter(spec):
    for key in ("dependencies", "dev_dependencies"):
        deps = spec.get(key) if type(spec) == "dict" else None
        for dep in deps.values() if type(deps) == "dict" else []:
            if type(dep) == "dict" and dep.get("sdk") == "flutter":
                return True
    return False

def _check_dart_projects(module_ctx, found, tags):
    """Fails naming the `pub.project` tag for a pure-Dart project with a `test/` that `@dart_projects` lacks.

    Its `dart_test` comes from rules_dart, whose macros read only
    `@dart_projects`. `@dart_projects` is read only when such a project exists.
    """
    root = module_ctx.path(Label("@@//:MODULE.bazel")).dirname
    dirs = list(found)
    tests = [root.get_child(p + "/test" if p else "test") for p in dirs]
    for path in tests:
        module_ctx.watch(path)
    dirs = [dirs[i] for i in range(len(dirs)) if tests[i].exists]
    specs = yaml_to_json_or_error(module_ctx, [root.get_child(p + "/pubspec.yaml" if p else "pubspec.yaml") for p in dirs]).data or []
    dart = [dirs[i] for i in range(len(specs)) if not _uses_flutter(specs[i])]
    known = json.decode(module_ctx.read(DART_PROJECTS_JSON)) if dart else []
    missing = {}
    for p in dart:
        if p not in known:
            lock = tags[found[p].locks[0]].lock
            missing.setdefault("//%s:%s" % (lock.package, lock.name), []).append("//" + p)
    if missing:
        fail("".join([
            "flutter.pub: the lock %s names the pure-Dart package %s (no Flutter SDK dependency, a test/ directory), which rules_dart's macros do not know: its dart_test would run outside its package's directory, without its test fixtures and at the default language version. Add to MODULE.bazel:\n\n" % (lock, ", ".join(pkgs)) +
            '    pub = use_extension("@rules_dart//dart/pub:extensions.bzl", "pub")\n' +
            '    pub.project(lock = "%s")\n\n' % lock
            for lock, pkgs in sorted(missing.items())
        ]))

def register_l10n_repos(module_ctx, pub_yaml):
    """Declares `flutter_projects`, the index of the projects of the root module's locks.

    Args:
      module_ctx: The `flutter` extension's context.
      pub_yaml: Each `flutter.pub` tag's decoded lock, by label string.
    """
    tags = [tag for mod in module_ctx.modules if mod.is_root for tag in mod.tags.pub]
    locks = [(tag.lock, lock_packages_or_error(pub_yaml.get(str(tag.lock), {})).packages) for tag in tags]
    found_dirs = project_dirs(module_ctx, locks)
    _check_dart_projects(module_ctx, found_dirs, tags)
    projects = {}
    for project, found in found_dirs.items():
        hubs = {}
        for i in found.locks:
            packages = locks[i][1] or {}
            add_project_hub(hubs, project, struct(name = tags[i].name, packages = [p for p in _IMPORTED if p in packages]))
        projects[project] = json.encode({
            "hub_packages": hubs[project][0].packages,
            "hubs": [h.name for h in hubs[project]],
            "is_root": found.is_root,
        })
    flutter_project_index_scan(name = "flutter_projects_scan", projects = projects)
    project_index(name = "flutter_projects", projects = sorted(projects), scan = "@flutter_projects_scan//:" + SCAN_FILE)
