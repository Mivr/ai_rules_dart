"""Analysis test: one SDK summary for a lock's `build_runner`, whatever closure reaches it.

`dart_build_runner` reaches its runner through an exec edge, which keeps the
Dart settings of the closure above it: a test's `dart.vm.product` and its
`defines`. The runner itself resets them (`dart_binary`'s `exec_tool_reset`),
and so must the SDK summary and the tool bundle, or each test configuration
builds the summary once more and the one runner worker is handed a summary at
each configuration's path. The test reaches one generated file on its own and
through a test with `defines`, and wants one summary path, in the plain exec
configuration.
"""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

visibility(["//dart/tests/..."])

_FIXTURE = "//dart/tests/build_runner_config_fixture"

_SummariesInfo = provider(doc = "The SDK summaries `DartBuildRunner` actions read.", fields = ["paths"])

def _summaries_aspect_impl(target, ctx):
    paths = []
    for action in target.actions:
        if action.mnemonic == "DartBuildRunner":
            paths.extend([f.path for f in action.inputs.to_list() if f.path.endswith(".sum")])
    below = [
        d[_SummariesInfo].paths
        for attr in ("deps", "srcs")
        for d in getattr(ctx.rule.attr, attr, [])
        if type(d) == "Target" and _SummariesInfo in d
    ]
    return [_SummariesInfo(paths = depset(paths, transitive = below))]

_summaries_aspect = aspect(implementation = _summaries_aspect_impl, attr_aspects = ["deps", "srcs"])

def _collect_impl(ctx):
    return [_SummariesInfo(paths = depset(transitive = [t[_SummariesInfo].paths for t in ctx.attr.targets]))]

_collect = rule(
    implementation = _collect_impl,
    attrs = {"targets": attr.label_list(aspects = [_summaries_aspect])},
)

def _one_summary_test_impl(ctx):
    env = analysistest.begin(ctx)
    paths = sorted(analysistest.target_under_test(env)[_SummariesInfo].paths.to_list())
    asserts.equals(env, 1, len(paths), "one SDK summary for every configuration, got %s" % paths)
    for path in paths:
        asserts.false(env, "-ST-" in path, "%s: the summary must be built in the plain exec configuration" % path)
    return analysistest.end(env)

_one_summary_test = analysistest.make(_one_summary_test_impl)

def build_runner_config_test_suite(name):
    """One SDK summary for a generated file reached on its own and through a test with `defines`.

    Args:
        name: The test suite name.
    """
    _collect(
        name = name + "_collect",
        targets = [_FIXTURE + ":gen", _FIXTURE + ":test_defines"],
        testonly = True,
        tags = ["manual"],
    )
    _one_summary_test(name = name + "_one_summary", target_under_test = ":" + name + "_collect", size = "small")
    native.test_suite(name = name, tests = [":" + name + "_one_summary"])
