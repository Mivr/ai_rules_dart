"""The `dart_analyzer_summary` aspect: an analyzer summary of each Dart package.

Under `//dart:analyzer_summaries`, the `dart_analyze` aspect checks a target's
own files against the summaries of its dependencies, rather than against their
source. This aspect makes those summaries. It propagates along `deps`,
`library`, and `_sky_engine`, and `dart_analyze` requires it, so every
dependency of an analyzed target carries one.

A summary is the declarations of a package's libraries, and what constants they
need. It holds no function bodies, so a body edit leaves a package's summary
unchanged and its dependents are not checked again. It is built by the
`summarize` mode of `//dart/private/tools:analyzer_summary`, with the pinned
`package:analyzer`.

A summary refers to the SDK's libraries, which no package's summary holds, so
every summary-mode action also reads the SDK's own summary, one per SDK,
`analyzer_sdk_summary`. When a closure carries Flutter's `sky_engine` and its
`lib/_embedder.yaml`, the aspect builds an embedder SDK summary (`--embedder-yaml`)
that adds `dart:ui` and the embedder's other `dart:` libraries to the SDK
summary, marks `sky_engine` covered, and propagates that embedder SDK summary to
dependents in `embedder_sdk_summaries`.

A target's summary provider describes its `DartInfo` closure, which is what its
dependents merge. Two kinds of walked edge are not part of it (see
`summary_closure_deps`): an analysis-only edge, which the target's
`DartAnalyzableInfo` merges and its `DartInfo` does not (rules_flutter's
`_sky_engine`), hands on only its embedder SDK summaries; and a target that
returns a dependency's `DartInfo` as its own (`package:test`'s
`dart_test_package`, a merged pub cycle's member target) hands on that
dependency's summary state.

With `--//dart:analyzer_summaries=false`, the aspect builds zero per-package
summaries, but still builds and propagates `sky_engine`'s embedder SDK summary
(`embedder_sdk.sum`) across dependencies so Flutter targets can be analyzed via
`analyzer_summary` in source mode. For SDKs outside the supported range
(`ANALYZER_MIN_LANGUAGE_VERSION` to `ANALYZER_MAX_LANGUAGE_VERSION`, 3.13 to
3.14) or closures with an unbacked embedder, stock SDK `dart analyze` via
`analyze_runner` serves as fallback.
"""

load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("//dart:providers.bzl", "DartAnalyzableInfo", "DartInfo")
load("//dart/private:aot_tool.bzl", "aot_tool_launch")
load("//dart/private:closure_facts.bzl", "facts_of", "lib_roots_of", "owner_fields", "owner_index", "owners_unique", "root_key")
load("//dart/private:common.bzl", "owned_package_records", "writable_home_env")
load("//dart/private:project_staging.bzl", "mangle_package_dir")
load("//dart/private:source_set.bzl", "package_for_index", "package_index")

visibility(["//dart/..."])

# Summaries are built on the build machine, with the exec tools SDK, the type
# `dart_analyze` uses for the same reason.
_TOOLCHAIN = "//dart:exec_tools_toolchain_type"

# The oldest Dart language version that compiles the analysis worker, as
# `<major>.<minor>`. Summary mode and worker-hosted full-source mode run
# `//dart/private/tools:analyzer_summary`, so they are used only when the
# analyzing toolchain's SDK is at least this version: an older SDK cannot
# compile the tool.
#
# Where the value comes from: the `language_version` of
# `//third_party/dart_linter:linter` and `//dart/lints:rules_dart_project_lints`
# ("3.13"), which use language features (such as primary constructors) that
# SDKs below 3.13 do not compile. If the vendored tool's language version
# changes, update this constant to match. Raising the value turns summary mode
# off for the SDKs below it.
ANALYZER_MIN_LANGUAGE_VERSION = "3.13"

# The newest Dart language version the pinned `package:analyzer` supports, as
# `<major>.<minor>`. Summary mode analyzes with that analyzer, so it is used only
# when the analyzing toolchain's SDK is not newer than this: a newer SDK may
# have language the analyzer cannot parse or type.
#
# Where the value comes from: the analyzer's `ExperimentStatus.currentVersion`,
# which is `_currentVersion` in `lib/src/dart/analysis/experiments.g.dart` of the
# pinned analyzer (14.5.0: `'3.14.0'`). When the pin in `dart/ext/pubspec.lock`
# moves, read the new value there and update this constant. Re-vendor
# `//third_party/dart_linter` from the same release at the same time, as its
# README says. Lowering the value turns summary mode off for the SDKs above it.
ANALYZER_MAX_LANGUAGE_VERSION = "3.14"

# A target of at least `BIG_ANALYSIS_MIN_SOURCES` own sources is summarized and
# analyzed under the mnemonics `DartAnalyzerSummaryBig` and `DartAnalyzeBig`:
# pools of their own, so with one worker each (`consumer_big_module.bazelrc`)
# every request for such a package reaches the worker that keeps its parsed
# units, linked bundles and diagnostics. The value is `BIG_MODULE_MIN_SOURCES`
# of the kernel side, for the same packages.
BIG_ANALYSIS_MIN_SOURCES = 2048

def analysis_mnemonic(base, source_count):
    """The mnemonic of an analysis action over `source_count` own sources.

    Args:
      base: `"DartAnalyze"` or `"DartAnalyzerSummary"`.
      source_count: How many sources of the target's own the action reads.

    Returns:
      `base + "Big"` for `BIG_ANALYSIS_MIN_SOURCES` or more, else `base`.
    """
    return base + "Big" if source_count >= BIG_ANALYSIS_MIN_SOURCES else base

def _major_minor(version):
    """Returns `(major, minor)` of an SDK version such as `3.13.5`, or None.

    Args:
      version: A `major.minor[.patch][-prerelease]` string.

    Returns:
      A tuple of two ints, or None when `version` does not start that way.
    """
    core = version.split("-")[0].split(".")
    if len(core) < 2 or not core[0].isdigit() or not core[1].isdigit():
        return None
    return (int(core[0]), int(core[1]))

def analyzer_summaries_supported(sdk_version):
    """Returns whether summary mode may analyze with an SDK of version `sdk_version`.

    True when the SDK's `major.minor` is between `ANALYZER_MIN_LANGUAGE_VERSION`
    and `ANALYZER_MAX_LANGUAGE_VERSION` (inclusive). A version that cannot be
    read is refused, so the build falls back to stock SDK `dart analyze` from
    source.

    Args:
      sdk_version: The analyzing toolchain's `DartSdkInfo.version`.

    Returns:
      A bool.
    """
    sdk = _major_minor(sdk_version)
    if sdk == None:
        return False
    min_sdk = _major_minor(ANALYZER_MIN_LANGUAGE_VERSION)
    max_sdk = _major_minor(ANALYZER_MAX_LANGUAGE_VERSION)
    return min_sdk <= sdk and sdk <= max_sdk

# Prefixes a package key in `DartAnalyzerSummaryInfo.packages` when the package is
# split across targets: its own summary is not built, and every dependent of the
# target reads the marker as uncovered (see `_summaries_ready`).
CONFLICT_PREFIX = "conflict:"

# A Flutter embedder. `dart:ui` is not in the Dart SDK: the analyzer finds it
# through the `lib/_embedder.yaml` of Flutter's `sky_engine`, which
# `dart_analyzer_summary` turns into an embedder SDK summary. A
# `dart_build_runner` with no Flutter SDK summary checks `embedder_in_closure`.
_EMBEDDER_PACKAGE = "sky_engine"
_EMBEDDER_FILE = "_embedder.yaml"

def embedder_in_closure(info):
    """Returns whether a target's closure holds a Flutter embedder.

    Read from the closure facts when the `DartInfo` carries them; the walk
    below runs only for a provider built without them.

    Args:
      info: The target's `DartInfo`.

    Returns:
      True when a package named `sky_engine` is in the closure, or any file
      `lib/_embedder.yaml` is in it.
    """
    facts = facts_of(info)
    if facts != None:
        return bool(facts.sky_engines or facts.embedders)
    for pkg in info.transitive_packages.to_list():
        if pkg.package_name == _EMBEDDER_PACKAGE:
            return True
    for f in info.transitive_resources.to_list():
        path = f.short_path
        if path == "lib/" + _EMBEDDER_FILE or path.endswith("/lib/" + _EMBEDDER_FILE):
            return True
    return False

def _own_embedder_yaml(info, files):
    """Returns the `lib/_embedder.yaml` file of `info`'s own `sky_engine` package, or None.

    Args:
      info: The target's `DartInfo`.
      files: Candidate `File`s, typically the target's `DefaultInfo` files.

    Returns:
      The `_embedder.yaml` `File` when `info` is `sky_engine` and carries one, or None.
    """
    if info.package_name != _EMBEDDER_PACKAGE:
        return None
    expected = ((info.lib_root + "/lib/") if info.lib_root else "lib/") + _EMBEDDER_FILE
    for f in files + info.transitive_resources.to_list():
        if f.short_path == expected:
            return f
    return None

def unbacked_embedder_in_closure(info, embedder_sdk_summary):
    """Returns whether `info`'s closure holds a Flutter embedder not backed by `embedder_sdk_summary`.

    A `sky_engine` package with `lib/_embedder.yaml` builds an embedder SDK
    summary (`embedder_sdk_summary`) that adds `dart:ui` and the rest of the
    embedder's `dart:` libraries to the SDK summary. When that summary is
    present, `sky_engine` and its `lib/_embedder.yaml` are backed; any other
    `lib/_embedder.yaml` (or `sky_engine` without an embedder SDK summary) is
    not.

    Args:
      info: The target's `DartInfo`.
      embedder_sdk_summary: The single embedder SDK summary `File` from the
        closure's `DartAnalyzerSummaryInfo.embedder_sdk_summaries`, or None.

    Returns:
      True when the closure has an embedder that `embedder_sdk_summary` does not
      cover.
    """
    if not embedder_in_closure(info):
        return False
    if embedder_sdk_summary == None:
        return True
    facts = facts_of(info)
    if facts != None:
        sky = {path: True for path in facts.sky_engines}
        return any([path not in sky for path in facts.embedders])
    sky_embedders = {
        ((pkg.lib_root + "/lib/") if pkg.lib_root else "lib/") + _EMBEDDER_FILE: True
        for pkg in info.transitive_packages.to_list()
        if pkg.package_name == _EMBEDDER_PACKAGE
    }
    for f in info.transitive_resources.to_list():
        path = f.short_path
        if (path == "lib/" + _EMBEDDER_FILE or path.endswith("/lib/" + _EMBEDDER_FILE)) and path not in sky_embedders:
            return True
    return False

DartAnalyzerSummaryInfo = provider(
    doc = "A target's analyzer summaries, for `dart_analyze` in analyzer-summary mode.",
    fields = {
        "summary": "File or None: the summary of this target's own libraries. None when it has none, or the flag is off.",
        "digest": "File or None: the per-library digests of `summary`'s public API (`<uri> TAB <sha256>` lines, sorted by URI), written by the action that writes `summary`. Changes when a library's summary does, and not for a body edit.",
        "transitive_summaries": "depset[File]: the summaries of this target and of every target it depends on.",
        "packaged_summaries": "depset[(str, File)]: the same summaries as `transitive_summaries`, each paired with the name of the package it summarizes. A consumer drops the pairs of its own package, which it reads from source.",
        "embedder_sdk_summaries": "depset[File]: embedder SDK summaries built from `sky_engine`'s `lib/_embedder.yaml` in this target's closure. When a single one is present, `summarize` and `analyze` read it instead of the plain SDK summary so `dart:ui` resolves.",
        "packages": "depset[str]: the keys (see `package_key`) of this target's own package and of every package its dependencies carry. A package in a closure that is missing here has no summary, so its dependents are analyzed from source.",
        "own_files": "depset[str]: `package_key` and `|` and the `short_path` of each of this target's own `lib/` sources, and of those of every target it depends on. Says which libraries the summaries define, so a target sharing its package with a dependency can tell whether it adds to that package.",
        "complete": "bool: `packages` holds the key of every package in this target's `DartInfo` closure and no conflict marker, and at every level the aspect reached exactly the dependencies `DartInfo` merged (an analysis-only edge, and a target forwarding a dependency's `DartInfo`, are read as `summary_closure_deps` says). A dependent whose dependencies are all complete needs no walk to know its closure is covered. False when not known.",
        "empty_key": "bool: `packages` holds the empty package's key (`|`), which a covered target owning no package adds.",
        "deps_complete": "struct or None: Set when every dependency is `complete`, the aspect reached exactly the dependencies `DartInfo` merged, and every package name and root in the closure has one owner. Then no dependency's summary covers this target's own packages, every other package of the closure is covered, and `own_in_dep_lib` says whether one of this target's own `.dart` files (or directories) lies in a covered package's `lib/`. `dart_analyze` reads it instead of walking the closure.",
    },
)

def _summary_state(complete = False, empty_key = False, deps_complete = None):
    """The closure facts a `DartAnalyzerSummaryInfo` carries for its dependents."""
    return struct(complete = complete, empty_key = empty_key, deps_complete = deps_complete)

def summary_complete(dep):
    """Whether a dependency's summary provider says its closure is fully covered.

    Args:
      dep: A dependency target that provides `DartAnalyzerSummaryInfo`.

    Returns:
      True when every package of the dependency's closure has a summary.
    """
    return getattr(dep[DartAnalyzerSummaryInfo], "complete", False)

def summary_empty_key(dep):
    """Whether a dependency's summary provider covers the empty package's key.

    Args:
      dep: A dependency target that provides `DartAnalyzerSummaryInfo`.

    Returns:
      True when the dependency's summary holds the libraries of the package
      with no name.
    """
    return getattr(dep[DartAnalyzerSummaryInfo], "empty_key", False)

def aligned_closure(info, deps):
    """Whether the aspect's closure attributes are exactly the deps `DartInfo` merged.

    The summary aspect walks `deps`, `library` and `_sky_engine`, while a
    `DartInfo` may merge targets from other attributes. Only when the two
    name the same targets do the dependencies' summary providers describe the
    `DartInfo` closure, so the facts below are read only then. The summary
    aspect passes the dependencies `summary_closure_deps` keeps; `dart_analyze`
    passes every walked target with the `DartInfo` it analyzes, which for a
    target with `DartAnalyzableInfo` is that provider's, analysis-only edges
    included.

    Args:
      info: The target's `DartInfo`.
      deps: The targets `closure_attrs` returns.

    Returns:
      True when they match, and every one carries a summary provider.
    """
    facts = facts_of(info)
    if facts == None:
        return False
    summarized = {}
    for d in deps:
        if DartInfo not in d:
            continue
        if DartAnalyzerSummaryInfo not in d:
            return False
        summarized[str(d.label)] = True
    merged = {label: True for label in facts.merged}
    return sorted(summarized.keys()) == sorted(merged.keys())

def summary_closure_deps(target, deps):
    """The walked dependencies whose summary state describes `target`'s `DartInfo` closure.

    The aspect walks `deps`, `library` and `_sky_engine`, and a target's
    summary provider describes the closure its dependents merge, its
    `DartInfo`'s. Two kinds of target walk an edge that closure does not have:

      * A target that returns a walked dependency's `DartInfo` as its own
        (`dart_test_package` over its `test_library`, a merged pub cycle's
        member target over the merged library). Its closure is that
        dependency's and it adds no package, so the dependency alone states
        what is covered.
      * A target whose `DartAnalyzableInfo` merges a dependency its `DartInfo`
        does not (rules_flutter's `_sky_engine`). That edge serves the
        target's own analysis, which reads `DartAnalyzableInfo` and walks it
        directly; it is outside the closure a dependent merges.

    The edges left out still hand on their embedder SDK summaries, which is
    how a dependent resolves `dart:ui`. A dependency left out is identified
    by label, as `closure_facts` records them, so the cost is the direct
    edges. Providers compare by value, and their depsets by identity, so
    only a `DartInfo` returned unchanged counts as forwarded.

    Args:
      target: The target under the aspect; it provides `DartInfo`.
      deps: The targets `closure_attrs` returns.

    Returns:
      `struct(deps, forwarded)`: `deps` the dependencies whose summaries,
      packages and files describe the closure, and `forwarded` the dependency
      whose `DartInfo` the target returns, or None.
    """
    info = target[DartInfo]
    for d in deps:
        if DartInfo in d and DartAnalyzerSummaryInfo in d and d[DartInfo] == info:
            return struct(deps = [d], forwarded = d)
    if DartAnalyzableInfo not in target:
        return struct(deps = deps, forwarded = None)
    facts = facts_of(info)
    analyzed = facts_of(target[DartAnalyzableInfo].dart_info)
    if facts == None or analyzed == None:
        return struct(deps = deps, forwarded = None)
    merged = {label: True for label in facts.merged}
    analysis_only = {label: True for label in analyzed.merged if label not in merged}
    if not analysis_only:
        return struct(deps = deps, forwarded = None)
    return struct(deps = [d for d in deps if str(d.label) not in analysis_only], forwarded = None)

def closure_owner_index(info, deps):
    """The owner index of a closure every dependency's summary fully covers, or None.

    When the aspect reached exactly the merged dependencies, every one of
    them is `complete`, and every package name and root in the closure has
    one owner, a dependency's summary can neither cover this target's own
    package nor disagree with a sibling's about one, and every other package
    of the closure is covered. The owners are expanded once, in Java, by
    `owner_index`: one name or root owned twice anywhere below is a fact no
    flag carried from the direct dependencies can rule out.

    Args:
      info: The target's `DartInfo`.
      deps: The targets `closure_attrs` returns.

    Returns:
      `struct(facts, nested)` for the closure, or None.
    """
    if not deps_cover_closure(info, deps):
        return None
    facts = facts_of(info)
    if not owners_unique(facts):
        return None
    return struct(facts = facts, nested = facts.nested_roots)

def deps_cover_closure(info, deps):
    """Whether the dependencies' summaries cover every package of their closures.

    True when the aspect reached exactly the dependencies `DartInfo` merged
    and every one of them is `complete`. Then every package of the closure
    but the target's own is covered and no conflict marker is inherited.

    Args:
      info: The target's `DartInfo`.
      deps: The targets `closure_attrs` returns.

    Returns:
      A bool.
    """
    if not aligned_closure(info, deps):
        return False
    for d in deps:
        if DartInfo in d and not summary_complete(d):
            return False
    return True

def files_in_dep_lib(files, closure, own_records, deps):
    """Whether a file may lie in the `lib/` of a package a dependency's summary covers.

    For a closure `closure_owner_index` accepted, the covered packages are
    the closure's packages other than the target's own, and the empty key's
    `lib/` when a dependency covers it. External roots are never covered
    prefixes, as in `dart_analyze`. A file under one of the target's own
    roots is in no covered `lib/` when no root of the closure sits in another
    package's `lib/`: no other package can own a `lib/` prefix of it then.
    Any other file under a `lib/` directory is looked up in the owner index,
    which costs one expansion of the owners.

    Args:
      files: Candidate `File`s; only `.dart` files and directories count.
      closure: The struct `closure_owner_index` returns.
      own_records: The target's own `DartPackageInfo` records.
      deps: The targets `closure_attrs` returns.

    Returns:
      A bool.
    """
    empty = any([summary_empty_key(d) for d in deps if DartAnalyzerSummaryInfo in d])
    own_roots = {r.lib_root: True for r in own_records}
    candidates = []
    for f in files:
        if f.extension != "dart" and not f.is_directory:
            continue
        if empty and f.short_path.startswith("lib/"):
            return True
        roots = [r for r in lib_roots_of(f.short_path) if not r.startswith("../")]
        if not roots:
            continue
        if not closure.nested and roots[0] in own_roots:
            continue
        candidates.extend(roots)
    if not candidates:
        return False
    index = owner_index(closure.facts).index
    for root in candidates:
        if root in own_roots:
            continue
        if root_key(root) in index:
            return True
    return False

def package_key(info):
    """Returns the key that identifies a package record: its name and root.

    Args:
      info: A `DartInfo`, or a `DartPackageInfo` record.

    Returns:
      A string that identifies the package. `dart_analyze` matches a closure's
      packages against the keys its dependencies cover.
    """
    return "%s|%s" % (info.package_name, info.lib_root)

def sdk_root_path(dart_sdk_info):
    """Returns the exec-root path of the SDK root that holds `dart`'s `bin/`.

    Args:
      dart_sdk_info: The `DartSdkInfo` of the exec tools toolchain.

    Returns:
      The SDK's root directory, as an exec-root-relative path.
    """
    return dart_sdk_info.dart.path.rsplit("/", 2)[0]

def _analyzer_sdk_summary_impl(ctx):
    dart_sdk_info = ctx.toolchains[_TOOLCHAIN].dart_sdk_info
    launch = aot_tool_launch(ctx, "_tool", dart_sdk_info, dart_sdk_info.analyze_files)
    summary = ctx.actions.declare_file(ctx.label.name + ".sum")
    args = ctx.actions.args()
    args.add("sdk")
    args.add("--sdk", sdk_root_path(dart_sdk_info))
    args.add("--out", summary)
    ctx.actions.run(
        executable = launch.executable,
        arguments = launch.prefix + [args],
        inputs = depset(
            direct = launch.inputs,
            transitive = [dart_sdk_info.analyze_files, dart_sdk_info.runtime_files],
        ),
        tools = depset(
            direct = launch.inputs,
            transitive = [dart_sdk_info.runtime_files],
        ),
        outputs = [summary],
        mnemonic = "DartAnalyzerSdkSummary",
        progress_message = "Summarizing the Dart SDK for analysis",
        env = writable_home_env(dart_sdk_info.dart, summary),
        toolchain = _TOOLCHAIN,
    )
    return [DefaultInfo(files = depset([summary]))]

analyzer_sdk_summary = rule(
    implementation = _analyzer_sdk_summary_impl,
    attrs = {
        "_tool": attr.label(
            doc = "Executable summarizing the SDK's own libraries into the summary every summary-mode action reads. Defaults to `//dart/private/tools:analyzer_summary`.",
            default = "//dart/private/tools:analyzer_summary",
            executable = True,
            cfg = "exec",
        ),
    },
    toolchains = [_TOOLCHAIN],
    doc = """The summary of the SDK's own libraries, which every summary-mode action reads.

A dependency's summary refers to the SDK libraries it uses, and those are not in
any package's summary, so a summary-mode action needs this one as well. Built
once per SDK; `dart/private/BUILD.bazel` declares the instance the aspects use.
""",
)

def closure_attrs(ctx):
    """Returns the targets a rule's closure is built from: `deps`, `library`, and `_sky_engine`.

    The aspect propagates along the same three attributes, so every target here
    carries the provider, unless it is not a Dart target at all.

    Args:
      ctx: The rule or aspect context.

    Returns:
      A list of `Target`s.
    """
    targets = list(getattr(ctx.rule.attr, "deps", []))
    library = getattr(ctx.rule.attr, "library", None)
    if library != None:
        targets.append(library)
    sky_engine = getattr(ctx.rule.attr, "_sky_engine", None)
    if sky_engine != None:
        targets.append(sky_engine)
    return targets

def _own_record_for(own_records, short_path):
    """Returns the first owned record whose `lib/` contains `short_path`, or None.

    A one-package library matches its one record; a merged multi-package
    library matches the member package the file belongs to.

    Args:
      own_records: The target's own `DartPackageInfo` records, in order.
      short_path: The `File.short_path` of the source to place in a package.

    Returns:
      The matching record, or None.
    """
    for record in own_records:
        prefix = (record.lib_root + "/lib/") if record.lib_root else "lib/"
        if short_path.startswith(prefix):
            return record
    return None

def _own_sources(info, files):
    """Returns the `.dart` files of `files` that are `info`'s package's `lib/` files.

    Args:
      info: The target's `DartInfo`.
      files: Candidate `File`s, typically the target's `DefaultInfo` files.

    Returns:
      The package's library files, in the order given.
    """
    records = owned_package_records(info)
    if not records:
        return []
    return [
        f
        for f in files
        if f.extension == "dart" and _own_record_for(records, f.short_path) != None
    ]

def own_lib_sources(info, files):
    """Returns the `.dart` files among `files` that are in a package's `lib/`.

    Public form of `_own_sources`, for the `dart_analyze` aspect: a target whose
    own package is covered by a dependency conflicts with it only when it stages
    `lib/` files of its own. When `info` names its own package, checks that
    package's `lib/`; when `info` has no package of its own (an executable
    without `package_name`), checks the in-repo packages in its closure. A test
    or executable under `test/` or `bin/` stages none, and resolves its imports
    from the dependency's summary.

    Args:
      info: The target's `DartInfo`, or the closure of an executable.
      files: The target's own files.

    Returns:
      A list of the `lib/` library files.
    """
    if info.package_name:
        return _own_sources(info, files)
    facts = facts_of(info)
    if facts != None and not any([lib_roots_of(f.short_path) for f in files if f.extension == "dart"]):
        # No file lies under any `lib/` directory at all.
        return []
    owners = owner_index(facts) if facts != None else None
    if owners != None and owners.unique:
        # The same answer from the owner index: a file is in a package's
        # `lib/` exactly when one of its `lib/` prefixes is a named in-repo
        # closure package's root. Only a target owning no single package
        # comes here (an executable, a merged library), and the index is
        # expanded once, in Java.
        index = owners.index
        out = []
        for f in files:
            if f.extension != "dart":
                continue
            for root in lib_roots_of(f.short_path):
                owner = index.get(root_key(root))
                if owner != None and owner_fields(owner).package_name and not root.startswith("../"):
                    out.append(f)
                    break
        return out
    prefixes = [
        (pkg.lib_root + "/lib/") if pkg.lib_root else "lib/"
        for pkg in info.transitive_packages.to_list()
        if pkg.package_name and not pkg.lib_root.startswith("../")
    ]
    if not prefixes:
        return []
    return [
        f
        for f in files
        if f.extension == "dart" and any([f.short_path.startswith(p) for p in prefixes])
    ]

def _has_own_sources(files):
    """Returns whether `files` hold Dart sources, or a directory of them (`srcs_dir`).

    Args:
      files: The target's `DefaultInfo` files.

    Returns:
      True when a `.dart` file or a directory is among them.
    """
    return any([f.is_directory or f.extension == "dart" for f in files])

def _package_uri(info, f):
    """Returns the `package:` URI of library `f` of the target's own package(s)."""
    for record in owned_package_records(info):
        prefix = (record.lib_root + "/lib/") if record.lib_root else "lib/"
        if f.short_path.startswith(prefix):
            return "package:%s/%s" % (record.package_name, f.short_path[len(prefix):])
    fail("summary source `%s` is in none of the target's packages." % f.short_path)

def _empty_summary_info():
    """The empty summary provider for targets that build no summary."""
    return DartAnalyzerSummaryInfo(
        summary = None,
        digest = None,
        transitive_summaries = depset(),
        packaged_summaries = depset(),
        embedder_sdk_summaries = depset(),
        packages = depset(),
        own_files = depset(),
        complete = False,
        empty_key = False,
        deps_complete = None,
    )

def _summary_closure_sets(deps, walked):
    """Returns (dependencies, inherited_embedder_sdks, packaged) from the closure.

    Args:
      deps: The dependencies `summary_closure_deps` keeps.
      walked: Every target `closure_attrs` returns. The embedder SDK summaries
        come from all of them, an analysis-only `_sky_engine` among them.

    Returns:
      The tuple of depsets.
    """
    dependencies = depset(transitive = [
        d[DartAnalyzerSummaryInfo].transitive_summaries
        for d in deps
        if DartAnalyzerSummaryInfo in d
    ])
    inherited_embedder_sdks = depset(transitive = [
        d[DartAnalyzerSummaryInfo].embedder_sdk_summaries
        for d in walked
        if DartAnalyzerSummaryInfo in d
    ])
    packaged = depset(
        transitive = [d[DartAnalyzerSummaryInfo].packaged_summaries for d in deps if DartAnalyzerSummaryInfo in d],
    )
    return dependencies, inherited_embedder_sdks, packaged

def _summary_key_by_path(own_records, srcs):
    """Maps each own source path to its member package's key."""
    own_key_by_path = {}
    for f in srcs:
        record = _own_record_for(own_records, f.short_path)
        if record != None:
            own_key_by_path[f.short_path] = package_key(record)
    return own_key_by_path

def _build_embedder_sdk_summary(ctx, info, files, embedder_yaml):
    """Builds the embedder SDK summary action for `sky_engine`.

    Args:
      ctx: The aspect context.
      info: The target's `DartInfo`.
      files: The target's `DefaultInfo` files.
      embedder_yaml: The own `_embedder.yaml` `File`.

    Returns:
      The declared embedder SDK summary `File`.
    """
    dart_sdk_info = ctx.toolchains[_TOOLCHAIN].dart_sdk_info
    launch = aot_tool_launch(ctx, "_tool", dart_sdk_info, dart_sdk_info.analyze_files)
    embedder_sdk = ctx.actions.declare_file(ctx.label.name + ".embedder_sdk.sum")
    args = ctx.actions.args()
    args.add("sdk")
    args.add("--sdk", sdk_root_path(dart_sdk_info))
    args.add("--embedder-yaml", embedder_yaml)
    args.add("--out", embedder_sdk)
    ctx.actions.run(
        executable = launch.executable,
        arguments = launch.prefix + [args],
        inputs = depset(
            direct = launch.inputs + files,
            transitive = [
                dart_sdk_info.analyze_files,
                dart_sdk_info.runtime_files,
                info.transitive_srcs,
                info.transitive_resources,
            ],
        ),
        tools = depset(
            direct = launch.inputs,
            transitive = [dart_sdk_info.runtime_files],
        ),
        outputs = [embedder_sdk],
        mnemonic = "DartAnalyzerSdkSummary",
        progress_message = "Summarizing Dart embedder SDK %{label}",
        env = writable_home_env(dart_sdk_info.dart, embedder_sdk),
        toolchain = _TOOLCHAIN,
    )
    return embedder_sdk

def _summary_embedder_info(ctx, info, deps, files, sums, own, state):
    """Builds embedder info for `sky_engine` with summaries enabled.

    Args:
      ctx: The aspect context.
      info: The target's `DartInfo`.
      deps: The closure targets.
      files: The target's `DefaultInfo` files.
      sums: `struct(dependencies, packaged, inherited_embedder_sdks,
        embedder_yaml)`: the closure summary sets and the own embedder yaml.
      own: `struct(own_files, own_keys)`: the own-files depset and own package
        keys.
      state: The `_summary_state` the provider carries.

    Returns:
      A `DartAnalyzerSummaryInfo` with no summary of its own whose `embedder_sdk_summaries`
      holds the new embedder SDK summary.
    """
    embedder_sdk = _build_embedder_sdk_summary(ctx, info, files, sums.embedder_yaml)
    return DartAnalyzerSummaryInfo(
        summary = None,
        digest = None,
        transitive_summaries = sums.dependencies,
        packaged_summaries = sums.packaged,
        embedder_sdk_summaries = depset([embedder_sdk], transitive = [sums.inherited_embedder_sdks]),
        packages = depset(own.own_keys, transitive = _dep_summary_packages(deps)),
        own_files = own.own_files,
        complete = state.complete,
        empty_key = state.empty_key,
        deps_complete = state.deps_complete,
    )

def _summary_disabled_info(ctx, info, files, embedder_yaml, inherited_embedder_sdks):
    """Builds summary info when analyzer summaries are disabled.

    Zero per-package summaries are produced. Embedder SDK summaries (such as
    for `sky_engine`) are still built and propagated across dependencies so
    Flutter targets can be analyzed via `analyzer_summary` in source mode.

    Args:
      ctx: The aspect context.
      info: The target's `DartInfo`.
      files: The target's `DefaultInfo` files.
      embedder_yaml: The own `_embedder.yaml` `File`, or None.
      inherited_embedder_sdks: Transitive embedder SDK summaries from deps.

    Returns:
      A `DartAnalyzerSummaryInfo` with zero package summaries and propagated embedder SDK summaries.
    """
    own_embedder_sdk = [_build_embedder_sdk_summary(ctx, info, files, embedder_yaml)] if embedder_yaml != None else []
    return DartAnalyzerSummaryInfo(
        summary = None,
        digest = None,
        transitive_summaries = depset(),
        packaged_summaries = depset(),
        embedder_sdk_summaries = depset(own_embedder_sdk, transitive = [inherited_embedder_sdks]),
        packages = depset(),
        own_files = depset(),
        complete = False,
        empty_key = False,
        deps_complete = None,
    )

def _summary_inherited_keys(deps):
    """Every package key the closure's summaries cover."""
    return {
        k: True
        for d in deps
        if DartAnalyzerSummaryInfo in d
        for k in d[DartAnalyzerSummaryInfo].packages.to_list()
    }

def _summary_dep_file_map(dep):
    """Groups one dependency's own files by package key."""
    d_by_pkg = {}
    for entry in dep[DartAnalyzerSummaryInfo].own_files.to_list():
        pkg_k, _, _ = entry.rpartition("|")
        if pkg_k:
            d_by_pkg.setdefault(pkg_k, {})[entry] = True
    return d_by_pkg

def _summary_sibling_conflicts(deps):
    """Conflict markers for packages two dependencies define differently."""
    sibling_conflicts = []
    seen_pkg_files = {}
    for d in deps:
        if DartAnalyzerSummaryInfo not in d:
            continue
        for pkg_k, file_map in _summary_dep_file_map(d).items():
            if pkg_k in seen_pkg_files:
                if seen_pkg_files[pkg_k] != file_map and (CONFLICT_PREFIX + pkg_k) not in sibling_conflicts:
                    sibling_conflicts.append(CONFLICT_PREFIX + pkg_k)
            else:
                seen_pkg_files[pkg_k] = file_map
    return sibling_conflicts

def _summary_split_state(deps, srcs, own_keys, lib_keys, inherited, add_libraries):
    """Returns (split, redundant) for a target whose package a dependency covers.

    With `add_libraries`, a target whose own `lib/` files are all new to the
    package is not `split`: it is summarized from its own files, with its
    dependencies' summaries beside them, as `dart_analyze` does in summary
    mode. A `part` listed apart from its library looks the same in Starlark,
    which is why this is opt-in (`//dart:analyzer_split_summaries`).
    """
    split = False
    redundant = False
    if srcs and any([k in inherited for k in own_keys]):
        # A dependency covers one of this target's packages. Whether this
        # target adds to it depends on its own `lib/` files: one that no
        # dependency defines makes the package split (a `part` in this target,
        # or a file listed by two targets). When every one is defined already,
        # the target re-lists its dependency's library (a `dart_test_package`
        # over its `test_library`, say) and adds nothing.
        defined = {k: True for k in depset(transitive = _dep_summary_own_files(deps)).to_list()}
        new = [k for k in lib_keys if k not in defined]
        split = bool(new) and (not add_libraries or len(new) != len(lib_keys))
        redundant = not new
    return split, redundant

def _summary_stage_own(info, own_records, srcs, stage_root):
    """Places the package's own libraries under `stage_root`.

    Nothing is declared here: the summarize action links each path to its
    source when it runs (see `_summary_run_action`).

    Args:
      info: The target's `DartInfo`, for its package name and `lib_root`.
      own_records: The target's own `DartPackageInfo` records, one per package
        it owns.
      srcs: The target's own `.dart` files.
      stage_root: The exec path of the directory the libraries are laid out
        under.

    Returns:
      `(staged, own_root, own_staged_roots, stage_root, prefix)`: `staged` the
      exec path each of `srcs` is laid out at.
    """
    staged = []
    own_staged_roots = {}
    prefix = ""
    if len(own_records) == 1:
        prefix = (info.lib_root + "/lib/") if info.lib_root else "lib/"
        for f in srcs:
            staged.append(stage_root + "/lib/" + f.short_path[len(prefix):])
        return staged, stage_root, own_staged_roots, stage_root, prefix
    for f in srcs:
        record = _own_record_for(own_records, f.short_path)
        member_prefix = (record.lib_root + "/lib/") if record.lib_root else "lib/"
        member_root = stage_root + "/_own/" + mangle_package_dir(record.package_name)
        own_staged_roots[record.package_name] = member_root
        staged.append(member_root + "/lib/" + f.short_path[len(member_prefix):])
    return staged, stage_root, own_staged_roots, stage_root, prefix

def _summary_dep_roots(info, all_pkgs, own_records, own_root, own_staged_roots, stage_root, inherited):
    """Computes summary roots for covered deps. Returns (roots, uncovered_pkgs, conflicted_names)."""
    if len(own_records) == 1:
        roots = {info.package_name: own_root}
    else:
        roots = dict(own_staged_roots)
    own_names = {record.package_name: True for record in own_records}
    uncovered_pkgs = {}
    conflicted_names = {}
    for pkg in all_pkgs:
        if pkg.package_name in own_names:
            continue
        pkey = package_key(pkg)
        if pkey in inherited and (CONFLICT_PREFIX + pkey) not in inherited:
            roots[pkg.package_name] = stage_root + "/_deps/" + mangle_package_dir(pkg.package_name)
        else:
            uncovered_pkgs[pkg.package_name] = pkg
            if (CONFLICT_PREFIX + pkey) in inherited:
                conflicted_names[pkg.package_name] = True
    return roots, uncovered_pkgs, conflicted_names

def _summary_stage_uncovered_pkg(pkg, stage):
    """Places one uncovered dependency package. Mutates the stage's lists and roots.

    Nothing is declared here: the summarize action links each path to its
    file when it runs.

    Args:
      pkg: `struct(pkg_name, pkg, pfiles)`: the uncovered package's name,
        record, and files to stage.
      stage: `struct(stage_root, roots, uncovered_inputs, uncovered_staged,
        uncovered_dirs)` built once by `_summary_stage_uncovered`; its dict
        and lists are mutated in place. `uncovered_staged` holds
        `(path, File)` pairs, `uncovered_dirs` the same for a package that is
        one directory.
    """
    dep_mangled = mangle_package_dir(pkg.pkg_name)
    stage.roots[pkg.pkg_name] = stage.stage_root + "/_deps/" + dep_mangled
    if not pkg.pfiles:
        return
    if len(pkg.pfiles) == 1 and pkg.pfiles[0].is_directory:
        stage.uncovered_dirs.append((stage.stage_root + "/_deps/" + dep_mangled, pkg.pfiles[0]))
        stage.uncovered_inputs.extend(pkg.pfiles)
        return
    dep_prefix = (pkg.pkg.lib_root + "/lib/") if pkg.pkg.lib_root else "lib/"
    for f in pkg.pfiles:
        if f.is_directory or not f.short_path.startswith(dep_prefix):
            continue
        rel = f.short_path[len(dep_prefix):]
        stage.uncovered_staged.append((stage.stage_root + "/_deps/" + dep_mangled + "/lib/" + rel, f))
    stage.uncovered_inputs.extend(pkg.pfiles)

def _summary_stage_uncovered(info, own_records, uncovered_pkgs, prefix, stage_root, roots):
    """Places uncovered dependency files. Returns (uncovered_inputs, uncovered_staged, uncovered_dirs)."""
    uncovered_inputs = []
    uncovered_staged = []
    uncovered_dirs = []
    if not uncovered_pkgs:
        return uncovered_inputs, uncovered_staged, uncovered_dirs
    if len(own_records) == 1:
        others = [f for f in info.transitive_srcs.to_list() if not f.short_path.startswith(prefix)]
    else:
        others = [f for f in info.transitive_srcs.to_list() if _own_record_for(own_records, f.short_path) == None]
    pkg_index = package_index(info.transitive_packages.to_list())
    by_pkg = {}
    for f in others:
        owner = package_for_index(f.short_path, pkg_index)
        if owner != None and owner in uncovered_pkgs:
            by_pkg.setdefault(owner, []).append(f)
    for pkg_name, pkg in uncovered_pkgs.items():
        _summary_stage_uncovered_pkg(
            struct(pkg_name = pkg_name, pkg = pkg, pfiles = by_pkg.get(pkg_name, [])),
            struct(
                stage_root = stage_root,
                roots = roots,
                uncovered_inputs = uncovered_inputs,
                uncovered_staged = uncovered_staged,
                uncovered_dirs = uncovered_dirs,
            ),
        )
    return uncovered_inputs, uncovered_staged, uncovered_dirs

def _package_record_arg(pkg):
    return "%s\t%s\t%s" % (pkg.package_name, pkg.lib_root, getattr(pkg, "language_version", "") or "")

def _summary_run_action(ctx, info, own_records, action, closure):
    """Runs `summarize`, which lays out its sources and package config itself.

    Args:
      ctx: The aspect context.
      info: The target's `DartInfo`.
      own_records: The target's own `DartPackageInfo` records, in order.
      action: `struct(srcs, staged, uncovered_inputs, uncovered_staged,
        uncovered_dirs, name, stage)`: the action's sources, the paths they are
        laid out at, and the directory it lays them out in.
      closure: `struct(roots, packaged, dependencies, conflicted_names,
        inherited_embedder_sdks, embedder_sdk_summary, packages, own_files,
        stage_root, own_roots)`: the closure-wide summary inputs, built once by
        `_dart_analyzer_summary_impl`.

    Returns:
      A `DartAnalyzerSummaryInfo` carrying the new summary and the closure's summaries.
    """
    summary_inputs = closure.dependencies
    if closure.conflicted_names:
        packaged = closure.packaged.to_list()
        summary_inputs = depset([s for (pname, s) in packaged if pname not in closure.conflicted_names])

    dart_sdk_info = ctx.toolchains[_TOOLCHAIN].dart_sdk_info
    launch = aot_tool_launch(ctx, "_tool", dart_sdk_info, dart_sdk_info.analyze_files)
    sdk_summary = closure.embedder_sdk_summary or ctx.file._sdk_summary
    summary = ctx.actions.declare_file(action.name + ".sum")

    # Per-library digests of the summary's public API, written by the same action.
    digest = ctx.actions.declare_file(action.name + ".summary.digest")

    # The dependency summaries this action did not need: it lists every `--summary` input none of
    # whose libraries the analyzer read, so Bazel reruns the action only when a summary it did
    # resolve against changes (an API edit of a library the package does not use leaves it alone).
    unused_inputs = ctx.actions.declare_file(action.name + ".summary.unused_inputs")
    args = ctx.actions.args()
    args.use_param_file("@%s", use_always = True)
    args.set_param_file_format("multiline")
    args.add("summarize")
    args.add("--sdk", sdk_root_path(dart_sdk_info))
    args.add("--stage-dir", action.stage.path)
    args.add("--summary-root", closure.stage_root)
    args.add("--packages", "%s/%s.package_config.json" % (action.stage.path, action.name))
    args.add("--out", summary)
    args.add("--digest-out", digest)
    args.add("--unused-inputs-out", unused_inputs)
    args.add("--sdk-summary", sdk_summary)
    for f, link in zip(action.srcs, action.staged):
        args.add("--source", link)
        args.add("--stage-from", f)
        args.add("--uri", _package_uri(info, f))
    for link, f in action.uncovered_staged:
        args.add("--dep-source", link)
        args.add("--dep-from", f)
    for link, f in action.uncovered_dirs:
        args.add("--dep-dir", link)

        # A directory: the tool links it whole, so pass its path, not its contents.
        args.add("--dep-dir-from", f.path)
    for own_name, own_root in closure.own_roots:
        args.add("--own-root", "%s\t%s" % (own_name, own_root))
    args.add_all(info.transitive_packages, map_each = _package_record_arg, before_each = "--package-record")
    args.add_all(summary_inputs, before_each = "--summary")
    ctx.actions.run(
        executable = launch.executable,
        arguments = launch.prefix + [args],
        inputs = depset(
            direct = launch.inputs + [sdk_summary] +
                     action.srcs + action.uncovered_inputs,
            transitive = [dart_sdk_info.analyze_files, dart_sdk_info.runtime_files, summary_inputs],
        ),
        tools = depset(
            direct = launch.inputs,
            transitive = [dart_sdk_info.runtime_files],
        ),
        outputs = [summary, digest, unused_inputs, action.stage],
        unused_inputs_list = unused_inputs,
        mnemonic = analysis_mnemonic("DartAnalyzerSummary", len(action.srcs)),
        progress_message = "Summarizing Dart library %{label}",
        env = writable_home_env(dart_sdk_info.dart, summary),
        # Singleplex: the analyzer worker serves one request at a time, keeps process-wide
        # state (registered lint rules, context-collection counters) and splits its summary
        # cache budget across the singleplex pool, so it cannot answer concurrent requests.
        execution_requirements = {
            "supports-workers": "1",
            "requires-worker-protocol": "proto",
        },
        toolchain = _TOOLCHAIN,
    )
    return DartAnalyzerSummaryInfo(
        summary = summary,
        digest = digest,
        transitive_summaries = depset([summary], transitive = [closure.dependencies]),
        packaged_summaries = depset(
            [(record.package_name, summary) for record in own_records] or [(info.package_name, summary)],
            transitive = [closure.packaged],
        ),
        embedder_sdk_summaries = closure.inherited_embedder_sdks,
        packages = closure.packages,
        own_files = closure.own_files,
        complete = closure.state.complete,
        empty_key = closure.state.empty_key,
        deps_complete = closure.state.deps_complete,
    )

def _summary_uncovered_info(dependencies, packaged, inherited_embedder_sdks, packages, own_files, state):
    """Returns the summary provider for a target that builds no summary of its own."""
    return DartAnalyzerSummaryInfo(
        summary = None,
        digest = None,
        transitive_summaries = dependencies,
        packaged_summaries = packaged,
        embedder_sdk_summaries = inherited_embedder_sdks,
        packages = packages,
        own_files = own_files,
        complete = state.complete,
        empty_key = state.empty_key,
        deps_complete = state.deps_complete,
    )

def _dep_summary_own_files(deps):
    """The `own_files` depsets of the dependencies that carry a `DartAnalyzerSummaryInfo`."""
    return [d[DartAnalyzerSummaryInfo].own_files for d in deps if DartAnalyzerSummaryInfo in d]

def _dep_summary_packages(deps):
    """The `packages` depsets of the dependencies that carry a `DartAnalyzerSummaryInfo`."""
    return [d[DartAnalyzerSummaryInfo].packages for d in deps if DartAnalyzerSummaryInfo in d]

def _summary_own_names(own_keys, embedder, split, sibling_conflicts, redundant, covered):
    """The package names this target contributes to `DartAnalyzerSummaryInfo.packages`.

    Args:
      own_keys: The target's own package keys.
      embedder: Whether the closure holds an embedder SDK with no backing summary.
      split: Whether a dependency covers one of the target's packages and it adds files.
      sibling_conflicts: The conflict names inherited from sibling targets.
      redundant: Whether the target only re-lists a dependency's library.
      covered: Whether the target has sources, or has none and so nothing to cover.

    Returns:
      The package keys the target covers, or their conflict-prefixed forms when `split`,
      followed by `sibling_conflicts`.
    """
    own = []
    if not embedder and not split and not sibling_conflicts and not redundant and covered:
        own = list(own_keys)
    if split:
        own = [CONFLICT_PREFIX + k for k in own_keys]
    return own + sibling_conflicts

def _summary_stage_all(info, own_records, srcs, target):
    """Places the target's own libraries and its uncovered dependency packages.

    Args:
      info: The target's `DartInfo`.
      own_records: The target's owned package records.
      srcs: The target's own sources.
      target: A struct with the `stage_root`, the `inherited` keys, and
        `covered`: True when `closure_owner_index` showed that every package
        of the closure but the target's own is covered and none conflicts,
        so the closure is not walked.

    Returns:
      A struct with `staged`, `roots`, `own_roots`, `conflicted_names`,
      `uncovered_inputs`, `uncovered_staged` and `uncovered_dirs`.
    """

    # Always stage the package's own libraries under `.summary_root` so
    # `package_config.json` never points at the real source tree where
    # undeclared files might exist on disk. A merged library stages each
    # member under its own directory: two members may ship the same
    # `lib/`-relative path, and one shared `lib/` could hold only one of them.
    own_staging = _summary_stage_own(info, own_records, srcs, target.stage_root)
    staged, own_root, own_staged_roots, stage_root, prefix = own_staging

    if target.covered:
        # Nothing is uncovered, so the roots the action reads are the own ones.
        roots = {info.package_name: own_root} if len(own_records) == 1 else dict(own_staged_roots)
        own_names = [r.package_name for r in own_records] if len(own_records) != 1 else [info.package_name]
        return struct(
            staged = staged,
            roots = roots,
            own_roots = [(n, roots.get(n, "")) for n in own_names],
            conflicted_names = {},
            uncovered_inputs = [],
            uncovered_staged = [],
            uncovered_dirs = [],
        )

    # Covered dependency packages come from their `.sum` files, so their `rootUri`
    # must not point at undeclared real execroot directories where unsandboxed
    # workers could probe `pubspec.yaml` or `.dart` files. Uncovered dependency
    # packages (e.g. `srcs_dir` or split packages) have no summary, so their
    # declared files are staged under `.summary_root/_deps/` as well.
    all_pkgs = info.transitive_packages.to_list()
    roots, uncovered_pkgs, conflicted_names = _summary_dep_roots(
        info,
        all_pkgs,
        own_records,
        own_root,
        own_staged_roots,
        stage_root,
        target.inherited,
    )
    uncovered_inputs, uncovered_staged, uncovered_dirs = _summary_stage_uncovered(
        info,
        own_records,
        uncovered_pkgs,
        prefix,
        stage_root,
        roots,
    )

    # The roots the package config gives the target's own packages; an own
    # package with no staged library has none (see `_package_record_arg`).
    own_names = [r.package_name for r in own_records] if len(own_records) != 1 else [info.package_name]
    own_roots = [(n, roots.get(n, "")) for n in own_names]
    return struct(
        staged = staged,
        roots = roots,
        own_roots = own_roots,
        conflicted_names = conflicted_names,
        uncovered_inputs = uncovered_inputs,
        uncovered_staged = uncovered_staged,
        uncovered_dirs = uncovered_dirs,
    )

def _summary_forwarded_info(forwarded, inherited_embedder_sdks):
    """The summary provider of a target that returns `forwarded`'s `DartInfo` as its own.

    It has the closure of `forwarded` and no package of its own, so it covers
    what `forwarded` covers and builds no summary. `deps_complete` describes
    a target's own files against its dependencies' summaries, and here a
    dependency covers the target's own package, so it is never set.

    Args:
      forwarded: The dependency whose `DartInfo` the target returns.
      inherited_embedder_sdks: The embedder SDK summaries of every walked edge.

    Returns:
      A `DartAnalyzerSummaryInfo`.
    """
    dep = forwarded[DartAnalyzerSummaryInfo]
    return DartAnalyzerSummaryInfo(
        summary = None,
        digest = None,
        transitive_summaries = dep.transitive_summaries,
        packaged_summaries = dep.packaged_summaries,
        embedder_sdk_summaries = inherited_embedder_sdks,
        packages = dep.packages,
        own_files = dep.own_files,
        complete = summary_complete(forwarded),
        empty_key = summary_empty_key(forwarded),
        deps_complete = None,
    )

def _dart_analyzer_summary_impl(target, ctx):
    if DartInfo not in target:
        return []
    walked = closure_attrs(ctx)

    # The dependencies whose summaries describe this target's `DartInfo`
    # closure. Every summary, package and file below comes from them; an
    # analysis-only edge adds its embedder SDK summaries alone.
    closure = summary_closure_deps(target, walked)
    deps = closure.deps
    dependencies, inherited_embedder_sdks, packaged = _summary_closure_sets(deps, walked)
    info = target[DartInfo]
    sdk_version = ctx.toolchains[_TOOLCHAIN].dart_sdk_info.version
    if not analyzer_summaries_supported(sdk_version):
        return [_empty_summary_info()]
    if not ctx.attr._enabled[BuildSettingInfo].value:
        files = target[DefaultInfo].files.to_list()
        embedder_yaml = _own_embedder_yaml(info, files)
        return [_summary_disabled_info(ctx, info, files, embedder_yaml, inherited_embedder_sdks)]
    if closure.forwarded != None:
        return [_summary_forwarded_info(closure.forwarded, inherited_embedder_sdks)]

    # A target's own package is covered only by a summary that covers it. A
    # target with sources of its own gets one below, or, for an opaque `srcs_dir`
    # directory, gets none, so its package stays uncovered and a dependent is
    # analyzed from source. A target with no sources of its own (a façade of
    # `deps`) has nothing to cover, so its package is covered. `sky_engine` with
    # `lib/_embedder.yaml` builds an embedder SDK summary that covers `sky_engine`
    # and gives its dependents `dart:ui`; a closure with an unbacked embedder gets
    # no summary of its own, and its package stays uncovered.
    files = target[DefaultInfo].files.to_list()
    srcs = _own_sources(info, files)

    # One key per owned package: a merged multi-package target summarizes all
    # of its members' files in this one summary. A target owning no package
    # keeps the empty package's key, as before.
    own_records = owned_package_records(info)
    own_keys = [package_key(record) for record in own_records] or [package_key(info)]
    own_key_by_path = _summary_key_by_path(own_records, srcs)
    lib_keys = [own_key_by_path.get(f.short_path, own_keys[0]) + "|" + f.short_path for f in srcs]
    own_files = depset(lib_keys, transitive = _dep_summary_own_files(deps))

    # When every dependency's summary covers its whole closure and no package
    # name or root has two owners, nothing below can conflict with this
    # target, so the walks of the slow path are skipped (`closure_owner_index`).
    owners = closure_owner_index(info, deps)
    empty_dep = any([summary_empty_key(d) for d in deps if DartAnalyzerSummaryInfo in d])
    deps_complete = None
    if owners != None:
        deps_complete = struct(own_in_dep_lib = files_in_dep_lib(files, owners, owned_package_records(info), deps))

    embedder_yaml = _own_embedder_yaml(info, files)
    if embedder_yaml != None:
        return [_summary_embedder_info(
            ctx,
            info,
            deps,
            files,
            struct(
                dependencies = dependencies,
                packaged = packaged,
                inherited_embedder_sdks = inherited_embedder_sdks,
                embedder_yaml = embedder_yaml,
            ),
            struct(own_files = own_files, own_keys = own_keys),
            _summary_state(
                complete = owners != None,
                empty_key = empty_dep or "|" in own_keys,
                deps_complete = deps_complete,
            ),
        )]

    # Bounded by the embedders in the closure, not its size: the depset holds
    # one summary per `sky_engine`, and every dependency hands on the same one.
    embedder_sdk_list = inherited_embedder_sdks.to_list()
    embedder_sdk_summary = embedder_sdk_list[0] if len(embedder_sdk_list) == 1 else None
    embedder = unbacked_embedder_in_closure(info, embedder_sdk_summary)

    # A package split across targets: a dependency covers this target's own
    # package too, as `split` does through its wrapper, or a `dart_library` lists
    # a file another one lists. The dependency's summary and the target's own
    # sources define the same libraries, which the analyzer cannot check against
    # each other. This target builds no summary, and its package is marked as
    # conflicting, which every dependent reads as uncovered. Its dependents are
    # then analyzed from source, as they were before the flag existed.
    # A closure `closure_owner_index` accepted has none of this.
    if owners != None:
        inherited = None
        sibling_conflicts = []
        split, redundant = False, False
    else:
        inherited = _summary_inherited_keys(deps)
        sibling_conflicts = _summary_sibling_conflicts(deps)
        split, redundant = _summary_split_state(deps, srcs, own_keys, lib_keys, inherited, ctx.attr._split_summaries[BuildSettingInfo].value)
    covered = bool(srcs) or not _has_own_sources(files)
    own = _summary_own_names(own_keys, embedder, split, sibling_conflicts, redundant, covered)
    packages = depset(own, transitive = _dep_summary_packages(deps))
    state = _summary_state(
        complete = owners != None and (not own_records or own == own_keys),
        empty_key = empty_dep or "|" in own,
        deps_complete = deps_complete,
    )
    if not srcs or embedder or split or sibling_conflicts or redundant:
        return [_summary_uncovered_info(dependencies, packaged, inherited_embedder_sdks, packages, own_files, state)]

    name = ctx.label.name + ".dart_analyzer_summary"

    # Short names: the staged sources sit under `<output base>\execroot\_main\
    # bazel-out\<config>\bin\external\<repo>\`, which is already 140 or more
    # characters on a Windows runner, and a staged path past 260 is read with
    # the extended-length spelling or not at all. The stage and its root named
    # after the target twice cost 63 characters more.
    stage_dir = ctx.actions.declare_directory(ctx.label.name + ".sstg")
    stage_root = "%s/r.summary_root" % stage_dir.path

    plan = struct(stage_root = stage_root, inherited = inherited, covered = owners != None)
    stage = _summary_stage_all(info, own_records, srcs, plan)

    return [_summary_run_action(
        ctx,
        info,
        own_records,
        struct(
            srcs = srcs,
            staged = stage.staged,
            uncovered_inputs = stage.uncovered_inputs,
            uncovered_staged = stage.uncovered_staged,
            uncovered_dirs = stage.uncovered_dirs,
            name = name,
            stage = stage_dir,
        ),
        struct(
            stage_root = stage_root,
            own_roots = stage.own_roots,
            roots = stage.roots,
            packaged = packaged,
            dependencies = dependencies,
            conflicted_names = stage.conflicted_names,
            inherited_embedder_sdks = inherited_embedder_sdks,
            embedder_sdk_summary = embedder_sdk_summary,
            packages = packages,
            own_files = own_files,
            state = state,
        ),
    )]

dart_analyzer_summary = aspect(
    implementation = _dart_analyzer_summary_impl,
    # `deps` is what rules_dart builds a closure from. `library` is where
    # `dart_test_package` names its library, and `_sky_engine` is where
    # rules_flutter's library, plugin, test, and web rules attach Flutter's
    # `sky_engine` embedder package.
    attr_aspects = ["deps", "library", "_sky_engine"],
    attrs = {
        "_enabled": attr.label(
            doc = "Build setting gating the aspect: with summary mode off, targets propagate no summaries. Defaults to `//dart:analyzer_summaries`.",
            default = "//dart:analyzer_summaries",
            providers = [BuildSettingInfo],
        ),
        "_split_summaries": attr.label(
            doc = "Build setting: summarize a target that only adds libraries to a package its dependency covers. Defaults to `//dart:analyzer_split_summaries`.",
            default = "//dart:analyzer_split_summaries",
            providers = [BuildSettingInfo],
        ),
        "_sdk_summary": attr.label(
            doc = "Prebuilt summary of the SDK's own libraries, read alongside each package summary because dependency summaries refer to SDK libraries. Defaults to `//dart/private:analyzer_sdk_summary_input`.",
            default = "//dart/private:analyzer_sdk_summary_input",
            allow_single_file = True,
        ),
        "_tool": attr.label(
            doc = "Executable summarizing a package's libraries for `dart_analyze`'s analyzer-summary mode. Defaults to `//dart/private:analyzer_summary_tool`.",
            default = "//dart/private:analyzer_summary_tool",
            executable = True,
            cfg = "exec",
        ),
    },
    toolchains = [_TOOLCHAIN],
    doc = "Summarizes each Dart package for `dart_analyze`'s analyzer-summary mode; see `//dart/private/dart_analyzer_summary.bzl`.",
)
