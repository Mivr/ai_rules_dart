"""`flutter_test_assets`: one debug `flutter_assets/` tree for many `flutter_test`s.

A `flutter_test` with nothing of its own to bundle writes the same tree as
every other such test (the compiled framework shaders, empty manifests and
`NOTICES`), once per test. This rule bundles it once, from its own `deps` and
`pub_packages`, for the tests to share through `//flutter:test_assets`.
"""

load("@rules_dart//dart:providers.bzl", "DartInfo")
load("//flutter/private:common.bzl", "declare_flutter_assets_dir")
load("//flutter/private:flutter_bundle.bzl", "BUNDLE_ATTRS", "flutter_bundle")

visibility(["//flutter/..."])

def _flutter_test_assets_impl(ctx):
    flutter_sdk_info = ctx.toolchains["@rules_flutter//flutter:toolchain_type"].flutter_sdk_info
    tree = declare_flutter_assets_dir(ctx)
    flutter_bundle(
        ctx,
        flutter_sdk_info,
        tree,
        target_platform = "tester",
        mode = "debug",
    )
    return [DefaultInfo(files = depset([tree]))]

flutter_test_assets = rule(
    implementation = _flutter_test_assets_impl,
    attrs = {
        "deps": attr.label_list(
            doc = "The packages whose assets and licences the tree holds.",
            providers = [DartInfo],
        ),
        "package_name": attr.string(
            doc = "The name of the synthesized project; defaults to the target's name.",
        ),
    } | BUNDLE_ATTRS,
    toolchains = ["@rules_flutter//flutter:toolchain_type"],
    doc = "Bundles the debug `flutter_assets/` tree `flutter_test` runs with, once, " +
          "for every test that has nothing of its own to bundle. Set " +
          "`--@rules_flutter//flutter:test_assets=<this target>` to share it. A test " +
          "using it sees this target's `NOTICES`, not one built from its own closure.",
)
