"""Tests of the `gen_snapshot` flags that link an AOT snapshot.

A macOS `dartaotruntime` of Dart 3.14 is killed on an `app-aot-elf` snapshot,
so a macOS host links a Mach-O dylib and every other host keeps ELF.
"""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//dart/private:snapshot_link.bzl", "snapshot_link_flags")
load(":small_suite.bzl", "small_unittest_suite")

visibility(["//dart/..."])

def _macho_test_impl(ctx):
    env = unittest.begin(ctx)
    flags = snapshot_link_flags("out/s.aot", True)
    asserts.equals(env, ["--snapshot_kind=app-aot-macho-dylib", "--macho=out/s.aot"], flags)
    asserts.false(env, "--snapshot_kind=app-aot-elf" in flags, "a macOS snapshot is not linked as ELF")
    return unittest.end(env)

def _elf_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, ["--snapshot_kind=app-aot-elf", "--elf=out/s.aot"], snapshot_link_flags("out/s.aot", False))
    return unittest.end(env)

_macho_test = unittest.make(_macho_test_impl)
_elf_test = unittest.make(_elf_test_impl)

def snapshot_link_test_suite(name):
    """Declares the snapshot link flag tests.

    Args:
      name: Name of the test suite.
    """
    small_unittest_suite(name, _macho_test, _elf_test)
