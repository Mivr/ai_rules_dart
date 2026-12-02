"""The project index's `index.bzl`: one file of names and versions, loading nothing.

Every project's entry is written into the one file, so a BUILD file that
loads the index waits for one repository, not one per project, and the file
holds what the pubspecs say (name, language version, licence), never a
directory listing.
"""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//dart/pub/private:project.bzl", "index_bzl", "project_struct")

visibility(["//dart/..."])

def _index_bzl_test_impl(ctx):
    env = unittest.begin(ctx)
    text = index_bzl({
        "packages/b": project_struct(struct(name = "b", language_version = "3.6", license = "")),
        "": project_struct(struct(name = "root", language_version = "3.11", license = "LICENSE"), "    extra = [],\n"),
    }, "a test")
    asserts.false(env, "load(" in text, "the index loads nothing: " + text)
    asserts.equals(env, [
        '"""Each project of the main repository, by Bazel package (a test)."""',
        "",
        "PROJECTS = {",
        '    "": struct(',
        '        name = "root",',
        '        language_version = "3.11",',
        '        license = "LICENSE",',
        "        extra = [],",
        "    ),",
        '    "packages/b": struct(',
        '        name = "b",',
        '        language_version = "3.6",',
        '        license = "",',
        "    ),",
        "}",
        "",
    ], text.split("\n"))
    return unittest.end(env)

_index_bzl_test = unittest.make(_index_bzl_test_impl)

def project_index_test_suite(name):
    """Tests the text of the project index.

    Args:
        name: The test suite name.
    """
    unittest.suite(name, _index_bzl_test)
