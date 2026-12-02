"""Unit tests of the Gradle fallback's (`rdf_gradle_aar`) execution requirements.

The action runs Gradle with the machine's JDK, Android SDK and Gradle home,
none of which is in its key, so its result must never be stored in a disk or
remote cache, where another machine or a later toolchain could be served it.
"""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//flutter/private/android_model:rules.bzl", "GRADLE_AAR_EXECUTION_REQUIREMENTS")
load("//flutter/tests:test_suite.bzl", "small_unittest_suite")

visibility(["//flutter/tests/..."])

def _uncached_test_impl(ctx):
    env = unittest.begin(ctx)
    for key in ("no-cache", "no-remote", "no-sandbox", "local"):
        asserts.true(
            env,
            key in GRADLE_AAR_EXECUTION_REQUIREMENTS,
            "RdfGradleAar lacks `%s`: %s" % (key, GRADLE_AAR_EXECUTION_REQUIREMENTS),
        )
    return unittest.end(env)

_uncached_test = unittest.make(_uncached_test_impl)

def android_gradle_aar_test_suite(name):
    """Defines the unit tests of the Gradle fallback's execution requirements.

    Args:
      name: The test_suite target name.
    """
    small_unittest_suite(name, _uncached_test)
