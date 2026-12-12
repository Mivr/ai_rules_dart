"""Tests of the reader on what the pin tool writes: the pin's golden model (`pin_golden.bzl`, a copy
of tests/swiftpm_pin/testdata/swiftpm_model.golden that `pin_golden_bzl_test` keeps equal), read by
`validate_model` and `swiftpm_model_package_build`. The golden's package `liba` has the manifest name
`LibA`, so a bundle named after the identity shows up as a failure."""

load("@bazel_skylib//lib:partial.bzl", "partial")
load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//flutter/private:flutter_pub_apple_swiftpm.bzl", "swiftpm_model_package_build")
load("//flutter/private:swiftpm_resources.bzl", "swiftpm_resource_plan")
load("//flutter/private/swiftpm_model:validate.bzl", "validate_model")
load(":firebase_core_model.bzl", "FIREBASE_CORE_MODEL_JSON")
load(":pin_golden.bzl", "PIN_GOLDEN_JSON")

def _golden():
    return json.decode(PIN_GOLDEN_JSON)

def _build_liba(model):
    package = model["packages"]["liba"]
    package["targets"]["LibA"]["settings"] = []  # `../shared` escapes the target; not what this test is about
    listing = {"LibA": {r["path"]: [r["path"]] for r in package["targets"]["LibA"]["resources"]}}
    return swiftpm_model_package_build("liba", package, {"libb": "swift_libb_x"}, {}, listing)

def _valid_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, [], validate_model(_golden(), "golden"))
    return unittest.end(env)

_valid_test = unittest.make(_valid_impl)

def _names_impl(ctx):
    env = unittest.begin(ctx)
    model = _golden()
    package = model["packages"]["liba"]
    asserts.equals(env, "LibA", package.get("name"), "the pin must write the manifest name")
    asserts.equals(env, "en", package.get("default_localization"), "the pin must write defaultLocalization")
    built = _build_liba(model)
    asserts.true(env, built.ok, built.error)
    asserts.true(env, "LibA_LibA.bundle" in built.text, built.text)
    asserts.false(env, "liba_LibA.bundle" in built.text, built.text)
    asserts.true(env, "CFBundleDevelopmentRegion" in built.text and "<string>en</string>" in built.text, built.text)
    return unittest.end(env)

_names_test = unittest.make(_names_impl)

def _resources_impl(ctx):
    env = unittest.begin(ctx)

    # `describe` lists more files than the manifest declares (`de.lproj`, a `.base` localization):
    # the pin writes them, and the bundle gets each in the place stock puts it.
    built = _build_liba(_golden())
    asserts.true(env, built.ok, built.error)
    for dest in ["'de.lproj/Localizable.strings'", "'Base.lproj/Intro.txt'", "'PrivacyInfo.xcprivacy'"]:
        asserts.true(env, dest in built.text.replace("\"", "'"), "%s is not in\n%s" % (dest, built.text))
    return unittest.end(env)

_resources_test = unittest.make(_resources_impl)

# Bundle names stock Flutter builds for `firebase_core`'s closure (e2e/ios_spm/expected_description.txt).
_ORACLE_BUNDLES = [
    "Firebase_FirebaseCore.bundle",
    "Firebase_FirebaseCoreInternal.bundle",
    "Firebase_FirebaseInstallations.bundle",
    "GoogleUtilities_GoogleUtilities-Environment.bundle",
    "GoogleUtilities_GoogleUtilities-Logger.bundle",
    "Promises_FBLPromises.bundle",
]

def _oracle_names_impl(ctx):
    env = unittest.begin(ctx)

    # `firebase-ios-sdk` is `Firebase` for stock, and so are the bundle names the plan gives. (The build
    # of these packages is refused for another reason, `headerSearchPath("../..")`, so the plan is read.)
    model = json.decode(FIREBASE_CORE_MODEL_JSON)
    bundles = []
    for package in model["packages"].values():
        for target_name, target in package["targets"].items():
            if target["kind"] != "binary" and target["resources"]:
                listing = {r["path"]: [r["path"]] for r in target["resources"]}
                plan = swiftpm_resource_plan(package["name"], target_name, target["path"], target["resources"], listing, package.get("default_localization", ""))
                bundles.append(plan.bundle)
    for name in _ORACLE_BUNDLES:
        asserts.true(env, name in bundles, "%s is not in %s" % (name, bundles))
    return unittest.end(env)

_oracle_names_test = unittest.make(_oracle_names_impl)

def _name_required_impl(ctx):
    env = unittest.begin(ctx)
    model = _golden()
    model["packages"]["liba"].pop("name", None)
    problems = validate_model(model, "golden")
    asserts.true(env, len(problems) == 1 and "packages.liba" in problems[0] and "name" in problems[0], str(problems))
    return unittest.end(env)

_name_required_test = unittest.make(_name_required_impl)

def swiftpm_pin_reader_test_suite(name):
    unittest.suite(
        name,
        partial.make(_valid_test, size = "small"),
        partial.make(_names_test, size = "small"),
        partial.make(_resources_test, size = "small"),
        partial.make(_oracle_names_test, size = "small"),
        partial.make(_name_required_test, size = "small"),
    )
