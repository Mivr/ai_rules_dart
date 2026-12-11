"""Tests that `dart_analyze` keeps analyzer summaries out of the `default` output group.

An aspect's `default` group is built for every top-level target the aspect is
attached to, so summaries there are built by every `--aspects=` build.
"""

load("@rules_testing//lib:analysis_test.bzl", "analysis_test")
load("@rules_testing//lib:truth.bzl", "matching")
load("@rules_testing//lib:util.bzl", "util")
load("//dart/private:dart_analyze_aspect.bzl", "dart_analyze")

visibility(["//dart/..."])

def _probe_impl(ctx):
    groups = ctx.attr.dep[OutputGroupInfo]
    names = sorted([g for g in dir(groups) if g != "to_json" and g != "to_proto"])
    return [
        DefaultInfo(),
        _ProbeInfo(
            groups = names,
            default = [f.basename for f in groups.default.to_list()] if hasattr(groups, "default") else [],
            summaries = [f.basename for f in groups.dart_analyzer_summaries.to_list()] if hasattr(groups, "dart_analyzer_summaries") else [],
        ),
    ]

_ProbeInfo = provider(doc = "Output groups the aspect returned.", fields = ["groups", "default", "summaries"])

_probe = rule(
    implementation = _probe_impl,
    attrs = {"dep": attr.label(aspects = [dart_analyze])},
)

def _no_default_impl(env, target):
    info = target[_ProbeInfo]
    env.expect.that_collection(info.default).has_size(0)
    env.expect.that_collection(info.summaries).contains_predicate(
        matching.custom("is a summary", lambda b: b.endswith(".sum")),
    )

def analyze_summary_group_test_suite(name):
    """Declares the summary output group tests.

    Args:
      name: Suite name.
    """
    util.helper_target(
        _probe,
        name = name + "_probe",
        dep = "//dart/tests/analyze_mode_parity_fixture/consumer",
    )
    analysis_test(
        name = name,
        impl = _no_default_impl,
        target = name + "_probe",
    )
