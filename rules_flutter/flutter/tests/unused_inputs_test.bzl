"""Tests for the kernel `unused_inputs_list` wiring (`flutter_kernel_module`).

Every Flutter kernel-module compile — the aspect's library modules and the
test, web, and app entry modules — writes the
`unused_inputs_list` rules_dart's `kernel_module` tool derives, so Bazel skips
the compile when only inputs it did not use changed. The fixture
(`flutter/tests/unused_inputs_fixture`) packs every dependency shape the list
must keep into one closure: `:a` adopts `:b`'s `part of` file, re-exports
`:c`, and folds a constant from `:d`.

Each library module also writes the digest of each of its libraries' outline
(`DartKernelInfo.library_digests`), and a dependant reads its direct
dependencies' digests, so its list can name the digest of each library it did
not use: an edit to the outline of a library no dependant uses reruns no
dependant.
"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts", "unittest")
load("//flutter/private:app_entrypoint.bzl", "APP_SCHEME")
load("//flutter/private:flutter_kernel_module.bzl", "FlutterKernelModuleInfo", "closed_dep_outline_inputs", "closed_dep_static_outlines", "flutter_kernel_module_action", "flutter_kernel_module_aspect")
load("//flutter/tests:test_suite.bzl", "small_unittest_suite")

visibility(["//flutter/tests/..."])

def _kernel_actions(env):
    actions = analysistest.target_actions(env)
    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    asserts.true(
        env,
        len(kernel_actions) > 0,
        "expected DartKernel actions, got %s" % [a.mnemonic for a in actions],
    )
    return kernel_actions

def _entry_unused_inputs_test_impl(ctx):
    env = analysistest.begin(ctx)
    for action in _kernel_actions(env):
        basenames = [f.basename for f in action.outputs.to_list()]
        lists = [b for b in basenames if b.endswith(".unused_inputs")]
        asserts.equals(
            env,
            1,
            len(lists),
            "each DartKernel action declares one unused-inputs list, got %s" % basenames,
        )
    entries = [
        a
        for a in _kernel_actions(env)
        if any(["flutter_entry.kmod" in f.basename for f in a.outputs.to_list()])
    ]
    asserts.equals(env, 1, len(entries), "the test compiles one flutter entry module")
    basenames = [f.basename for f in entries[0].outputs.to_list()]
    asserts.true(
        env,
        ctx.attr.target_under_test.label.name + ".flutter_entry.kmod.unused_inputs" in basenames,
        "the entry action declares the unused-inputs list, got %s" % basenames,
    )
    return analysistest.end(env)

_entry_unused_inputs_test = analysistest.make(_entry_unused_inputs_test_impl)

def _fake_file(path):
    short_path = path
    return struct(
        basename = short_path.split("/")[-1],
        is_directory = False,
        is_source = True,
        path = short_path,
        short_path = short_path,
    )

def _record_add_all(added, *a, **kw):
    """Records an `add_all` call; a `before_each` call also leaves a `struct` with its flag and values."""
    added.append(a[0])
    if "before_each" in kw:
        values = a[0].to_list() if type(a[0]) == "depset" else list(a[0])
        added.append(struct(before_each = kw["before_each"], values = values))

def _fake_args(added):
    # Records single-argument adds as strings and `--flag value` adds as
    # pairs, so tests can assert both forwarded flags and multi-root values.
    # `add_all(..., before_each = flag)` also records a `struct(before_each, values)`.
    return struct(
        add = lambda *a, **_kw: added.append(a[0] if len(a) == 1 else a),
        add_all = lambda *a, **kw: _record_add_all(added, *a, **kw),
        set_param_file_format = lambda *a, **_kw: None,
        use_param_file = lambda *a, **_kw: None,
    )

def _compile(added, runs, **kw):
    """Runs `flutter_kernel_module_action` against a fake context, capturing the action."""
    fake_actions = struct(
        declare_file = lambda name, **_kw: _fake_file("bazel-out/bin/fake/" + name),
        symlink = lambda **_kw: None,
        write = lambda **_kw: None,
        args = lambda: _fake_args(added),
        run = lambda **run_kw: runs.append(run_kw),
    )
    fake_ctx = struct(
        label = struct(name = "manual_target", package = "flutter/tests/foo"),
        attr = struct(tags = ["manual"], _kernel_module = None),
        executable = struct(_kernel_module = _fake_file("kernel_module.dill")),
        actions = fake_actions,
    )
    fake_tools = struct(
        dart = _fake_file("dart"),
        dartvm = _fake_file("dartvm"),
        runtime_files = None,
        dartaotruntime = _fake_file("dartaotruntime"),
        module_compiler = _fake_file("module_compiler.aot"),
        platform_dill = _fake_file("platform_strong.dill"),
        libraries_json = _fake_file("libraries.json"),
        version = "3.13.5",
    )
    kwargs = dict(
        koutline = None,
        extra_inputs = None,
        closure_excluded = None,
        droppable = True,
        unused_inputs = False,
        library_digests = None,
        dep_library_digests = (),
        closed_outline = False,
    )
    kwargs.update(kw)
    module = struct(
        sources = [struct(
            uri = "package:unused_a/adopt.dart",
            file = _fake_file("flutter/tests/unused_inputs_fixture/a/lib/adopt.dart"),
        )],
        packages = [],
        dep_kmods = depset(),
        output = _fake_file("manual_target.flutter.kmod"),
        koutline = kwargs["koutline"],
        closed_outline = kwargs["closed_outline"],
        extra_inputs = kwargs["extra_inputs"],
        closure_excluded = kwargs["closure_excluded"],
        library_digests = kwargs["library_digests"],
        dep_library_digests = kwargs["dep_library_digests"],
    )
    options = struct(
        defines = [],
        exclude_non_sources = True,
        droppable = kwargs["droppable"],
        target = "flutter",
        platform_dill = None,
        libraries_json = None,
        libraries_platform = None,
        extra_libraries = [],
        scheme = APP_SCHEME,
        extra_frontend_flags = [],
        unused_inputs = kwargs["unused_inputs"],
    )
    flutter_kernel_module_action(ctx = fake_ctx, tools = fake_tools, module = module, options = options)

def _library_unused_inputs_test_impl(ctx):
    env = unittest.begin(ctx)
    added = []
    runs = []
    _compile(
        added,
        runs,
        koutline = _fake_file("manual_target.flutter.koutline"),
        unused_inputs = True,
    )
    asserts.equals(env, 1, len(runs), "registers one DartKernel action")
    asserts.true(
        env,
        runs[0]["unused_inputs_list"] != None,
        "unused_inputs = True passes unused_inputs_list to the action",
    )
    asserts.equals(
        env,
        "manual_target.flutter.kmod.unused_inputs",
        runs[0]["unused_inputs_list"].basename,
        "the list file sits next to the module output",
    )
    flags = [a for a in added if type(a) == "string"] + [a[0] for a in added if type(a) == "tuple"]
    for flag in ["--unused-inputs-list", "--own-source-file", "--input-source"]:
        asserts.true(
            env,
            flag in flags,
            "unused_inputs = True forwards %s to kernel_module" % flag,
        )
    return unittest.end(env)

def _entry_extra_inputs_test_impl(ctx):
    env = unittest.begin(ctx)
    added = []
    runs = []
    _compile(
        added,
        runs,
        droppable = False,
        extra_inputs = depset([_fake_file("flutter/tests/unused_inputs_fixture/b/lib/other.dart")]),
        unused_inputs = True,
    )
    asserts.equals(env, 1, len(runs), "registers one DartKernel action")
    asserts.true(
        env,
        runs[0]["unused_inputs_list"] != None,
        "an entry compile takes unused_inputs_list",
    )
    return unittest.end(env)

def _declared_sources_test_impl(ctx):
    """The compile is told every source the action gives it, and no other.

    The module compiler reads only the files its request declares
    (`--input-source`), so a source the action takes as an input but does not
    declare would be missing for the compile, and the library that needs it
    would silently be left out of the module. That holds for the module's own
    source and for an extra input. The sources are read where they are: no
    staged copy is an input.
    """
    env = unittest.begin(ctx)
    added = []
    runs = []
    extra = _fake_file("flutter/tests/unused_inputs_fixture/b/lib/other.dart")
    _compile(added, runs, extra_inputs = depset([extra]))
    asserts.equals(env, 1, len(runs), "registers one DartKernel action")
    declared = {a[1].path: True for a in added if type(a) == "tuple" and a[0] == "--input-source"}
    for batch in [a for a in added if type(a) == "struct" and a.before_each == "--input-source"]:
        for f in batch.values:
            declared[f.path] = True
    inputs = [f.path for f in runs[0]["inputs"].to_list()]
    sources = [p for p in inputs if p.endswith(".dart")]
    staged = [p for p in sources if ".stage/" in p]
    asserts.equals(env, [], staged, "no source is staged, got inputs %s" % inputs)
    asserts.equals(
        env,
        sorted(sources),
        sorted(declared.keys()),
        "every source among the action's inputs is declared to the compile, and nothing else is",
    )
    for path in ["flutter/tests/unused_inputs_fixture/a/lib/adopt.dart", extra.path]:
        asserts.true(env, path in declared, "%s is declared" % path)
    return unittest.end(env)

def _default_no_list_test_impl(ctx):
    env = unittest.begin(ctx)
    added = []
    runs = []
    _compile(added, runs)
    asserts.equals(env, 1, len(runs), "registers one DartKernel action by default")
    asserts.true(
        env,
        runs[0]["unused_inputs_list"] == None,
        "the default registers the historical action with no list",
    )
    flags = [a for a in added if type(a) == "string"] + [a[0] for a in added if type(a) == "tuple"]
    asserts.true(
        env,
        "--unused-inputs-list" not in flags,
        "the default passes no --unused-inputs-list to kernel_module",
    )
    asserts.true(
        env,
        "--own-source-file" not in flags,
        "the default reports no own sources for the used-input check",
    )
    return unittest.end(env)

def _roots_in_place_test_impl(ctx):
    """A modular kernel compile mounts the roots its declared files sit under, and stages nothing.

    The module compiler serves only the files the request declares
    (`--input-source`), so mounting the exec root exposes no undeclared file;
    a source file's root is the exec root (`.`) and a generated file's its
    output directory, which comes first so a generated file shadows a source
    at the same path.
    """
    env = unittest.begin(ctx)
    added = []
    runs = []
    _compile(added, runs, unused_inputs = True)
    roots = []
    for batch in [a for a in added if type(a) == "struct" and a.before_each == "--multi-root"]:
        roots.extend(batch.values)
    asserts.equals(env, ["."], roots, "a module of source files mounts the exec root alone")
    generated = _fake_file("bazel-out/k8-fastbuild/bin/flutter/tests/unused_inputs_fixture/b/lib/gen.dart")
    generated = struct(is_directory = False, is_source = False, path = generated.path, short_path = "flutter/tests/unused_inputs_fixture/b/lib/gen.dart")
    added = []
    runs = []
    _compile(added, runs, extra_inputs = depset([generated]))
    roots = []
    for batch in [a for a in added if type(a) == "struct" and a.before_each == "--multi-root"]:
        roots.extend(batch.values)
    asserts.equals(env, ["bazel-out/k8-fastbuild/bin", "."], roots, "a generated file's root comes before the exec root")
    return unittest.end(env)

def _fake_digests(name, keys):
    shards = 16
    files = [
        _fake_file("bazel-out/bin/fake/%s.flutter.klib/%s" % (name, k))
        for k in [".libraries", ".extensions"] + [".names/%d" % i for i in range(shards)] + keys
    ]
    return struct(
        koutline = _fake_file("bazel-out/bin/fake/%s.flutter.koutline" % name),
        root = "bazel-out/bin/fake/%s.flutter.klib" % name,
        keys = keys,
        shards = shards,
        files = files,
        inputs = depset(files),
    )

def _digest_wiring_test_impl(ctx):
    """The action forwards the module's own digests and, with an unused-inputs list, its dependencies'."""
    env = unittest.begin(ctx)
    own = _fake_digests("manual_target", ["flutter/tests/unused_inputs_fixture/a/lib/adopt.dart"])
    dep = _fake_digests("b", ["flutter/tests/unused_inputs_fixture/b/lib/other.dart"])
    for unused_inputs in [True, False]:
        added = []
        runs = []
        _compile(
            added,
            runs,
            koutline = _fake_file("manual_target.flutter.koutline"),
            unused_inputs = unused_inputs,
            library_digests = own,
            dep_library_digests = [dep],
        )
        outputs = [f.path for f in runs[0]["outputs"]]
        for f in own.files:
            asserts.true(env, f.path in outputs, "the module's digest %s is an output" % f.path)
        pairs = [a for a in added if type(a) == "tuple"]
        asserts.true(env, ("--output-library-digests", own.root) in pairs, "names where its digests go: %s" % pairs)
        batches = [a.values for a in added if type(a) == "struct" and a.before_each == "--library-digest"]
        asserts.equals(env, [own.keys], batches, "names the key of each digest it writes")
        asserts.true(env, ("--name-shards", "16") in pairs, "names how many name shards it writes: %s" % pairs)
        inputs = [f.path for f in runs[0]["inputs"].to_list()]
        flat = [a for a in added if type(a) == "string"]
        reads = "--input-library-digests" in flat
        if unused_inputs:
            i = flat.index("--input-library-digests") if reads else 0
            asserts.equals(env, ["--input-library-digests", dep.koutline.path, dep.root], flat[i:i + 3], "names the dependency's outline and digests")
            for f in dep.files:
                asserts.true(env, f.path in inputs, "the dependency's digest %s is an input" % f.path)
        else:
            asserts.false(env, reads, "with no unused-inputs list, no dependency digest is named")
            asserts.false(env, dep.files[0].path in inputs, "with no unused-inputs list, no dependency digest is an input")
    return unittest.end(env)

def _write_closure_wiring_test_impl(ctx):
    """A module that writes an outline asks for its closure only when it is closed."""
    env = unittest.begin(ctx)
    for closed in [True, False]:
        added = []
        _compile(added, [], koutline = _fake_file("manual_target.flutter.koutline"), closed_outline = closed)
        flat = [a for a in added if type(a) == "string"]
        asserts.equals(env, closed, "--write-closure" in flat, "--write-closure follows closed_outline=%s: %s" % (closed, flat))
    added = []
    _compile(added, [], koutline = _fake_file("external.flutter.koutline"), closed_outline = "static")
    flat = [a for a in added if type(a) == "string"]
    asserts.true(env, "--static-outline" in flat, "an external module is static: %s" % flat)
    asserts.false(env, "--write-closure" in flat, "an external module writes no closure: %s" % flat)
    added = []
    _compile(added, [], closed_outline = True)
    asserts.false(env, "--write-closure" in added, "a module with no outline writes no closure")
    return unittest.end(env)

def _static_inputs_test_impl(ctx):
    """What a closed module declares: direct outline inputs, and the static (external) modules its dependencies reach."""
    env = unittest.begin(ctx)

    # `mid` is a workspace module: its own outline, plus the external `ext` it names without carrying it.
    mid = struct(outline_inputs = depset(["mid"]), static_outlines = depset(["ext"]), transitive_koutlines = depset(["mid", "ext", "deep"]))
    got = sorted(closed_dep_outline_inputs([mid]).to_list())
    asserts.equals(env, ["ext", "mid"], got, "a dependent declares the static module its dependency reaches, and not the rest of the closure")
    asserts.equals(env, ["ext"], closed_dep_static_outlines([mid]).to_list(), "and forwards it")

    # A dependency written without closed outlines (no fields): its whole closure, as before.
    old = struct(transitive_koutlines = depset(["old", "older"]))
    asserts.equals(env, ["old", "older"], sorted(closed_dep_outline_inputs([old]).to_list()), "a missing field declares the whole closure")
    asserts.equals(env, [], closed_dep_static_outlines([old]).to_list(), "and reaches no static module")

    # An empty `outline_inputs` is a value, not a missing field: nothing falls back to the closure.
    empty = struct(outline_inputs = depset(), static_outlines = depset(), transitive_koutlines = depset(["x"]))
    asserts.equals(env, [], closed_dep_outline_inputs([empty]).to_list(), "an empty depset is not a missing field")

    # A static (external) module declares every outline of its closure, as without the flag.
    asserts.equals(env, ["mid", "ext", "deep"], closed_dep_outline_inputs([mid], static = True).to_list(), "a static module declares the whole closure")
    return unittest.end(env)

_static_inputs_test = unittest.make(_static_inputs_test_impl)

_DBG = {
    "//command_line_option:compilation_mode": "dbg",
    str(Label("//flutter:profile")): False,
}

_ActionsInfo = provider(
    doc = "The actions registered for the target by the kernel module aspect.",
    fields = ["actions"],
)

def _inspect_impl(target, _ctx):
    return [_ActionsInfo(actions = target.actions)]

_inspect_aspect = aspect(
    implementation = _inspect_impl,
    requires = [flutter_kernel_module_aspect],
    doc = "Exposes the actions of the target, the kernel module aspect's among them.",
)

def _library_digests_test_impl(ctx):
    """The aspect's module of `:a` writes its library digests and reads those of `:b`, `:c` and `:d`."""
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    compiles = [
        a
        for a in target[_ActionsInfo].actions
        if a.mnemonic == "DartKernel" and [f for f in a.outputs.to_list() if f.basename == "a.flutter.kmod"]
    ]
    asserts.equals(env, 1, len(compiles), "the aspect compiles one module of :a")
    key = "flutter/tests/unused_inputs_fixture/a/lib/adopt.dart"
    digests = target[FlutterKernelModuleInfo].kernel_info.library_digests
    asserts.true(env, digests != None, "the module's DartKernelInfo carries its library digests")
    if not compiles or digests == None:
        return analysistest.end(env)
    action = compiles[0]
    argv = action.argv
    asserts.false(env, "--write-closure" in argv, "a module writes no closure unless closed outlines are on")
    asserts.equals(env, None, getattr(target[FlutterKernelModuleInfo].kernel_info, "outline_inputs", None), "it sets no outline_inputs")

    # The compile writes its outline to a private directory and one copy action publishes it, from the raw directory alone.
    at = argv.index("--output-outline") if "--output-outline" in argv else -1
    asserts.true(env, at >= 0 and argv[at + 1].endswith("/a.flutter.koutline.raw"), "the compile writes the outline to <name>.koutline.raw: %s" % argv)
    copies = [a for a in target[_ActionsInfo].actions if a.mnemonic == "DartOutlineStable" and [f for f in a.outputs.to_list() if f.basename == "a.flutter.koutline"]]
    asserts.equals(env, 1, len(copies), "one DartOutlineStable action publishes the module's outline")
    if copies:
        asserts.equals(env, ["a.flutter.koutline.raw"], [f.basename for f in copies[0].inputs.to_list()], "the copy reads only the raw outline")
    kmods = [argv[j + 1] for j in range(len(argv) - 1) if argv[j] == "--input-kmod"]
    asserts.true(env, len(kmods) > 0, "the module compiles against its dependencies' outlines")
    for k in kmods:
        asserts.true(env, k.endswith(".koutline"), "--input-kmod names a published outline: " + k)
    asserts.false(env, any([".koutline.raw" in f.path for f in action.inputs.to_list()]), "no raw outline is an input of a dependant")
    asserts.equals(env, [key], digests.keys)
    asserts.true(env, digests.root.endswith("/a.flutter.klib"), digests.root)
    asserts.equals(env, digests.koutline.basename, "a.flutter.koutline")
    outputs = [f.path for f in action.outputs.to_list()]
    for f in digests.files:
        asserts.true(env, f.path in outputs, "%s is an output of the compile" % f.path)
    asserts.true(env, digests.root + "/" + key in outputs, "the digest of adopt.dart is an output: %s" % outputs)
    i = argv.index("--output-library-digests") if "--output-library-digests" in argv else -1
    asserts.true(env, i >= 0 and argv[i + 1] == digests.root, "names where its digests go: %s" % argv)
    asserts.equals(env, [key], [argv[j + 1] for j in range(len(argv) - 1) if argv[j] == "--library-digest"])
    named = [(argv[j + 1].split("/")[-1], argv[j + 2].split("/")[-1]) for j in range(len(argv) - 2) if argv[j] == "--input-library-digests"]
    asserts.equals(
        env,
        sorted([(d + ".flutter.koutline", d + ".flutter.klib") for d in ["b", "c", "d"]]),
        sorted(named),
        "names each direct dependency's outline with its digests",
    )
    inputs = [f.short_path for f in action.inputs.to_list()]
    for path in [
        "flutter/tests/unused_inputs_fixture/b/b.flutter.klib/.libraries",
        "flutter/tests/unused_inputs_fixture/b/b.flutter.klib/flutter/tests/unused_inputs_fixture/b/lib/other.dart",
        "flutter/tests/unused_inputs_fixture/d/d.flutter.klib/flutter/tests/unused_inputs_fixture/d/lib/consts.dart",
    ]:
        asserts.true(env, path in inputs, "the compile reads %s" % path)
    return analysistest.end(env)

_library_digests_test = analysistest.make(
    _library_digests_test_impl,
    config_settings = _DBG,
    extra_target_under_test_aspects = [_inspect_aspect],
)

def _closed_outlines_test_impl(ctx):
    """With `--@rules_dart//dart:closed_outlines` a module writes its closure and names its direct dependencies' outlines."""
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    compiles = [
        a
        for a in target[_ActionsInfo].actions
        if a.mnemonic == "DartKernel" and [f for f in a.outputs.to_list() if f.basename == "a.flutter.kmod"]
    ]
    asserts.equals(env, 1, len(compiles), "the aspect compiles one module of :a")
    if not compiles:
        return analysistest.end(env)
    argv = compiles[0].argv
    asserts.true(env, "--write-closure" in argv, "the compile writes its closure: %s" % argv)
    kmods = sorted([argv[i + 1].split("/")[-1] for i in range(len(argv) - 1) if argv[i] == "--input-kmod"])
    asserts.equals(env, ["b.flutter.koutline", "c.flutter.koutline", "d.flutter.koutline"], kmods, "it names the direct dependencies' outlines only")
    info = target[FlutterKernelModuleInfo].kernel_info
    asserts.equals(env, ["a.flutter.koutline"], [f.basename for f in info.outline_inputs.to_list()], "a dependant names this module's own outline")
    return analysistest.end(env)

_closed_outlines_test = analysistest.make(
    _closed_outlines_test_impl,
    config_settings = _DBG | {str(Label("@rules_dart//dart:closed_outlines")): True},
    extra_target_under_test_aspects = [_inspect_aspect],
)

_library_unused_inputs_test = unittest.make(_library_unused_inputs_test_impl)
_write_closure_wiring_test = unittest.make(_write_closure_wiring_test_impl)
_digest_wiring_test = unittest.make(_digest_wiring_test_impl)
_entry_extra_inputs_test = unittest.make(_entry_extra_inputs_test_impl)
_declared_sources_test = unittest.make(_declared_sources_test_impl)
_default_no_list_test = unittest.make(_default_no_list_test_impl)
_roots_in_place_test = unittest.make(_roots_in_place_test_impl)

def unused_inputs_test_suite(name):
    """Defines tests for the kernel `unused_inputs_list` wiring.

    Args:
        name: The test suite name.
    """
    small_unittest_suite(
        name,
        _library_unused_inputs_test,
        _entry_extra_inputs_test,
        _declared_sources_test,
        _default_no_list_test,
        _roots_in_place_test,
        _digest_wiring_test,
        _write_closure_wiring_test,
        _static_inputs_test,
    )
    _entry_unused_inputs_test(
        name = name + "_entry",
        target_under_test = "//flutter/tests/unused_inputs_fixture:fixture_test",
    )
    _library_digests_test(
        name = name + "_library_digests",
        target_under_test = "//flutter/tests/unused_inputs_fixture/a",
    )
    _closed_outlines_test(
        name = name + "_closed_outlines",
        target_under_test = "//flutter/tests/unused_inputs_fixture/a",
    )
