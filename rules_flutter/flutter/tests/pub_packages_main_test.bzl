"""Which packages of a lock an app's default `pub_packages` (`@<hub>//packages:main`) holds.

Those the project's regular dependencies reach: the lock's `direct main` and
`direct overridden` packages (and any without a kind), the regular
dependencies of the members of its pub workspace (`transitive` in the lock),
and what they depend on. A package only `direct dev` packages reach is left
out, so building an app fetches and analyses none of them; `:packages` still
holds every one.
"""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//flutter/private:flutter_pub_lock_hub.bzl", "hub_lock_packages_build_content", "hub_main_packages")

visibility(["//flutter/tests/..."])

# A lock: an app's regular dependencies (`http`, `flutter`), its dev ones
# (`test`, `lints`), what they depend on, and a member's own dependency.
_NAMES = ["async", "flutter", "http", "lints", "member_dep", "meta", "path", "test", "test_api", "web"]

_KINDS = {
    "async": "transitive",
    "flutter": "direct main",
    "http": "direct main",
    "lints": "direct dev",
    "member_dep": "transitive",
    "meta": "transitive",
    "path": "transitive",
    "test": "direct dev",
    "test_api": "transitive",
    "web": "transitive",
}

_PLANNED = {
    "async": ["meta"],
    "http": ["async", "web"],
    "lints": [],
    "member_dep": ["path"],
    "meta": [],
    "path": [],
    "test": ["async", "path", "test_api"],
    "test_api": ["meta"],
    "web": [],
}

def _dev_only_left_out_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(
        env,
        ["async", "flutter", "http", "meta", "web"],
        hub_main_packages(_NAMES, _KINDS, _PLANNED),
        "the regular dependencies and what they reach; `test`, `lints` and what only they reach are left out",
    )
    return unittest.end(env)

def _workspace_member_roots_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(
        env,
        ["async", "flutter", "http", "member_dep", "meta", "path", "web"],
        hub_main_packages(_NAMES, _KINDS, _PLANNED, ["member_dep", "not_in_lock"]),
        "a member's regular dependency, `transitive` in the lock, is a root; a name outside the lock is not a package",
    )
    return unittest.end(env)

def _overridden_and_unknown_kinds_test_impl(ctx):
    env = unittest.begin(ctx)
    kinds = dict(_KINDS)
    kinds["test"] = "direct overridden"
    kinds.pop("lints")
    asserts.equals(
        env,
        _NAMES,
        hub_main_packages(_NAMES, kinds, _PLANNED, ["member_dep"]),
        "an overridden package and one without a kind are taken as regular dependencies",
    )
    return unittest.end(env)

def _build_content_test_impl(ctx):
    env = unittest.begin(ctx)
    content = hub_lock_packages_build_content(["b", "a", "c"], ["a"])
    main = content[content.index('name = "main"'):content.index('name = "packages"')]
    every = content[content.index('name = "packages"'):]
    asserts.true(env, '"//:a"' in main and '"//:b"' not in main and '"//:c"' not in main, "`:main` holds the main packages: " + main)
    asserts.true(env, "left_out = [\"b\", \"c\"]" in main, "`:main` names what it leaves out: " + main)
    asserts.true(env, '"//:a"' in every and '"//:b"' in every and '"//:c"' in every, "`:packages` holds every one: " + every)
    everything = hub_lock_packages_build_content(["b", "a"])
    asserts.true(env, "left_out = []" in everything, "without a main set, `:main` is every package")
    return unittest.end(env)

_dev_only_left_out_test = unittest.make(_dev_only_left_out_test_impl)
_workspace_member_roots_test = unittest.make(_workspace_member_roots_test_impl)
_overridden_and_unknown_kinds_test = unittest.make(_overridden_and_unknown_kinds_test_impl)
_build_content_test = unittest.make(_build_content_test_impl)

def pub_packages_main_test_suite(name):
    """The packages of a hub's `packages:main`.

    Args:
        name: The test suite name.
    """
    unittest.suite(
        name,
        _dev_only_left_out_test,
        _workspace_member_roots_test,
        _overridden_and_unknown_kinds_test,
        _build_content_test,
    )
