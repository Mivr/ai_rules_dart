"""Unit tests for the pure decisions of modular kernel compilation.

`dart/private/dart_kernel.bzl` decides, without building anything, the URI each
source is compiled under, the package config a module names its packages with,
and whether an executable may compile modularly at all. Each of those is a
function of plain values, so each is tested here by calling it. The actions that
use them are exercised by the rules' own test targets.
"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts", "unittest")
load("//dart:defs.bzl", "dart_binary", "dart_test")
load("//dart:providers.bzl", "DartKernelInfo")
load(
    "//dart:utils.bzl",
    "STABLE_SCHEME",
    "dart_kernel_module_aspect",
    "duplicated_source",
    "duplicated_source_message",
    "duplicated_source_owners",
    "entry_source_uri",
    "entry_sources",
    "first_per_package",
    "generate_stable_package_config",
    "has_cross_pkg_cycle",
    "kernel_compile_settings",
    "kernel_link_action",
    "kernel_module_action",
    "kernel_module_inputs",
    "kernel_module_options",
    "kernel_module_outputs",
    "kernel_package_config",
    "kernel_packages_consistent",
    "library_source_uri",
    "modular_executable_kernel",
    "modular_executable_tools",
    "multi_root_uri",
    "package_of_source",
    "stable_entry_path",
    "stable_path",
)
load(
    "//dart/private:dart_kernel.bzl",
    "EXEC_TOOLS_TOOLCHAIN",
    "find_kernel_module_tools",
    "package_of_indexed_source",
    "package_prefix_index",
)
load("//dart/private:dart_test_runner.bzl", "dart_test_runner_main")
load("//dart/private:kernel_library_state.bzl", "lib_kernel_recipes")
load("//dart/private:kernel_params.bzl", "kernel_link_options")
load(":pruned_inputs.bzl", "pruned_inputs_settings")
load(":small_suite.bzl", "small_unittest_suite")

visibility(["//dart/..."])

def _pkg(package_name, lib_root, language_version = ""):
    """A stand-in for `DartPackageInfo`, carrying the fields these functions read."""
    return struct(
        package_name = package_name,
        lib_root = lib_root,
        language_version = language_version,
    )

def _root_path_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, "pkg/a", stable_path("pkg/a"), "a main-repo path is unchanged")
    asserts.equals(env, "external/repo", stable_path("../repo"), "an external repo maps under external/")
    asserts.equals(env, "external/repo/sub", stable_path("../repo/sub"), "an external sub-package maps under external/")
    asserts.equals(env, "", stable_path(""), "the root package stays empty")
    return unittest.end(env)

def _multi_root_uri_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(
        env,
        "org-dartlang-root:///pkg/a",
        multi_root_uri("pkg/a"),
        "a main-repo package root",
    )
    asserts.equals(
        env,
        "org-dartlang-root:///",
        multi_root_uri(""),
        "the root package is the bare scheme root",
    )
    asserts.equals(
        env,
        "org-dartlang-root:///external/repo",
        multi_root_uri("../repo"),
        "an external package root",
    )
    asserts.equals(
        env,
        "org-dartlang-root:///external/repo/sub",
        multi_root_uri("../repo/sub"),
        "an external sub-package root",
    )
    return unittest.end(env)

def _multi_root_uri_custom_scheme_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, "org-dartlang-root", STABLE_SCHEME)
    asserts.equals(
        env,
        "org-dartlang-app:///pkg/a",
        multi_root_uri("pkg/a", scheme = "org-dartlang-app"),
        "a main-repo package root under a custom scheme",
    )
    asserts.equals(
        env,
        "org-dartlang-app:///",
        multi_root_uri("", scheme = "org-dartlang-app"),
        "the root package under a custom scheme",
    )
    asserts.equals(
        env,
        "org-dartlang-app:///external/repo/sub",
        multi_root_uri("../repo/sub", scheme = "org-dartlang-app"),
        "an external sub-package root under a custom scheme",
    )
    return unittest.end(env)

def _entry_source_uri_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(
        env,
        "org-dartlang-root:///pkg/test/x_test.dart",
        entry_source_uri("pkg/test/x_test.dart"),
        "a test in the main repo",
    )
    asserts.equals(
        env,
        "org-dartlang-root:///pkg/x.vm_test.dart",
        entry_source_uri("pkg/x.vm_test.dart"),
        "a generated bootstrap, which sits beside the test in the output tree",
    )
    asserts.equals(
        env,
        "org-dartlang-root:///external/repo/test/x_test.dart",
        entry_source_uri("../repo/test/x_test.dart"),
        "a test from an external repo",
    )
    return unittest.end(env)

def _entry_source_uri_custom_scheme_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(
        env,
        "org-dartlang-app:///pkg/test/x_test.dart",
        entry_source_uri("pkg/test/x_test.dart", scheme = "org-dartlang-app"),
        "a test in the main repo under a custom scheme",
    )
    asserts.equals(
        env,
        "org-dartlang-app:///external/repo/test/x_test.dart",
        entry_source_uri("../repo/test/x_test.dart", scheme = "org-dartlang-app"),
        "an external test under a custom scheme",
    )
    fake_file = struct(short_path = "../repo/test/x_test.dart", path = "external/repo/test/x_test.dart")
    fake_ctx = struct(bin_dir = struct(path = "bazel-out/k8-fastbuild/bin"))
    asserts.equals(
        env,
        "pkg/x.vm_test.dart",
        stable_entry_path(fake_ctx, "bazel-out/k8-fastbuild/bin/pkg/x.vm_test.dart"),
        "stable_entry_path strips bin_dir prefix",
    )
    entries = entry_sources([fake_file], scheme = "org-dartlang-app")
    asserts.equals(env, 1, len(entries))
    asserts.equals(env, "org-dartlang-app:///external/repo/test/x_test.dart", entries[0].uri)
    asserts.equals(env, fake_file, entries[0].file)
    return unittest.end(env)

def _library_source_uri_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(
        env,
        "package:a/src/x.dart",
        library_source_uri("a", "pkg/a", "pkg/a/lib/src/x.dart"),
        "a file under a package's lib/ is named by its package: path",
    )
    asserts.equals(
        env,
        "package:a/x.dart",
        library_source_uri("a", "", "lib/x.dart"),
        "the root package strips lib/ alone",
    )
    asserts.equals(
        env,
        "package:a/x.dart",
        library_source_uri("a", "../repo", "../repo/lib/x.dart"),
        "an external package strips its lib_root and lib/",
    )
    return unittest.end(env)

def _package_config_test_impl(ctx):
    env = unittest.begin(ctx)
    config = kernel_package_config([
        _pkg("a", "pkg/a", "3.9"),
        _pkg("root", ""),
        _pkg("ext", "../repo/sub"),
    ])
    expected = (
        "{\n" +
        '  "configVersion": 2,\n' +
        '  "packages": [\n' +
        '    {"name": "a", "rootUri": "org-dartlang-root:///pkg/a", "packageUri": "lib/", "languageVersion": "3.9"},\n' +
        '    {"name": "root", "rootUri": "org-dartlang-root:///", "packageUri": "lib/"},\n' +
        '    {"name": "ext", "rootUri": "org-dartlang-root:///external/repo/sub", "packageUri": "lib/"}\n' +
        "  ]\n" +
        "}\n"
    )
    asserts.equals(env, expected, config, "one entry per package, with its multi-root rootUri")
    return unittest.end(env)

def _package_config_custom_scheme_test_impl(ctx):
    env = unittest.begin(ctx)
    pkgs = [
        _pkg("a", "pkg/a", "3.9"),
        _pkg("root", ""),
        _pkg("ext", "../repo/sub"),
    ]
    config = kernel_package_config(pkgs, scheme = "org-dartlang-app")
    expected = (
        "{\n" +
        '  "configVersion": 2,\n' +
        '  "packages": [\n' +
        '    {"name": "a", "rootUri": "org-dartlang-app:///pkg/a", "packageUri": "lib/", "languageVersion": "3.9"},\n' +
        '    {"name": "root", "rootUri": "org-dartlang-app:///", "packageUri": "lib/"},\n' +
        '    {"name": "ext", "rootUri": "org-dartlang-app:///external/repo/sub", "packageUri": "lib/"}\n' +
        "  ]\n" +
        "}\n"
    )
    asserts.equals(env, expected, config, "kernel_package_config uses the custom scheme")

    stable_cfg = generate_stable_package_config(
        pkgs,
        [],
        roots = {"a": "pkg/a", "ext": "external/repo/sub"},
        scheme = "org-dartlang-app",
    )
    asserts.equals(env, expected, stable_cfg, "generate_stable_package_config uses the custom scheme")
    return unittest.end(env)

def _packages_consistent_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.true(
        env,
        kernel_packages_consistent([_pkg("a", "pkg/a"), _pkg("a", "pkg/a"), _pkg("b", "pkg/b")]),
        "a name repeated at one root is one package",
    )
    asserts.false(
        env,
        kernel_packages_consistent([_pkg("a", "pkg/a"), _pkg("a", "other/a")]),
        "a name at two roots cannot be one rootUri",
    )
    asserts.false(
        env,
        kernel_packages_consistent([_pkg("a", ""), _pkg("b", "")]),
        "two root packages would share the bare scheme root",
    )
    asserts.true(
        env,
        kernel_packages_consistent([_pkg("a", ""), _pkg("b", "pkg/b")]),
        "one root package beside others is fine",
    )
    return unittest.end(env)

def _recipes_test_impl(ctx):
    env = unittest.begin(ctx)
    a = struct(recipes = depset([struct(id = "a")]), recipe_ids = ("a",))
    own = struct(id = "b", dep_ids = ("a",))
    recipes, ids = lib_kernel_recipes([a], own)
    asserts.equals(env, ("b",), ids, "a module stands for itself")
    asserts.equals(env, ["a", "b"], [r.id for r in recipes.to_list()], "dependencies first")
    recipes, ids = lib_kernel_recipes([a, a])
    asserts.equals(env, ("a",), ids, "a façade stands for its dependencies' modules, once each")

    # A closure with a module that has no recipe (a Flutter one, an unknown record) is never fixed up.
    unknown = struct(recipes = None, recipe_ids = None)
    asserts.equals(env, (None, None), lib_kernel_recipes([a, unknown], own), "a dependency without a recipe leaves none")
    asserts.equals(env, (None, None), lib_kernel_recipes([unknown]), "a façade over one leaves none")
    return unittest.end(env)

_recipes_test = unittest.make(_recipes_test_impl)

def _first_per_package_test_impl(ctx):
    env = unittest.begin(ctx)
    kept = first_per_package([_pkg("a", "pkg/a", "3.9"), _pkg("b", "pkg/b"), _pkg("a", "pkg/a", "")])
    asserts.equals(env, ["a", "b"], [p.package_name for p in kept], "one record per name, in order")
    asserts.equals(env, "3.9", kept[0].language_version, "the first record wins")
    return unittest.end(env)

def _duplicated_source_message_test_impl(ctx):
    env = unittest.begin(ctx)
    own = duplicated_source_owners(
        ["app/lib/main.dart"],
        [("//app:lib", "app/lib/main.dart"), ("//app:lib", "app/lib/b.dart")],
        [],
    )
    asserts.equals(env, struct(path = "app/lib/main.dart", own = True, owners = ["//app:lib"]), own)
    message = duplicated_source_message(own, "//app:app")
    for want in [
        "source app/lib/main.dart is listed by two targets, //app:app and //app:lib",
        "Remove it from the library's `srcs` (for example `glob([\"lib/**/*.dart\"], exclude = [\"lib/main.dart\"])`)",
        "or give //app:app only `main`",
    ]:
        asserts.true(env, want in message, "%r in %r" % (want, message))
    two = duplicated_source_owners([], [("//x:one", "s.dart"), ("//x:two", "s.dart")], [])
    asserts.equals(env, struct(path = "s.dart", own = False, owners = ["//x:one", "//x:two"]), two)
    message = duplicated_source_message(two, "//x:bin")
    for want in [
        "source s.dart is listed by two libraries, //x:one and //x:two, and neither depends on the other",
        "Remove it from the `srcs` of one of them, or make one depend on the other",
    ]:
        asserts.true(env, want in message, "%r in %r" % (want, message))
    return unittest.end(env)

def _duplicated_source_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(
        env,
        None,
        duplicated_source([], [], []),
        "nothing to repeat",
    )
    asserts.equals(
        env,
        None,
        duplicated_source(["t.dart"], [("//x:a", "a.dart"), ("//x:b", "b.dart")], []),
        "distinct sources",
    )
    asserts.equals(
        env,
        "a.dart",
        duplicated_source(["a.dart"], [("//x:a", "a.dart")], []),
        "the executable's own source is also a library's",
    )
    asserts.equals(
        env,
        None,
        duplicated_source([], [("//x:a", "a.dart"), ("//x:a", "a.dart")], []),
        "one library reached by two paths is one library",
    )
    asserts.equals(
        env,
        None,
        duplicated_source(
            [],
            [("//x:base", "s.dart"), ("//x:top", "s.dart")],
            [("//x:top", "//x:base")],
        ),
        "a library and a dependency that both list the source",
    )
    asserts.equals(
        env,
        None,
        duplicated_source(
            [],
            [("//x:a", "s.dart"), ("//x:b", "s.dart"), ("//x:c", "s.dart")],
            [("//x:b", "//x:a"), ("//x:c", "//x:b")],
        ),
        "a chain of libraries, each depending on the last",
    )
    asserts.equals(
        env,
        "s.dart",
        duplicated_source(
            [],
            [("//x:a", "s.dart"), ("//x:b", "s.dart")],
            [],
        ),
        "two libraries with no dependency between them",
    )
    asserts.equals(
        env,
        "s.dart",
        duplicated_source(
            [],
            [("//x:left", "s.dart"), ("//x:right", "s.dart"), ("//x:base", "b.dart")],
            [("//x:left", "//x:base"), ("//x:right", "//x:base")],
        ),
        "two siblings that share a dependency are still unrelated",
    )
    asserts.equals(
        env,
        None,
        duplicated_source(
            [],
            [("//x:a", "s.dart"), ("//x:b", "s.dart"), ("//x:c", "other.dart")],
            [("//x:b", "//x:a"), ("//x:c", "//x:a")],
        ),
        "a source shared by a dependent and its dependency alone",
    )
    return unittest.end(env)

def _modular_tools_off_test_impl(ctx):
    env = unittest.begin(ctx)
    tools = modular_executable_tools(
        struct(attr = struct()),
        [],
        None,
        kernel_mode = False,
        resolved_assets = [],
        own_defines = [],
        compile_flags = [],
    )
    asserts.equals(env, None, tools, "a non-kernel compile takes the whole-program path")
    return unittest.end(env)

def _dummy_dart_source_impl(ctx):
    out = ctx.actions.declare_file(ctx.label.name + ".dart")
    ctx.actions.write(output = out, content = "void main() {}\n")
    return [DefaultInfo(files = depset([out]))]

_dummy_dart_source = rule(
    implementation = _dummy_dart_source_impl,
)

def _modular_kernel_binary_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    actions = analysistest.target_actions(env)

    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    asserts.equals(env, 1, len(kernel_actions), "modular kernel binary registers one DartKernel entry action")
    kernel_out_basenames = [f.basename for f in kernel_actions[0].outputs.to_list()]
    asserts.true(
        env,
        target.label.name + ".entry.kmod" in kernel_out_basenames,
        "DartKernel action produces <name>.entry.kmod",
    )
    asserts.true(
        env,
        "-Ddart.vm.product=true" in kernel_actions[0].argv,
        "modular DartKernel entry action passes -Ddart.vm.product=true",
    )
    asserts.true(
        env,
        "org-dartlang-root" in kernel_actions[0].argv,
        "modular DartKernel entry action uses org-dartlang-root scheme",
    )
    mod_argv = kernel_actions[0].argv
    mod_roots = [mod_argv[i + 1] for i in range(len(mod_argv) - 1) if mod_argv[i] == "--multi-root"]
    asserts.equals(env, 2, len(mod_roots), "modular DartKernel entry action passes two --multi-root flags")
    asserts.equals(env, ".", mod_roots[0], "modular DartKernel entry action passes '.' before bin_dir")
    asserts.true(env, mod_roots[1].endswith("/bin"), "modular DartKernel entry action passes bin_dir second")

    link_actions = [a for a in actions if a.mnemonic == "DartKernelLink"]
    asserts.equals(env, 1, len(link_actions), "modular kernel binary registers one DartKernelLink action")
    link_out_basenames = [f.basename for f in link_actions[0].outputs.to_list()]
    asserts.true(
        env,
        target.label.name + ".dill" in link_out_basenames,
        "DartKernelLink action produces <name>.dill",
    )

    compile_actions = [a for a in actions if a.mnemonic == "DartCompile"]
    asserts.equals(env, 0, len(compile_actions), "modular kernel binary registers no whole-program DartCompile action")
    return analysistest.end(env) + [
        OutputGroupInfo(
            _validation = target[DefaultInfo].files,
            dart_analyze = target[DefaultInfo].files,
        ),
    ]

_modular_kernel_binary_test = analysistest.make(_modular_kernel_binary_test_impl)

def _non_modular_kernel_binary_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    actions = analysistest.target_actions(env)

    link_actions = [a for a in actions if a.mnemonic == "DartKernelLink"]
    asserts.equals(env, 0, len(link_actions), "modular_kernel = False binary registers no DartKernelLink action")
    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    asserts.equals(env, 1, len(kernel_actions), "modular_kernel = False binary runs one whole-program DartKernel action")
    kernel_out_basenames = [f.basename for f in kernel_actions[0].outputs.to_list()]
    asserts.equals(
        env,
        [target.label.name + ".dill"],
        kernel_out_basenames,
        "whole-program DartKernel produces <name>.dill directly without .entry.kmod",
    )
    asserts.true(
        env,
        "-Ddart.vm.product=true" in kernel_actions[0].argv,
        "whole-program DartKernel action passes -Ddart.vm.product=true",
    )
    asserts.true(
        env,
        "org-dartlang-root" in kernel_actions[0].argv,
        "whole-program DartKernel action uses org-dartlang-root scheme",
    )
    whole_argv = kernel_actions[0].argv
    fs_roots = [whole_argv[i + 1] for i in range(len(whole_argv) - 1) if whole_argv[i] == "--filesystem-root"]
    asserts.equals(env, 2, len(fs_roots), "whole-program DartKernel action passes two --filesystem-root flags")
    asserts.equals(env, ".", fs_roots[0], "whole-program DartKernel action passes '.' before bin_dir")
    asserts.true(env, fs_roots[1].endswith("/bin"), "whole-program DartKernel action passes bin_dir second")
    return analysistest.end(env)

_non_modular_kernel_binary_test = analysistest.make(_non_modular_kernel_binary_test_impl)

def _unseeded_base_kmods_fixture_impl(ctx):
    dartaotruntime = ctx.actions.declare_file(ctx.label.name + "_dartaotruntime")
    module_compiler = ctx.actions.declare_file(ctx.label.name + "_module_compiler.aot")
    platform_dill = ctx.actions.declare_file(ctx.label.name + "_vm_platform_strong.dill")
    src_file = ctx.actions.declare_file(ctx.label.name + "_main_test.dart")
    base_dill = ctx.actions.declare_file(ctx.label.name + ".base.dill")
    base_keys = ctx.actions.declare_file(ctx.label.name + ".base.keys")
    for f in [dartaotruntime, module_compiler, platform_dill, src_file, base_dill, base_keys]:
        ctx.actions.write(output = f, content = "")

    base_kmod = ctx.actions.declare_directory(ctx.label.name + "_matcher.kmod")
    crypto_kmod = ctx.actions.declare_directory(ctx.label.name + "_crypto.kmod")
    shelf_kmod = ctx.actions.declare_directory(ctx.label.name + "_shelf.kmod")
    base_koutline = ctx.actions.declare_directory(ctx.label.name + "_matcher.koutline")
    crypto_koutline = ctx.actions.declare_directory(ctx.label.name + "_crypto.koutline")
    shelf_koutline = ctx.actions.declare_directory(ctx.label.name + "_shelf.koutline")
    for d in [base_kmod, crypto_kmod, shelf_kmod, base_koutline, crypto_koutline, shelf_koutline]:
        ctx.actions.run_shell(outputs = [d], command = "mkdir -p " + d.path, toolchain = None)

    all_kmods = depset([base_kmod, crypto_kmod, shelf_kmod], order = "postorder")
    all_koutlines = depset([base_koutline, crypto_koutline, shelf_koutline], order = "postorder")

    # dep_a did not use crypto (crypto_kmod and shelf_kmod both in unseeded_base_kmods)
    dep_a = DartKernelInfo(
        kmod = base_kmod,
        koutline = base_koutline,
        transitive_kmods = all_kmods,
        transitive_koutlines = all_koutlines,
        modular = True,
        closure_excluded = depset(),
        cross_pkg_srcs = depset(),
        owned = depset(),
        edges = depset(),
        base_dill = base_dill,
        base_keys = base_keys,
        base_kmods = depset([base_kmod]),
        unseeded_base_kmods = depset([crypto_kmod, shelf_kmod]),
    )

    # dep_b used crypto (so crypto_kmod was removed from dep_b.unseeded_base_kmods)
    dep_b = DartKernelInfo(
        kmod = crypto_kmod,
        koutline = crypto_koutline,
        transitive_kmods = all_kmods,
        transitive_koutlines = all_koutlines,
        modular = True,
        closure_excluded = depset(),
        cross_pkg_srcs = depset(),
        owned = depset(),
        edges = depset(),
        base_dill = base_dill,
        base_keys = base_keys,
        base_kmods = depset([base_kmod]),
        unseeded_base_kmods = depset([shelf_kmod]),
    )

    tools = struct(
        dartaotruntime = dartaotruntime,
        module_compiler = module_compiler,
        platform_dill = platform_dill,
        version = "3.11.0",
    )
    out_dill = ctx.actions.declare_file(ctx.label.name + ".dill")
    modular_executable_kernel(
        ctx = ctx,
        tools = tools,
        sources = [struct(uri = "org-dartlang-root:///pkg/test/main_test.dart", file = src_file)],
        packages = [_pkg("pkg", "pkg", "3.9")],
        dep_kernels = [dep_a, dep_b],
        output = out_dill,
        compile = kernel_compile_settings(),
        link = kernel_link_options(use_base_dill = True),
    )
    return [DefaultInfo(files = depset([out_dill]))]

_unseeded_base_kmods_fixture = rule(
    implementation = _unseeded_base_kmods_fixture_impl,
    attrs = {
        "_extra_dart_defines": attr.label(
            default = Label("//dart:extra_dart_defines"),
        ),
        "_kernel_link": attr.label(
            default = Label("//dart:kernel_link"),
            executable = True,
            cfg = "exec",
        ),
    },
)

def _unseeded_base_kmods_intersection_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = analysistest.target_actions(env)
    link_actions = [a for a in actions if a.mnemonic == "DartKernelLink"]
    asserts.equals(env, 1, len(link_actions), "registers one DartKernelLink action")
    link_input_basenames = [f.basename for f in link_actions[0].inputs.to_list()]
    asserts.true(
        env,
        any([b.endswith("_crypto.kmod") for b in link_input_basenames]),
        "crypto.kmod used by second base_dill helper is retained in DartKernelLink inputs",
    )
    asserts.true(
        env,
        any([b.endswith("_shelf.kmod") for b in link_input_basenames]),
        "shelf.kmod not seeded into base_dill is retained in DartKernelLink inputs",
    )
    asserts.false(
        env,
        any([b.endswith("_matcher.kmod") for b in link_input_basenames]),
        "matcher.kmod in base_kmods is pruned from DartKernelLink inputs",
    )
    return analysistest.end(env)

_unseeded_base_kmods_intersection_test = analysistest.make(
    _unseeded_base_kmods_intersection_test_impl,
)

def _user_test_runner_embeds_sources_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = analysistest.target_actions(env)
    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    asserts.equals(env, 1, len(kernel_actions), "user binary named test_runner runs one DartKernel action")
    asserts.false(
        env,
        "--no-embed-sources" in kernel_actions[0].argv,
        "user dart_binary named test_runner retains embedded sources",
    )
    return analysistest.end(env)

_user_test_runner_embeds_sources_test = analysistest.make(
    _user_test_runner_embeds_sources_test_impl,
)

def _generated_test_runner_omits_sources_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = analysistest.target_actions(env)
    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    asserts.equals(env, 1, len(kernel_actions), "generated test runner binary runs one DartKernel action")
    asserts.true(
        env,
        "--no-embed-sources" in kernel_actions[0].argv,
        "dart_binary with dart_test_runner_main passes --no-embed-sources",
    )
    return analysistest.end(env)

_generated_test_runner_omits_sources_test = analysistest.make(
    _generated_test_runner_omits_sources_test_impl,
)

def _has_cross_pkg_cycle_test_impl(ctx):
    env = unittest.begin(ctx)
    pkgs = [
        _pkg("a", "pkg/a"),
        _pkg("b", "pkg/b"),
        _pkg("leaf", "pkg/leaf"),
    ]
    asserts.equals(
        env,
        "a",
        package_of_source("pkg/a/lib/src/x.dart", pkgs),
        "package_of_source matches package lib/ prefix",
    )
    asserts.equals(
        env,
        None,
        package_of_source("other/lib/x.dart", pkgs),
        "package_of_source returns None when no package matches",
    )
    asserts.false(
        env,
        has_cross_pkg_cycle(
            "a",
            [_pkg("b", "pkg/b"), _pkg("leaf", "pkg/leaf")],
            owned = [
                ("//pkg/a:a", "pkg/a/lib/a.dart"),
                ("//pkg/b:b", "pkg/b/lib/b.dart"),
                ("//pkg/leaf:leaf", "pkg/leaf/lib/leaf.dart"),
            ],
            edges = [
                ("//pkg/a:a", "//pkg/b:b"),
                ("//pkg/b:b", "//pkg/leaf:leaf"),
            ],
            packages = pkgs,
        ),
        "a linear chain of distinct packages has no cross-package cycle",
    )
    asserts.true(
        env,
        has_cross_pkg_cycle(
            "a",
            [_pkg("a", "pkg/a"), _pkg("b", "pkg/b")],
            owned = [
                ("//pkg/a:a_base", "pkg/a/lib/a_base.dart"),
                ("//pkg/b:b", "pkg/b/lib/b.dart"),
                ("//pkg/a:a_top", "pkg/a/lib/a_top.dart"),
            ],
            edges = [
                ("//pkg/b:b", "//pkg/a:a_base"),
                ("//pkg/a:a_top", "//pkg/b:b"),
                ("//pkg/a:a_top", "//pkg/a:a_base"),
            ],
            packages = pkgs,
        ),
        "a package split across a_base <- b <- a_top has a cross-package cycle",
    )
    asserts.true(
        env,
        has_cross_pkg_cycle(
            "c",
            [_pkg("a", "pkg/a"), _pkg("c", "pkg/c")],
            owned = [
                ("//pkg/a:sib1", "pkg/a/lib/s1.dart"),
                ("//pkg/a:sib2", "pkg/a/lib/s2.dart"),
                ("//pkg/c:c", "pkg/c/lib/c.dart"),
            ],
            edges = [
                ("//pkg/c:c", "//pkg/a:sib1"),
                ("//pkg/c:c", "//pkg/a:sib2"),
            ],
            packages = [_pkg("a", "pkg/a"), _pkg("c", "pkg/c")],
        ),
        "two sibling targets sharing one package name in the closure trigger cross-package handling",
    )
    asserts.true(
        env,
        has_cross_pkg_cycle(
            "b",
            [_pkg("a", "pkg/a")],
            non_standalone = True,
        ),
        "a target with no-dart-analyze (non_standalone) triggers cross-package handling",
    )
    asserts.false(
        env,
        has_cross_pkg_cycle(
            "a",
            [_pkg("a", "pkg/a")],
            owned = [("//pkg/a:a", "pkg/a/lib/a.dart")],
            edges = [],
            packages = [_pkg("a", "pkg/a")],
            is_executable = True,
        ),
        "an executable in package a depending on a single library in package a is not a cycle",
    )
    asserts.true(
        env,
        has_cross_pkg_cycle(
            "a",
            [_pkg("a", "pkg/a"), _pkg("b", "pkg/b")],
            owned = [
                ("//pkg/a:a_base", "pkg/a/lib/a_base.dart"),
                ("//pkg/b:b", "pkg/b/lib/b.dart"),
            ],
            edges = [("//pkg/b:b", "//pkg/a:a_base")],
            packages = pkgs,
            is_executable = True,
        ),
        "an executable with own_package a whose dependency b depends on a_base closes a cycle",
    )
    return unittest.end(env)

def _cross_pkg_cycle_inputs_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = analysistest.target_actions(env)
    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    asserts.equals(env, 1, len(kernel_actions), "registers one DartKernel entry action")
    entry_action = kernel_actions[0]
    input_short_paths = [f.short_path for f in entry_action.inputs.to_list()]
    asserts.true(
        env,
        "dart/tests/cross_pkg_cycle_fixture/pkg_a/lib/a_base.dart" in input_short_paths,
        "a_base.dart is a declared input of the entry module action",
    )
    asserts.true(
        env,
        "dart/tests/cross_pkg_cycle_fixture/pkg_b/lib/b.dart" in input_short_paths,
        "b.dart is a declared input of the entry module action",
    )
    asserts.true(
        env,
        "dart/tests/cross_pkg_cycle_fixture/pkg_a/lib/a_top.dart" in input_short_paths,
        "a_top.dart is a declared input of the entry module action",
    )
    asserts.false(
        env,
        "dart/tests/cross_pkg_cycle_fixture/pkg_leaf/lib/leaf.dart" in input_short_paths,
        "non-cyclic leaf.dart is not an input of the entry module action",
    )
    asserts.true(
        env,
        "--input-source" in entry_action.argv,
        "--input-source is passed to kernel_module for cross_pkg_srcs",
    )
    return analysistest.end(env)

_cross_pkg_cycle_inputs_test = analysistest.make(
    _cross_pkg_cycle_inputs_test_impl,
    config_settings = pruned_inputs_settings(),
)

def _part_sources_inputs_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    info = target[DartKernelInfo]
    asserts.true(env, info.modular, "part_lib builds a modular kernel")
    asserts.true(env, info.kmod != None, "part_lib declares a .kmod directory")
    cross_short_paths = [f.short_path for f in info.cross_pkg_srcs.to_list()]
    asserts.true(
        env,
        "dart/tests/part_sources_fixture/same_pkg/lib/parent.dart" in cross_short_paths,
        "parent.dart from dependency target in the same package is in part_lib's cross_pkg_srcs",
    )
    asserts.true(
        env,
        "dart/tests/part_sources_fixture/same_pkg/lib/uri_part.dart" in cross_short_paths,
        "uri_part.dart is in part_lib's cross_pkg_srcs",
    )
    return analysistest.end(env)

_part_sources_inputs_test = analysistest.make(
    _part_sources_inputs_test_impl,
    extra_target_under_test_aspects = [dart_kernel_module_aspect],
)

def _worker_execution_requirements_test_impl(ctx):
    env = unittest.begin(ctx)
    runs = []

    def _declare_file(name, sibling = None):  # buildifier: disable=unused-variable (the real one places the file beside `sibling`)
        return struct(basename = name, path = "out/" + name, short_path = name)

    def _args():
        return struct(
            use_param_file = lambda *_a, **_kw: None,
            set_param_file_format = lambda *_a, **_kw: None,
            add = lambda *_a, **_kw: None,
            add_all = lambda *_a, **_kw: None,
        )

    fake_actions = struct(
        declare_file = _declare_file,
        write = lambda **_kw: None,
        args = _args,
        run = lambda **kw: runs.append(kw),
    )
    fake_ctx = struct(
        label = struct(name = "manual_target", package = "flutter/tests/foo"),
        attr = struct(tags = ["manual"], _kernel_link = None),
        rule = struct(attr = struct(tags = ["manual"])),
        bin_dir = struct(path = "bazel-out/k8-fastbuild/bin"),
        executable = struct(
            _kernel_link = _declare_file("kernel_link.dill"),
        ),
        toolchains = {},
        actions = fake_actions,
    )
    fake_tools = struct(
        dartaotruntime = _declare_file("dartaotruntime"),
        module_compiler = _declare_file("module_compiler.aot"),
        platform_dill = _declare_file("vm_platform_strong.dill"),
        version = "3.11.0",
    )
    kmod = _declare_file("manual_target.kmod")
    kernel_module_action(
        ctx = fake_ctx,
        tools = fake_tools,
        inputs = kernel_module_inputs(
            sources = [struct(uri = "package:a/a.dart", file = _declare_file("a.dart"))],
            packages = [_pkg("a", "pkg/a", "3.9")],
            dep_kmods = depset(),
        ),
        outputs = kernel_module_outputs(output = kmod),
        options = kernel_module_options(
            defines = [],
            droppable = False,
        ),
        compile = kernel_compile_settings(),
    )
    kernel_link_action(
        ctx = fake_ctx,
        dep_kmods = depset(),
        entry = kmod,
        output = _declare_file("manual_target.dill"),
    )
    asserts.equals(env, 2, len(runs), "registers DartKernel and DartKernelLink actions")
    expected_reqs = {
        "supports-workers": "1",
        "requires-worker-protocol": "proto",
    }
    asserts.equals(
        env,
        # Not multiplexed: the front end compiles one module at a time.
        expected_reqs,
        runs[0]["execution_requirements"],
        "DartKernel sets worker execution_requirements even for manual target in flutter/tests",
    )
    asserts.equals(
        env,
        expected_reqs,
        runs[1]["execution_requirements"],
        "DartKernelLink sets worker execution_requirements even for manual target in flutter/tests",
    )
    return unittest.end(env)

def _unused_inputs_wiring_test_impl(ctx):
    env = unittest.begin(ctx)
    runs = []
    added = []

    def _declare_file(name, sibling = None):  # buildifier: disable=unused-variable (the real one places the file beside `sibling`)
        return struct(basename = name, path = "out/" + name, short_path = name)

    def _args():
        return struct(
            use_param_file = lambda *_a, **_kw: None,
            set_param_file_format = lambda *_a, **_kw: None,
            add = lambda *_a: added.append(_a),
            add_all = lambda *_a, **_kw: None,
        )

    fake_actions = struct(
        declare_file = _declare_file,
        write = lambda **_kw: None,
        args = _args,
        run = lambda **kw: runs.append(kw),
    )
    fake_ctx = struct(
        label = struct(name = "manual_target", package = "flutter/tests/foo"),
        attr = struct(tags = ["manual"], _kernel_link = None),
        rule = struct(attr = struct(tags = ["manual"])),
        bin_dir = struct(path = "bazel-out/k8-fastbuild/bin"),
        executable = struct(
            _kernel_link = _declare_file("kernel_link.dill"),
        ),
        toolchains = {},
        actions = fake_actions,
    )
    fake_tools = struct(
        dartaotruntime = _declare_file("dartaotruntime"),
        module_compiler = _declare_file("module_compiler.aot"),
        platform_dill = _declare_file("vm_platform_strong.dill"),
        version = "3.11.0",
    )

    def _compile(unused_inputs = False):
        kernel_module_action(
            ctx = fake_ctx,
            tools = fake_tools,
            inputs = kernel_module_inputs(
                sources = [struct(uri = "package:a/a.dart", file = _declare_file("a.dart"))],
                packages = [_pkg("a", "pkg/a", "3.9")],
                dep_kmods = depset(),
            ),
            outputs = kernel_module_outputs(
                output = _declare_file("manual_target.kmod"),
                unused_inputs = unused_inputs,
            ),
            options = kernel_module_options(
                defines = [],
                droppable = False,
            ),
            compile = kernel_compile_settings(),
        )

    _compile(unused_inputs = True)
    asserts.equals(env, 1, len(runs), "registers one DartKernel action")
    asserts.true(
        env,
        runs[0]["unused_inputs_list"] != None,
        "unused_inputs = True passes unused_inputs_list to the action",
    )
    asserts.equals(
        env,
        "manual_target.kmod.unused_inputs",
        runs[0]["unused_inputs_list"].basename,
        "the list file sits next to the module output",
    )
    flags = [a[0] for a in added]
    asserts.true(
        env,
        "--unused-inputs-list" in flags,
        "unused_inputs = True forwards --unused-inputs-list to kernel_module",
    )
    asserts.true(
        env,
        "--own-source-file" in flags,
        "unused_inputs = True reports own sources for the used-input check",
    )

    runs.clear()
    added.clear()
    _compile()
    asserts.equals(env, 1, len(runs), "registers one DartKernel action by default")
    asserts.true(
        env,
        runs[0]["unused_inputs_list"] == None,
        "the default registers the historical action with no list",
    )
    flags = [a[0] for a in added]
    asserts.true(
        env,
        "--unused-inputs-list" not in flags,
        "the default passes no --unused-inputs-list to kernel_module",
    )
    return unittest.end(env)

def _entry_unused_inputs_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    actions = analysistest.target_actions(env)

    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    asserts.equals(env, 1, len(kernel_actions), "modular kernel binary registers one DartKernel entry action")
    kernel_out_basenames = [f.basename for f in kernel_actions[0].outputs.to_list()]
    asserts.true(
        env,
        target.label.name + ".entry.kmod.unused_inputs" in kernel_out_basenames,
        "DartKernel entry action declares the unused-inputs list",
    )
    return analysistest.end(env)

_entry_unused_inputs_test = analysistest.make(_entry_unused_inputs_test_impl)

def _library_unused_inputs_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    actions = analysistest.target_actions(env)

    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    asserts.equals(env, 1, len(kernel_actions), "dart_library registers one DartKernel module action")
    kernel_out_basenames = [f.basename for f in kernel_actions[0].outputs.to_list()]
    asserts.true(
        env,
        target.label.name + ".kmod.unused_inputs" in kernel_out_basenames,
        "DartKernel module action declares the unused-inputs list",
    )
    return analysistest.end(env)

_library_unused_inputs_test = analysistest.make(_library_unused_inputs_test_impl)

def _library_digests_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = analysistest.target_actions(env)

    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    asserts.equals(env, 1, len(kernel_actions), "dart_library registers one DartKernel module action")
    action = kernel_actions[0]
    argv = action.argv
    outputs = [f.short_path for f in action.outputs.to_list()]
    pkg = "dart/tests/part_sources_fixture/same_pkg"

    # The module writes one digest per source, keyed by the source's path,
    # the list of them, its exported extensions, and its exported names in
    # the fewest shards (16) for a module of two sources.
    for out in [".libraries", ".extensions", ".names/0", ".names/15", pkg + "/lib/named_part.dart", pkg + "/lib/uri_part.dart"]:
        asserts.true(env, pkg + "/part_lib.klib/" + out in outputs, "the module action declares part_lib.klib/" + out)
    asserts.false(env, pkg + "/part_lib.klib/.names/16" in outputs, "16 name shards, no more")
    asserts.true(env, "--output-library-digests" in argv, "the module action writes its library digests")
    at = argv.index("--name-shards") if "--name-shards" in argv else -1
    asserts.true(env, at >= 0 and argv[at + 1] == "16", "the module action names how many name shards it writes")
    keys = [argv[i + 1] for i in range(len(argv) - 1) if argv[i] == "--library-digest"]
    asserts.equals(env, [pkg + "/lib/named_part.dart", pkg + "/lib/uri_part.dart"], keys, "one key per source")

    # It reads those of its direct dependency, named by that dependency's
    # outline, so the unused-inputs list can name each one it did not use.
    at = argv.index("--input-library-digests") if "--input-library-digests" in argv else -1
    asserts.true(env, at >= 0, "the module action reads its dependency's library digests")
    if at >= 0:
        asserts.true(env, argv[at + 1].endswith(pkg + "/parent_lib.koutline"), "the digests follow the outline they digest")
        asserts.true(env, argv[at + 2].endswith(pkg + "/parent_lib.klib"), "then the directory they sit in")
    inputs = [f.short_path for f in action.inputs.to_list()]
    for dep in [".libraries", ".extensions", ".names/0", pkg + "/lib/parent.dart"]:
        asserts.true(env, pkg + "/parent_lib.klib/" + dep in inputs, "the module action reads parent_lib.klib/" + dep)
    return analysistest.end(env)

# Isolated: the module action's unused-inputs list names the parent's digests
# when the module needs none of the parent, and once a build in the same
# server has run the action, Bazel prunes them from its inputs.
_library_digests_test = analysistest.make(
    _library_digests_test_impl,
    config_settings = pruned_inputs_settings(),
)

def _outline_publish_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = analysistest.target_actions(env)
    pkg = "dart/tests/part_sources_fixture/same_pkg"

    # The compile writes the outline to a private directory...
    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    asserts.equals(env, 1, len(kernel_actions), "dart_library registers one DartKernel module action")
    argv = kernel_actions[0].argv
    at = argv.index("--output-outline") if "--output-outline" in argv else -1
    asserts.true(env, at >= 0 and argv[at + 1].endswith(pkg + "/part_lib.koutline.raw"), "the compile writes the outline to <name>.koutline.raw")

    # ...and one copy action publishes it, from the raw directory alone.
    copies = [a for a in actions if a.mnemonic == "DartOutlineStable"]
    asserts.equals(env, 1, len(copies), "dart_library registers one DartOutlineStable copy action")
    if copies:
        ins = [f.short_path for f in copies[0].inputs.to_list()]
        outs = [f.short_path for f in copies[0].outputs.to_list()]
        asserts.equals(env, [pkg + "/part_lib.koutline.raw"], ins, "the copy reads only the raw outline")
        asserts.equals(env, [pkg + "/part_lib.koutline"], outs, "the copy writes the published outline")

    # The published directory is what the module's own digests pair with and
    # what dependants declare: nothing names a raw outline of a dependency.
    at = argv.index("--input-library-digests") if "--input-library-digests" in argv else -1
    asserts.true(env, at >= 0 and argv[at + 1].endswith(pkg + "/parent_lib.koutline"), "the dependency's digests pair with its published outline")
    kmods = [argv[i + 1] for i in range(len(argv) - 1) if argv[i] == "--input-kmod"]
    asserts.true(env, len(kmods) > 0, "the module compiles against its dependencies' outlines")
    for k in kmods:
        asserts.true(env, k.endswith(".koutline"), "--input-kmod names a published outline: " + k)
    declared = [f.short_path for f in kernel_actions[0].inputs.to_list()]
    asserts.true(env, pkg + "/parent_lib.koutline" in declared or any([p.startswith(pkg + "/parent_lib.koutline/") for p in declared]), "the dependency's published outline is declared")
    asserts.false(env, any([".koutline.raw" in p for p in declared]), "no raw outline is a declared input of a dependent")
    return analysistest.end(env)

_outline_publish_test = analysistest.make(_outline_publish_test_impl)

def _closed_outline_test_impl(ctx):
    env = analysistest.begin(ctx)
    kernel_actions = [a for a in analysistest.target_actions(env) if a.mnemonic == "DartKernel"]
    asserts.equals(env, 1, len(kernel_actions), "dart_library registers one DartKernel module action")
    argv = kernel_actions[0].argv
    pkg = "dart/tests/closed_outline_fixture"
    kmods = [argv[i + 1] for i in range(len(argv) - 1) if argv[i] == "--input-kmod"]
    declared = [f.short_path for f in kernel_actions[0].inputs.to_list()]
    closed = ctx.attr.closed
    asserts.equals(env, closed, "--write-closure" in argv, "the compile writes a closed outline exactly when the flag is on")
    asserts.true(env, [k for k in kmods if k.endswith(pkg + "/mid.koutline")], "the module compiles against its direct dependency's outline")
    asserts.equals(env, not closed, bool([k for k in kmods if k.endswith(pkg + "/base.koutline")]), "the transitive outline is an argument only without closed outlines")
    asserts.equals(env, not closed, pkg + "/base.koutline" in declared, "the transitive outline is declared only without closed outlines")
    asserts.true(env, pkg + "/mid.koutline" in declared, "the direct dependency's outline is declared")
    return analysistest.end(env)

_closed_outline_test = analysistest.make(
    _closed_outline_test_impl,
    attrs = {"closed": attr.bool()},
    config_settings = pruned_inputs_settings({str(Label("//dart:closed_outlines")): True}),
)

_open_outline_test = analysistest.make(
    _closed_outline_test_impl,
    attrs = {"closed": attr.bool()},
    config_settings = pruned_inputs_settings(),
)

def _assert_vm_product(env, action, expected, what):
    """Asserts `action` passes `-Ddart.vm.product=<expected>` and not its opposite."""
    want = "-Ddart.vm.product=" + ("true" if expected else "false")
    other = "-Ddart.vm.product=" + ("false" if expected else "true")
    asserts.true(env, want in action.argv, what + " passes " + want)
    asserts.false(env, other in action.argv, what + " does not pass " + other)

def _platform_arg(action):
    """Returns the `--platform` values of a whole-program `DartKernel` action."""
    argv = action.argv
    return [argv[i + 1] for i in range(len(argv) - 1) if argv[i] == "--platform"]

def _test_modular_product_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = analysistest.target_actions(env)
    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    entries = [a for a in kernel_actions if "--fixup-of" not in a.argv]
    fixups = [a for a in kernel_actions if "--fixup-of" in a.argv]
    asserts.equals(env, 1, len(entries), "modular dart_test registers one DartKernel entry action")
    _assert_vm_product(env, entries[0], False, "dart_test modular entry action")

    # Each module of the closure is the fix-up of the module a binary links: compiled again for `false`.
    asserts.true(env, len(fixups) > 0, "dart_test fixes up the modules of its closure")
    for fixup in fixups:
        _assert_vm_product(env, fixup, False, "dart_test module fix-up")
        asserts.true(env, "--fixup-marker" in fixup.argv, "a fix-up names its marker")
        asserts.false(env, "--output-env-record" in fixup.argv, "a fix-up records no environment of its own")
        asserts.true(env, [a for a in fixup.argv if a.endswith(".env_record")] != [], "a fix-up reads the shared module's environment record")
    return analysistest.end(env)

_test_modular_product_test = analysistest.make(
    _test_modular_product_test_impl,
    config_settings = pruned_inputs_settings(),
)

def _binary_whole_program_product_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = analysistest.target_actions(env)
    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    asserts.equals(env, 1, len(kernel_actions), "whole-program kernel binary registers one DartKernel action")
    _assert_vm_product(env, kernel_actions[0], True, "kernel binary whole-program action")
    platforms = _platform_arg(kernel_actions[0])
    asserts.true(env, len(platforms) == 1 and "product" in platforms[0], "kernel binary whole-program action uses the product platform dill")
    return analysistest.end(env)

_binary_whole_program_product_test = analysistest.make(_binary_whole_program_product_test_impl)

def _library_product_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = analysistest.target_actions(env)
    kernel_actions = [a for a in actions if a.mnemonic == "DartKernel"]
    asserts.equals(env, 1, len(kernel_actions), "dart_library registers one DartKernel module action")
    _assert_vm_product(env, kernel_actions[0], ctx.attr.expect_product, "dart_library module action")
    asserts.true(env, "--output-env-record" in kernel_actions[0].argv, "a module records what it read of the environment, for a test's fix-up")
    asserts.false(env, "--fixup-of" in kernel_actions[0].argv, "a library's own module is no fix-up")
    return analysistest.end(env)

_library_product_attrs = {"expect_product": attr.bool()}

# The module of a library in a `dart_test` closure: `dart_test` sets the flag.
_library_in_test_product_test = analysistest.make(
    _library_product_test_impl,
    attrs = _library_product_attrs,
    config_settings = pruned_inputs_settings({str(Label("//dart/private:vm_product")): False}),
)

# The module of a library in a kernel binary closure: the flag's default.
_library_in_binary_product_test = analysistest.make(
    _library_product_test_impl,
    attrs = _library_product_attrs,
    config_settings = pruned_inputs_settings(),
)

_root_path_test = unittest.make(_root_path_test_impl)
_multi_root_uri_test = unittest.make(_multi_root_uri_test_impl)
_multi_root_uri_custom_scheme_test = unittest.make(_multi_root_uri_custom_scheme_test_impl)
_entry_source_uri_test = unittest.make(_entry_source_uri_test_impl)
_entry_source_uri_custom_scheme_test = unittest.make(_entry_source_uri_custom_scheme_test_impl)
_library_source_uri_test = unittest.make(_library_source_uri_test_impl)
_package_config_test = unittest.make(_package_config_test_impl)
_package_config_custom_scheme_test = unittest.make(_package_config_custom_scheme_test_impl)
_packages_consistent_test = unittest.make(_packages_consistent_test_impl)
_first_per_package_test = unittest.make(_first_per_package_test_impl)

def _package_prefix_index_test_impl(ctx):
    env = unittest.begin(ctx)
    package_sets = {
        "distinct packages": [_pkg("a", "pkg/a"), _pkg("b", "pkg/b"), _pkg("leaf", "pkg/leaf")],
        "the root package": [_pkg("root", ""), _pkg("a", "pkg/a")],
        "a package nested in another's lib/": [_pkg("outer", "pkg/a"), _pkg("inner", "pkg/a/lib/inner")],
        "the nested package listed first": [_pkg("inner", "pkg/a/lib/inner"), _pkg("outer", "pkg/a")],
        "two names at one root": [_pkg("first", "pkg/a"), _pkg("second", "pkg/a")],
        "no packages": [],
    }
    paths = [
        "pkg/a/lib/a.dart",
        "pkg/a/lib/src/deep/x.dart",
        "pkg/a/lib/inner/lib/i.dart",
        "pkg/a/lib/inner/x.dart",
        "pkg/a/test/a_test.dart",
        "pkg/b/lib/b.dart",
        "lib/main.dart",
        "lib/src/lib/x.dart",
        "other/lib/x.dart",
        "pkg/ab/lib/x.dart",
        "x.dart",
    ]
    for reason, pkgs in package_sets.items():
        index = package_prefix_index(pkgs)
        for path in paths:
            asserts.equals(
                env,
                package_of_source(path, pkgs),
                package_of_indexed_source(path, index),
                "%s: %s resolves as package_of_source does" % (reason, path),
            )
    return unittest.end(env)

def _duplicated_source_lazy_edges_test_impl(ctx):
    env = unittest.begin(ctx)
    calls = []

    def edges():
        calls.append(True)
        return [("//x:top", "//x:base")]

    asserts.equals(
        env,
        None,
        duplicated_source(["t.dart"], [("//x:a", "a.dart"), ("//x:b", "b.dart"), ("//x:a", "a.dart")], edges),
        "distinct sources",
    )
    asserts.equals(env, 0, len(calls), "the edges are not read when every source has one owner")
    asserts.equals(
        env,
        None,
        duplicated_source([], [("//x:base", "s.dart"), ("//x:top", "s.dart")], edges),
        "a library and a dependency that both list the source",
    )
    asserts.equals(env, 1, len(calls), "the edges are read when a source has two owners")
    asserts.equals(
        env,
        "s.dart",
        duplicated_source([], [("//x:one", "s.dart"), ("//x:two", "s.dart")], depset([("//x:top", "//x:base")])),
        "two unrelated owners, with the edges as a depset",
    )
    return unittest.end(env)

def _split_without_direct_edge_test_impl(ctx):
    env = unittest.begin(ctx)

    # `a_base <- b <- a_top` with no edge from a_top to a_base. Every library
    # here reports `DartKernelCycleInfo.has_cross = False` (no package repeats
    # across any direct edge), yet the executable's scan sees package a split.
    asserts.true(
        env,
        has_cross_pkg_cycle(
            "",
            [_pkg("a", "pkg/a"), _pkg("b", "pkg/b")],
            owned = [
                ("//pkg/a:a_base", "pkg/a/lib/a_base.dart"),
                ("//pkg/b:b", "pkg/b/lib/b.dart"),
                ("//pkg/a:a_top", "pkg/a/lib/a_top.dart"),
            ],
            edges = [
                ("//pkg/b:b", "//pkg/a:a_base"),
                ("//pkg/a:a_top", "//pkg/b:b"),
            ],
            packages = [_pkg("a", "pkg/a"), _pkg("b", "pkg/b")],
            is_executable = True,
        ),
        "a package split with no direct edge between its parts is found by the scan",
    )
    own_a = dict(
        owned = [
            ("//pkg/a:a", "pkg/a/lib/a.dart"),
            ("//pkg/b:b", "pkg/b/lib/b.dart"),
            ("//pkg/c:c", "pkg/c/lib/c.dart"),
        ],
        packages = [_pkg("a", "pkg/a"), _pkg("b", "pkg/b"), _pkg("c", "pkg/c")],
        is_executable = True,
    )
    asserts.true(
        env,
        has_cross_pkg_cycle(
            "a",
            [_pkg("a", "pkg/a"), _pkg("b", "pkg/b"), _pkg("c", "pkg/c")],
            edges = [("//pkg/c:c", "//pkg/b:b"), ("//pkg/b:b", "//pkg/a:a")],
            **own_a
        ),
        "an executable of package a whose closure reaches a's library through another package",
    )
    asserts.false(
        env,
        has_cross_pkg_cycle(
            "a",
            [_pkg("a", "pkg/a"), _pkg("b", "pkg/b"), _pkg("c", "pkg/c")],
            edges = [("//pkg/c:c", "//pkg/b:b"), ("//pkg/a:a", "//pkg/b:b")],
            **own_a
        ),
        "an executable of package a whose library only depends on the others",
    )
    return unittest.end(env)

def _toolchain_kernel_files_fixture_impl(ctx):
    info = ctx.toolchains[EXEC_TOOLS_TOOLCHAIN].dart_sdk_info
    named = find_kernel_module_tools(info)

    # The same `DartSdkInfo` without the named fields: the search fallback.
    searched = find_kernel_module_tools(struct(
        dart = info.dart,
        compile_files = info.compile_files,
        runtime_files = info.runtime_files,
        version = info.version,
        module_compiler = info.module_compiler,
    ))
    if getattr(info, "kernel_module_files", None) == None:
        fail("the toolchain carries no kernel_module_files")
    if named == None or named != searched:
        fail("kernel_module_files disagree with the search: %s vs %s" % (named, searched))
    return [DefaultInfo()]

_toolchain_kernel_files_fixture = rule(
    implementation = _toolchain_kernel_files_fixture_impl,
    toolchains = [EXEC_TOOLS_TOOLCHAIN],
)

def _toolchain_kernel_files_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.true(env, analysistest.target_under_test(env) != None, "the toolchain's named files match the search")
    return analysistest.end(env)

_toolchain_kernel_files_test = analysistest.make(_toolchain_kernel_files_test_impl)

_package_prefix_index_test = unittest.make(_package_prefix_index_test_impl)
_duplicated_source_lazy_edges_test = unittest.make(_duplicated_source_lazy_edges_test_impl)
_split_without_direct_edge_test = unittest.make(_split_without_direct_edge_test_impl)
_duplicated_source_test = unittest.make(_duplicated_source_test_impl)
_duplicated_source_message_test = unittest.make(_duplicated_source_message_test_impl)
_modular_tools_off_test = unittest.make(_modular_tools_off_test_impl)
_has_cross_pkg_cycle_test = unittest.make(_has_cross_pkg_cycle_test_impl)
_unused_inputs_wiring_test = unittest.make(_unused_inputs_wiring_test_impl)
_worker_execution_requirements_test = unittest.make(_worker_execution_requirements_test_impl)

def kernel_test_suite(name):
    """Declares the modular kernel unit tests as one suite.

    Args:
      name: Name of the generated `test_suite`.
    """
    _dummy_dart_source(
        name = name + "_binary_main",
        tags = ["manual"],
    )
    dart_binary(
        name = name + "_modular_binary_fixture",
        compile_mode = "kernel",
        main = ":" + name + "_binary_main",
        deps = ["//dart/tests/shape_fixture:shape_fixture_lib"],
        tags = ["manual"],
    )
    _modular_kernel_binary_test(
        name = name + "_modular_binary_test",
        target_under_test = ":" + name + "_modular_binary_fixture",
        size = "small",
    )
    dart_binary(
        name = name + "_non_modular_binary_fixture",
        compile_mode = "kernel",
        modular_kernel = False,
        main = ":" + name + "_binary_main",
        deps = ["//dart/tests/shape_fixture:shape_fixture_lib"],
        tags = ["manual"],
    )
    _non_modular_kernel_binary_test(
        name = name + "_non_modular_binary_test",
        target_under_test = ":" + name + "_non_modular_binary_fixture",
        size = "small",
    )
    dart_binary(
        name = "test_runner",
        compile_mode = "kernel",
        modular_kernel = False,
        main = ":" + name + "_binary_main",
        deps = ["//dart/tests/shape_fixture:shape_fixture_lib"],
        tags = ["manual"],
    )
    _user_test_runner_embeds_sources_test(
        name = name + "_user_test_runner_embeds_sources_test",
        target_under_test = ":test_runner",
        size = "small",
    )
    dart_test_runner_main(
        name = name + "_generated_runner_main",
        tags = ["manual"],
    )
    dart_binary(
        name = name + "_generated_runner_binary",
        compile_mode = "kernel",
        modular_kernel = False,
        main = ":" + name + "_generated_runner_main",
        deps = ["//dart/tests/shape_fixture:shape_fixture_lib"],
        tags = ["manual"],
    )
    _generated_test_runner_omits_sources_test(
        name = name + "_generated_test_runner_omits_sources_test",
        target_under_test = ":" + name + "_generated_runner_binary",
        size = "small",
    )
    dart_test(
        name = name + "_dart_test_fixture",
        main = ":" + name + "_binary_main",
        deps = ["//dart/tests/shape_fixture:shape_fixture_lib"],
        tags = ["manual"],
    )
    _test_modular_product_test(
        name = name + "_test_modular_product_test",
        target_under_test = ":" + name + "_dart_test_fixture",
        size = "small",
    )
    _binary_whole_program_product_test(
        name = name + "_binary_whole_program_product_test",
        target_under_test = ":" + name + "_non_modular_binary_fixture",
        size = "small",
    )
    _library_in_test_product_test(
        name = name + "_library_in_test_product_test",
        target_under_test = "//dart/tests/shape_fixture:shape_fixture_lib",
        expect_product = False,
        size = "small",
    )
    _library_in_binary_product_test(
        name = name + "_library_in_binary_product_test",
        target_under_test = "//dart/tests/shape_fixture:shape_fixture_lib",
        expect_product = True,
        size = "small",
    )
    dart_binary(
        name = "kernel_module",
        compile_mode = "kernel",
        main = ":" + name + "_binary_main",
        deps = ["//dart/tests/shape_fixture:shape_fixture_lib"],
        tags = ["manual"],
    )
    _modular_kernel_binary_test(
        name = name + "_user_kernel_module_modular_test",
        target_under_test = ":kernel_module",
        size = "small",
    )
    dart_binary(
        name = "kernel_link",
        compile_mode = "kernel",
        main = ":" + name + "_binary_main",
        deps = ["//dart/tests/shape_fixture:shape_fixture_lib"],
        tags = ["manual"],
    )
    _modular_kernel_binary_test(
        name = name + "_user_kernel_link_modular_test",
        target_under_test = ":kernel_link",
        size = "small",
    )
    _unseeded_base_kmods_fixture(
        name = name + "_unseeded_base_kmods_fixture",
        tags = ["manual"],
    )
    _unseeded_base_kmods_intersection_test(
        name = name + "_unseeded_base_kmods_intersection_test",
        target_under_test = ":" + name + "_unseeded_base_kmods_fixture",
        size = "small",
    )
    _toolchain_kernel_files_fixture(
        name = name + "_toolchain_kernel_files_fixture",
        tags = ["manual"],
    )
    _toolchain_kernel_files_test(
        name = name + "_toolchain_kernel_files_test",
        target_under_test = ":" + name + "_toolchain_kernel_files_fixture",
        size = "small",
    )
    _cross_pkg_cycle_inputs_test(
        name = name + "_cross_pkg_cycle_inputs_test",
        target_under_test = "//dart/tests/cross_pkg_cycle_fixture:app_modular",
        size = "small",
    )
    _entry_unused_inputs_test(
        name = name + "_entry_unused_inputs_test",
        target_under_test = ":" + name + "_modular_binary_fixture",
        size = "small",
    )
    _library_unused_inputs_test(
        name = name + "_library_unused_inputs_test",
        target_under_test = "//dart/tests/shape_fixture:shape_fixture_lib",
        size = "small",
    )
    _library_digests_test(
        name = name + "_library_digests_test",
        target_under_test = "//dart/tests/part_sources_fixture/same_pkg:part_lib",
        size = "small",
    )
    _outline_publish_test(
        name = name + "_outline_publish_test",
        target_under_test = "//dart/tests/part_sources_fixture/same_pkg:part_lib",
        size = "small",
    )
    _closed_outline_test(
        name = name + "_closed_outline_test",
        target_under_test = "//dart/tests/closed_outline_fixture:top",
        closed = True,
        size = "small",
    )
    _open_outline_test(
        name = name + "_open_outline_test",
        target_under_test = "//dart/tests/closed_outline_fixture:top",
        closed = False,
        size = "small",
    )
    _part_sources_inputs_test(
        name = name + "_part_sources_inputs_test",
        target_under_test = "//dart/tests/part_sources_fixture/same_pkg:part_lib",
        size = "small",
    )
    small_unittest_suite(
        name + "_unit",
        _root_path_test,
        _multi_root_uri_test,
        _multi_root_uri_custom_scheme_test,
        _entry_source_uri_test,
        _entry_source_uri_custom_scheme_test,
        _library_source_uri_test,
        _package_config_test,
        _package_config_custom_scheme_test,
        _packages_consistent_test,
        _first_per_package_test,
        _recipes_test,
        _duplicated_source_test,
        _duplicated_source_message_test,
        _duplicated_source_lazy_edges_test,
        _package_prefix_index_test,
        _split_without_direct_edge_test,
        _modular_tools_off_test,
        _has_cross_pkg_cycle_test,
        _unused_inputs_wiring_test,
        _worker_execution_requirements_test,
    )
    native.test_suite(
        name = name,
        tests = [
            ":" + name + "_unit",
            ":" + name + "_modular_binary_test",
            ":" + name + "_non_modular_binary_test",
            ":" + name + "_library_in_binary_product_test",
            ":" + name + "_library_in_test_product_test",
            ":" + name + "_binary_whole_program_product_test",
            ":" + name + "_test_modular_product_test",
            ":" + name + "_user_test_runner_embeds_sources_test",
            ":" + name + "_generated_test_runner_omits_sources_test",
            ":" + name + "_user_kernel_module_modular_test",
            ":" + name + "_user_kernel_link_modular_test",
            ":" + name + "_unseeded_base_kmods_intersection_test",
            ":" + name + "_cross_pkg_cycle_inputs_test",
            ":" + name + "_toolchain_kernel_files_test",
            ":" + name + "_entry_unused_inputs_test",
            ":" + name + "_library_unused_inputs_test",
            ":" + name + "_library_digests_test",
            ":" + name + "_closed_outline_test",
            ":" + name + "_open_outline_test",
            ":" + name + "_part_sources_inputs_test",
            "//dart/tests/cross_pkg_cycle_fixture:cross_pkg_cycle_test",
            "//dart/tests/legacy_mixin_fixture:legacy_mixin_test",
            "//dart/tests/defines_fixture:test_defines_test",
            "//dart/tests/defines_fixture:modular_comma_defines_test",
            "//dart/tests/part_sources_fixture:part_sources_test",
        ],
    )
