"""Tests of analyzer-summary mode: covered packages, mode selection, and gate.

`dart_analyze`'s summary mode analyzes a target from summaries only when every
package in its closure is covered (`_summaries_ready`). A package is covered
when a summary covers it. An opaque `srcs_dir` library has no summary, so its
package must be left uncovered; otherwise a dependent would be analyzed against
a summary that does not exist.

Flutter's `sky_engine` (`lib/_embedder.yaml`) builds an embedder SDK summary
that adds `dart:ui` to the SDK summary, so `sky_engine` and the targets above it
are covered and analyzed from summaries. A non-`sky_engine` package with a
`lib/_embedder.yaml` has no embedder SDK summary, so its closure is analyzed
from source.

The summary and mode tests set `//dart:analyzer_summaries` explicitly where
they need it, and `default_mode_test` leaves it at its default, so the default
is itself tested. The version gate is a function, tested directly.
"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts", "unittest")
load("//dart/private:dart_analyze_aspect.bzl", "DartAnalysisModeInfo", "dart_analyze")
load(
    "//dart/private:dart_analyzer_summary.bzl",
    "DartAnalyzerSummaryInfo",
    "analyzer_summaries_supported",
    "dart_analyzer_summary",
)
load(":small_suite.bzl", "small_unittest_suite")
load(
    ":summaries_flag_test_lib.bzl",
    "SUMMARIES_FLAG",
    "effective_summaries_expected",
    "summaries_flag_test_kwargs",
)

visibility(["//dart/..."])

def _summary_packages_test_impl(ctx):
    """Checks which package names are covered by `DartAnalyzerSummaryInfo`."""
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    covered = [k.split("|")[0] for k in target[DartAnalyzerSummaryInfo].packages.to_list()]
    for name in ctx.attr.expect_covered:
        asserts.true(
            env,
            name in covered,
            "%s: package %s is not covered; covered: %s" % (target.label, name, covered),
        )
    for name in ctx.attr.expect_uncovered:
        asserts.false(
            env,
            name in covered,
            "%s: package %s is covered, but it has no summary; covered: %s" % (target.label, name, covered),
        )
    return analysistest.end(env)

summary_packages_test = analysistest.make(
    _summary_packages_test_impl,
    attrs = {
        "expect_covered": attr.string_list(
            doc = "Package names expected in `DartAnalyzerSummaryInfo.packages`.",
        ),
        "expect_uncovered": attr.string_list(
            doc = "Package names expected absent from `DartAnalyzerSummaryInfo.packages`.",
        ),
    },
    config_settings = {SUMMARIES_FLAG: True},
    extra_target_under_test_aspects = [dart_analyzer_summary],
)

def _summary_file_test_impl(ctx):
    """Checks whether `target_under_test` produces a summary of its own."""
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    summary = target[DartAnalyzerSummaryInfo].summary
    has_summary = summary != None
    asserts.equals(
        env,
        ctx.attr.expect_summary,
        has_summary,
        "%s: whether the target builds a summary of its own" % target.label,
    )
    digest = target[DartAnalyzerSummaryInfo].digest
    asserts.equals(
        env,
        has_summary,
        digest != None,
        "%s: a target with a summary has a digest of it, and one without has none" % target.label,
    )
    if has_summary and digest != None:
        asserts.true(
            env,
            digest.basename.endswith(".summary.digest"),
            "%s: the digest is named `<name>.summary.digest`, got %s" % (target.label, digest.basename),
        )

        asserts.equals(
            env,
            summary.dirname,
            digest.dirname,
            "%s: the digest sits beside the summary it digests" % target.label,
        )
    if has_summary:
        # The action writes the list of dependency summaries it did not read, which Bazel
        # takes out of the action's inputs, so an edit of one of them does not rerun it.
        actions = [a for a in analysistest.target_actions(env) if a.mnemonic == "DartAnalyzerSummary"]
        asserts.true(env, len(actions) == 1, "%s: one DartAnalyzerSummary action, got %d" % (target.label, len(actions)))
        for action in actions:
            listed = [o.basename for o in action.outputs.to_list() if o.basename.endswith(".summary.unused_inputs")]
            asserts.equals(
                env,
                [summary.basename[:-len(".sum")] + ".summary.unused_inputs"],
                listed,
                "%s: the summary action writes its unused-inputs list" % target.label,
            )
    checks = depset([summary] if summary != None else [])
    return analysistest.end(env) + [OutputGroupInfo(_validation = checks, dart_analyze = checks)]

# Whether a target builds a summary of its own.
summary_file_test = analysistest.make(
    _summary_file_test_impl,
    attrs = {
        "expect_summary": attr.bool(
            doc = "Whether `DartAnalyzerSummaryInfo.summary` must be non-None.",
            mandatory = True,
        ),
    },
    config_settings = {SUMMARIES_FLAG: True},
    extra_target_under_test_aspects = [dart_analyzer_summary],
)

def _analysis_mode_test_impl(ctx):
    """Checks `DartAnalysisModeInfo.summaries` against the expected mode."""
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    expected = effective_summaries_expected(ctx)
    asserts.equals(
        env,
        expected,
        target[DartAnalysisModeInfo].summaries,
        "%s: whether `dart_analyze` read dependency summaries" % target.label,
    )
    groups = target[OutputGroupInfo] if OutputGroupInfo in target else None
    checks = depset(transitive = [
        getattr(groups, g)
        for g in ["dart_analyze", "dart_format"]
        if groups != None and hasattr(groups, g)
    ])
    return analysistest.end(env) + [OutputGroupInfo(_validation = checks, dart_analyze = checks)]

def _analysis_mode_test(flag, use_flag = False):
    """Returns an analysis-mode test whose `//dart:analyzer_summaries` is `flag`, or the default for None."""
    return analysistest.make(
        _analysis_mode_test_impl,
        **summaries_flag_test_kwargs(flag, dart_analyze, use_flag)
    )

# The mode `dart_analyze` checks a target in, with the flag at its default, on,
# and off. The default is the one a user gets, so it is the one that must be on;
# when a command line overrides it, the test follows the effective value.
default_mode_test = _analysis_mode_test(None, use_flag = True)
summaries_on_mode_test = _analysis_mode_test(True)
summaries_off_mode_test = _analysis_mode_test(False)

def _version_gate_test_impl(ctx):
    """Verifies `analyzer_summaries_supported` across SDK version strings."""
    env = unittest.begin(ctx)
    for version, expected in [
        ("3.11.0", False),
        ("3.12.2", False),
        ("3.12.9", False),
        ("3.13.0", True),
        ("3.13.5", True),
        ("3.13.5-dev.1.0", True),
        ("3.14.0", True),
        ("3.14.0-1.0.dev", True),
        ("3.14.2", True),
        ("3.15.0", False),
        ("3.15.0-1.0.dev", False),
        ("4.0.0", False),
        ("", False),
        ("3", False),
        ("latest", False),
    ]:
        asserts.equals(
            env,
            expected,
            analyzer_summaries_supported(version),
            "analyzer_summaries_supported(%r)" % version,
        )
    return unittest.end(env)

_version_gate_test = unittest.make(_version_gate_test_impl)

def analyzer_summary_test_suite(name):
    """Declares the unit tests of the summary-mode version gate.

    Args:
      name: Name of the generated `test_suite`.
    """
    small_unittest_suite(name, _version_gate_test)
