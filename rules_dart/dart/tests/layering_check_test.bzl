"""Analysis tests for the strict-layering check (`dart_import_check_aspect`).

The fixture in `layering_check_fixture/` has `user` depend on `mid`, which
depends on `leaf`, with `user` importing `package:leaf`. The tests pin what the
check's actions read and write, not that they fail: building `:user` is the
failing case, covered by `e2e/layering_check`.
"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//dart:providers.bzl", "DartImportCheckInfo", "DartInfo")
load("//dart/private:dart_import_check.bzl", "dart_import_check_aspect")

LayeringActionsInfo = provider(
    doc = "The actions registered for a target, as an aspect sees them.",
    fields = {"actions": "list[Action]: `target.actions` after `dart_import_check_aspect` ran."},
)

def _actions_aspect_impl(target, _ctx):
    """Exposes `target.actions` as a provider."""
    return [LayeringActionsInfo(actions = target.actions)]

_actions_aspect = aspect(
    implementation = _actions_aspect_impl,
    requires = [dart_import_check_aspect],
    doc = "Exposes the actions registered on a target, which `analysistest.target_actions` hides from aspects.",
)

def _flag_values(argv, flag):
    """The values that follow each occurrence of `flag` in `argv`."""
    return [argv[i + 1] for i in range(len(argv) - 1) if argv[i] == flag]

def _check_actions(env):
    """The `DartImportCheck` actions the aspect registered on the target under test."""
    target = analysistest.target_under_test(env)
    return [a for a in target[LayeringActionsInfo].actions if a.mnemonic == "DartImportCheck"]

def _kernel_actions(env):
    """The `DartKernel` actions registered on the target under test."""
    target = analysistest.target_under_test(env)
    return [a for a in target[LayeringActionsInfo].actions if a.mnemonic == "DartKernel"]

def _assert_reads(env, ctx, action, what):
    """Checks that `action` reads `expect_srcs` and none of `forbid_srcs`."""
    inputs = [f.short_path for f in action.inputs.to_list()]
    for path in ctx.attr.expect_srcs:
        asserts.true(env, path in inputs, "%s is an input of the %s" % (path, what))
    for path in ctx.attr.forbid_srcs:
        asserts.true(env, path not in inputs, "%s, a dependency's source, is not an input of the %s" % (path, what))

def _action_test_impl(ctx):
    """Checks which sources the library's check and its module compile read."""
    env = analysistest.begin(ctx)

    # The check reads the library's own sources and no dependency's, so a
    # dependency edit re-runs no consumer's check. That it refuses a
    # transitive-only import is `e2e/layering_check`'s.
    actions = _check_actions(env)
    asserts.equals(env, 1, len(actions), "one DartImportCheck per checked library")
    if len(actions) == 1:
        _assert_reads(env, ctx, actions[0], "check")
        tool = [f for f in actions[0].inputs.to_list() if f.basename.startswith("import_check")]
        asserts.equals(env, 1, len(tool), "the check tool is an input: %s" % actions[0].inputs.to_list())

    # A module compile reads its own sources and no dependency's either: a
    # change in a dependency's source reaches it through that dependency's
    # compiled module.
    kernel_actions = _kernel_actions(env)
    asserts.equals(env, 1, len(kernel_actions), "one DartKernel action per checked library")
    if len(kernel_actions) == 1:
        _assert_reads(env, ctx, kernel_actions[0], "module compile")
    return analysistest.end(env)

layering_action_test = analysistest.make(
    _action_test_impl,
    attrs = {
        "expect_srcs": attr.string_list(doc = "Short paths that must be inputs."),
        "forbid_srcs": attr.string_list(doc = "Short paths that must not be inputs."),
    },
    extra_target_under_test_aspects = [dart_import_check_aspect, _actions_aspect],
)

def _optout_test_impl(ctx):
    """Checks that a target with the feature disabled runs no check."""
    env = analysistest.begin(ctx)
    asserts.equals(env, 0, len(_check_actions(env)), "a target with the feature disabled runs no check")
    kernel_actions = _kernel_actions(env)
    if len(kernel_actions) == 1:
        asserts.true(
            env,
            "--check-imports" not in kernel_actions[0].argv,
            "--check-imports is not passed when opted out: %s" % kernel_actions[0].argv,
        )
    return analysistest.end(env)

layering_optout_test = analysistest.make(
    _optout_test_impl,
    extra_target_under_test_aspects = [dart_import_check_aspect, _actions_aspect],
)

def _probe_impl(ctx):
    """Forwards the stamps the aspect collected on `deps`."""
    stamps = depset(transitive = [dep[DartImportCheckInfo].stamps for dep in ctx.attr.deps])
    return [
        DartImportCheckInfo(stamps = stamps),
        OutputGroupInfo(_validation = stamps),
    ]

layering_probe = rule(
    implementation = _probe_impl,
    attrs = {
        "deps": attr.label_list(
            doc = "Libraries the check aspect is applied to through this attribute.",
            providers = [DartInfo],
            aspects = [dart_import_check_aspect],
        ),
    },
    doc = "Applies `dart_import_check_aspect` through an attribute and forwards the stamps it collects.",
)

def _assert_no_module_stamp(env, stamps):
    """Checks that no stamp is a compiled module, which would build a VM module only to check imports."""
    modules = [f.basename for f in stamps if f.extension in ("kmod", "koutline", "raw", "dill")]
    asserts.equals(env, [], modules, "every stamp is a check's own output, never a compiled module")

def _probe_test_impl(ctx):
    """Checks the probe's stamp count and `_validation` group."""
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    stamps = target[DartImportCheckInfo].stamps.to_list()
    asserts.equals(env, ctx.attr.expect_stamps, len(stamps), "one stamp per library in the closure")
    _assert_no_module_stamp(env, stamps)
    asserts.true(env, len(target[OutputGroupInfo]._validation.to_list()) > 0, "_validation is non-empty")
    return analysistest.end(env)

layering_probe_test = analysistest.make(
    _probe_test_impl,
    attrs = {"expect_stamps": attr.int(doc = "The expected number of stamps.", mandatory = True)},
)

def _binary_test_impl(ctx):
    """Checks an executable's `_validation` group and its own check action."""
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    validation = target[OutputGroupInfo]._validation.to_list()
    asserts.equals(env, ctx.attr.expect_stamps, len(validation), "the executable's own stamp and one per library")
    _assert_no_module_stamp(env, validation)
    own_checks = [a for a in analysistest.target_actions(env) if a.mnemonic == "DartImportCheck"]
    asserts.equals(env, 1, len(own_checks), "the executable runs one check over its own sources")
    return analysistest.end(env)

layering_binary_test = analysistest.make(
    _binary_test_impl,
    attrs = {"expect_stamps": attr.int(doc = "The expected number of `_validation` stamps.", mandatory = True)},
)

def _library_import_check_test_impl(ctx):
    """Checks that a library's stamp is its own DartImportCheck's output, not its module."""
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    actions = _check_actions(env)
    asserts.equals(env, 1, len(actions), "a library with the check on registers one DartImportCheck")
    own = [f for a in actions for f in a.outputs.to_list()]
    stamps = target[DartImportCheckInfo].stamps.to_list()
    asserts.equals(env, [f.path for f in own], [f.path for f in stamps], "the library's stamp is its check's output")
    _assert_no_module_stamp(env, stamps)
    return analysistest.end(env)

library_import_check_test = analysistest.make(
    _library_import_check_test_impl,
    extra_target_under_test_aspects = [dart_import_check_aspect, _actions_aspect],
)

def _refused_test_impl(ctx):
    """Checks that every import check carries the refused libraries, and only then.

    An executable and a library check with `DartImportCheck` actions; a library's
    module compile runs the same check (`DartKernel` with `--check-imports`).
    """
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    checks = [a for a in analysistest.target_actions(env) if a.mnemonic == "DartImportCheck"]
    if LayeringActionsInfo in target:
        checks += _check_actions(env)
        checks += [a for a in _kernel_actions(env) if "--check-imports" in a.argv]
    asserts.true(env, len(checks) > 0, "the target runs an import check")
    for action in checks:
        asserts.equals(
            env,
            ctx.attr.expect_refused,
            _flag_values(action.argv, "--refused-library"),
            "refused libraries in argv: %s" % action.argv,
        )
    return analysistest.end(env)

_REFUSED_ATTRS = {"expect_refused": attr.string_list(doc = "The `--refused-library` values argv must carry, in order.")}

layering_refused_test = analysistest.make(
    _refused_test_impl,
    attrs = _REFUSED_ATTRS,
    extra_target_under_test_aspects = [dart_import_check_aspect, _actions_aspect],
)

layering_refused_set_test = analysistest.make(
    _refused_test_impl,
    attrs = _REFUSED_ATTRS,
    extra_target_under_test_aspects = [dart_import_check_aspect, _actions_aspect],
    config_settings = {str(Label("//dart:refused_dart_libraries")): ["dart:mirrors"]},
)

def _refused_bad_impl(ctx):
    """Checks that a malformed entry fails analysis, naming the setting and the entry."""
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, 'Bad entry "dart:Mirrors" in --')
    return analysistest.end(env)

layering_refused_bad_test = analysistest.make(
    _refused_bad_impl,
    expect_failure = True,
    config_settings = {str(Label("//dart:refused_dart_libraries")): ["dart:Mirrors"]},
)
