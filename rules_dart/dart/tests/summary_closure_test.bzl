"""Whether a summary is `complete` across analysis-only edges and forwarding wrappers.

`DartAnalyzerSummaryInfo.complete` is what lets `dart_analyze` and the summary
aspect skip their walks of a closure. Three target shapes in a Flutter workspace
used to lose it for themselves and for every target above them:

  * A Flutter library or plugin. Its `_sky_engine` edge reaches the analyzer
    alone: `DartAnalyzableInfo` merges it and `DartInfo` does not.
    `analysis_only_library` below has that shape.
  * A merged pub dependency cycle's member target. It returns the merged
    library's `DartInfo` as its own, and it has `_sky_engine` too.
    `forwarding_member` below has that shape.
  * `package:test`'s `dart_test_package`. It returns its `test_library`'s
    `DartInfo` as its own.

The rules here state those shapes with the public constructors, as rules_flutter
does, so rules_dart tests the summary aspect against them on its own.
"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//dart:providers.bzl", "DartInfo")
load(
    "//dart:utils.bzl",
    "dart_analyzable_info",
    "dart_analyzable_info_with_package",
    "dart_info",
    "dart_package_identity",
)
load("//dart/private:dart_analyzer_summary.bzl", "DartAnalyzerSummaryInfo", "dart_analyzer_summary")
load(":summaries_flag_test_lib.bzl", "SUMMARIES_FLAG")

visibility(["//dart/..."])

_SKY_ENGINE = Label("//dart/tests/analyzer_summary_fixture/flutter:sky_engine")

def _analysis_only_library_impl(ctx):
    """A library whose analyzer closure adds `_sky_engine` to its `DartInfo` closure."""
    package = dart_package_identity(
        package_name = ctx.attr.package_name,
        lib_root = ctx.label.package + "/" + ctx.attr.root,
        language_version = "3.11",
    )
    return [
        DefaultInfo(files = depset(ctx.files.srcs)),
        dart_info(label = ctx.label, package = package, deps = ctx.attr.deps, srcs = ctx.files.srcs),
        dart_analyzable_info_with_package(
            label = ctx.label,
            package = package,
            deps = ctx.attr.deps + [ctx.attr._sky_engine],
            package_srcs = ctx.files.srcs,
        ),
    ]

analysis_only_library = rule(
    implementation = _analysis_only_library_impl,
    attrs = {
        "deps": attr.label_list(providers = [DartInfo], doc = "The library's dependencies."),
        "package_name": attr.string(mandatory = True, doc = "The package the library owns."),
        "root": attr.string(mandatory = True, doc = "The package root, relative to the BUILD file."),
        "srcs": attr.label_list(allow_files = [".dart"], doc = "The package's `lib/` sources."),
        "_sky_engine": attr.label(default = _SKY_ENGINE, providers = [DartInfo]),
    },
    doc = "A `flutter_library`'s shape: `_sky_engine` reaches `DartAnalyzableInfo` alone.",
)

def _forwarding_member_impl(ctx):
    """Returns the merged library's `DartInfo` as its own, as a cycle member's target does."""
    library = ctx.attr.library
    return [
        library[DefaultInfo],
        library[DartInfo],
        dart_analyzable_info(deps = [library, ctx.attr._sky_engine]),
    ]

forwarding_member = rule(
    implementation = _forwarding_member_impl,
    attrs = {
        "deps": attr.label_list(providers = [DartInfo], doc = "The edges leaving the cycle."),
        "library": attr.label(mandatory = True, providers = [DartInfo], doc = "The merged library."),
        "_sky_engine": attr.label(default = _SKY_ENGINE, providers = [DartInfo]),
    },
    doc = "A `flutter_pub_scc_member_target`'s shape.",
)

def _summary_complete_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    summary = target[DartAnalyzerSummaryInfo]
    asserts.equals(
        env,
        ctx.attr.expect_complete,
        summary.complete,
        "%s: whether the summary covers the whole closure" % target.label,
    )
    covered = [k.split("|")[0] for k in summary.packages.to_list()]
    for name in ctx.attr.expect_covered:
        asserts.true(env, name in covered, "%s: package %s is not covered; covered: %s" % (target.label, name, covered))
    for name in ctx.attr.expect_uncovered:
        asserts.false(env, name in covered, "%s: package %s is covered; covered: %s" % (target.label, name, covered))
    if ctx.attr.expect_complete and ctx.attr.expect_deps_complete:
        asserts.true(
            env,
            summary.deps_complete != None,
            "%s: the dependencies' summaries cover the closure, so `deps_complete` is set" % target.label,
        )
    return analysistest.end(env)

summary_complete_test = analysistest.make(
    _summary_complete_test_impl,
    attrs = {
        "expect_complete": attr.bool(mandatory = True, doc = "The expected `complete`."),
        "expect_covered": attr.string_list(doc = "Package names expected in `packages`."),
        "expect_deps_complete": attr.bool(
            default = True,
            doc = "With `expect_complete`, whether `deps_complete` is expected too. A wrapper over its dependency's library has none.",
        ),
        "expect_uncovered": attr.string_list(doc = "Package names expected absent from `packages`."),
    },
    config_settings = {SUMMARIES_FLAG: True},
    extra_target_under_test_aspects = [dart_analyzer_summary],
)
