"""The files of a project's test tree, as a test macro globs them in its own package."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//dart/private:project_defaults.bzl", "project_test_tree")

visibility(["//dart/tests/..."])

def _project_tree_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, [
        "test/deep/deep.txt",
        "test/fixtures/greeting.txt",
        "test/fixtures/two words.txt",
        "test/top.json",
    ], ctx.attr.test_data, "fixtures: not Dart, not hidden, not under failures/, not in a subpackage")
    asserts.equals(env, [
        "flutter_test_config.dart",
        "test/deep/flutter_test_config.dart",
    ], ctx.attr.test_configs, "the configs at the root and under test/, not under failures/")
    asserts.equals(env, [], ctx.attr.unlabelable)
    return unittest.end(env)

_project_tree_test = unittest.make(_project_tree_test_impl, attrs = {
    "test_configs": attr.string_list(),
    "test_data": attr.string_list(),
    "unlabelable": attr.string_list(),
})

def project_tree_test(name):
    """Checks what `project_test_tree` finds in the calling package.

    Args:
      name: The test's name.
    """
    tree = project_test_tree("flutter_test_config.dart")
    _project_tree_test(
        name = name,
        test_data = tree.test_data,
        test_configs = tree.test_configs,
        unlabelable = tree.unlabelable,
    )
