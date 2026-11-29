"""Unit tests for the stand-in a spoke writes for a refused Apple side."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load(
    "//flutter/private:flutter_pub_apple_unbuildable.bzl",
    "tool_configuration_public",
    "unbuildable_apple_bzl",
)
load("//flutter/tests:test_suite.bzl", "small_unittest_suite")

visibility(["//flutter/tests/..."])

# The stand-in as rules_flutter 0.33.0 writes it.
_RELEASED = '''\
"""Stands in for the Apple side of a plugin that cannot be read."""

def _flutter_apple_plugin_unbuildable_impl(ctx):
    fail(ctx.attr.message)

flutter_apple_plugin_unbuildable = rule(
    implementation = _flutter_apple_plugin_unbuildable_impl,
    attrs = {"message": attr.string(mandatory = True)},
    doc = "Fails analysis with `message`: an Apple build of the plugin reaches it, no other build does.",
)
'''

def _public_versions_test_impl(ctx):
    env = unittest.begin(ctx)
    for version in ("9.1.0", "9.1.0rc1", "9.3.0", "9.10.2", "8.7.0", "8.9.1", "10.0.0", "10.0.0-pre.20260329.2", "10.0.0-pre.20260401.1", "10.1.0", "11.0.0"):
        asserts.true(env, tool_configuration_public(version), version + " has the call as public API")
    return unittest.end(env)

_public_versions_test = unittest.make(_public_versions_test_impl)

def _private_versions_test_impl(ctx):
    env = unittest.begin(ctx)
    for version in ("9.0.0", "9.0.2", "9.0.2rc1", "9.1.0-pre.20260101.1", "8.6.0", "8.0.0", "7.6.1", "10.0.0-pre.20260329.1", "10.0.0-pre.20260101.3", "", "development version", "9.1"):
        asserts.false(env, tool_configuration_public(version), repr(version) + " does not")
    return unittest.end(env)

_private_versions_test = unittest.make(_private_versions_test_impl)

def _not_public_writes_the_released_stand_in_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, _RELEASED, unbuildable_apple_bzl(False))
    return unittest.end(env)

_not_public_writes_the_released_stand_in_test = unittest.make(_not_public_writes_the_released_stand_in_test_impl)

def _public_passes_in_tools_only_test_impl(ctx):
    env = unittest.begin(ctx)
    text = unbuildable_apple_bzl(True)
    asserts.true(env, "    if ctx.configuration.is_tool_configuration():\n        return [CcInfo()]\n    fail(ctx.attr.message)\n" in text)
    asserts.true(env, 'load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")' in text)
    asserts.equals(env, _RELEASED.partition("def ")[0], text.partition("load(")[0])
    asserts.equals(env, _RELEASED.partition("\nflutter_apple_plugin_unbuildable = ")[2], text.partition("\nflutter_apple_plugin_unbuildable = ")[2])
    return unittest.end(env)

_public_passes_in_tools_only_test = unittest.make(_public_passes_in_tools_only_test_impl)

def flutter_pub_apple_unbuildable_test_suite(name):
    """Declares the stand-in's unit tests.

    Args:
        name: The suite name.
    """
    small_unittest_suite(
        name,
        _public_versions_test,
        _private_versions_test,
        _not_public_writes_the_released_stand_in_test,
        _public_passes_in_tools_only_test,
    )
