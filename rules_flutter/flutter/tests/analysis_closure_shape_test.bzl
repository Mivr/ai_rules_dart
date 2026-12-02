"""The provider shapes rules_dart's summary aspect reads as complete.

rules_dart's `dart_analyzer_summary` hands a summary on as `complete`, which is
what lets lint skip its walks of every closure above it, only when it can tell
which walked edges a target's `DartInfo` merged (`summary_closure_deps`). Two
rules_flutter shapes rely on how it tells, and these tests pin them:

  * `flutter_library` and `flutter_plugin` walk `_sky_engine` for analysis
    alone. Their `DartAnalyzableInfo` merges exactly their `DartInfo`'s
    dependencies plus `_sky_engine`, which is how the aspect knows that edge is
    analysis-only.
  * A merged pub cycle's member target returns the merged library's `DartInfo`
    unchanged, which is how the aspect knows the member adds nothing to it.

`//dart/tests/summary_closure_fixture` in rules_dart checks that the aspect
reads both shapes as complete.
"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@rules_dart//dart:providers.bzl", "DartAnalyzableInfo", "DartInfo")

visibility(["//flutter/tests/..."])

def _analysis_only_sky_engine_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    merged = list(target[DartInfo].closure_facts.merged)
    analyzed = list(target[DartAnalyzableInfo].dart_info.closure_facts.merged)
    extra = [label for label in analyzed if label not in merged]
    asserts.equals(env, 1, len(extra), "the analyzer closure adds one edge to `DartInfo`'s: %s" % extra)
    asserts.true(
        env,
        extra and extra[0].endswith("sky_engine"),
        "the analysis-only edge is `_sky_engine`, got %s" % extra,
    )
    asserts.equals(env, [], [label for label in merged if label not in analyzed], "the analyzer closure keeps every `DartInfo` edge")
    return analysistest.end(env)

analysis_only_sky_engine_test = analysistest.make(_analysis_only_sky_engine_impl)

def _forwards_library_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    asserts.true(
        env,
        target[DartInfo] == ctx.attr.library[DartInfo],
        "%s returns %s's `DartInfo` unchanged" % (target.label, ctx.attr.library.label),
    )
    return analysistest.end(env)

forwards_library_test = analysistest.make(
    _forwards_library_impl,
    attrs = {
        "library": attr.label(mandatory = True, providers = [DartInfo], doc = "The library whose `DartInfo` is forwarded."),
    },
)

def analysis_closure_shape_test_suite(name):
    """Declares the provider-shape tests.

    Args:
        name: The test_suite name.
    """
    analysis_only_sky_engine_test(
        name = name + "_library",
        target_under_test = "//flutter/tests/analyze_fixture",
    )
    analysis_only_sky_engine_test(
        name = name + "_plugin",
        target_under_test = "//flutter/tests/analyze_plugin_fixture",
    )
    forwards_library_test(
        name = name + "_scc_member",
        library = "//flutter/tests/scc_module_fixture:merged",
        target_under_test = "//flutter/tests/scc_module_fixture:member_a",
    )
    native.test_suite(
        name = name,
        tests = [name + "_library", name + "_plugin", name + "_scc_member"],
    )
