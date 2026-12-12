"""The pin step of the SwiftPM model as a runnable target."""

def _flutter_swiftpm_pin_impl(ctx):
    executable = ctx.actions.declare_file(ctx.label.name)
    ctx.actions.symlink(output = executable, target_file = ctx.executable._tool, is_executable = True)
    return [DefaultInfo(
        executable = executable,
        runfiles = ctx.runfiles().merge(ctx.attr._tool[DefaultInfo].default_runfiles),
    )]

_flutter_swiftpm_pin = rule(
    implementation = _flutter_swiftpm_pin_impl,
    executable = True,
    attrs = {
        "_tool": attr.label(default = Label("//tools/swiftpm_pin"), executable = True, cfg = "target"),
    },
    doc = "Runs the SwiftPM pin tool; see `flutter_swiftpm_pin`.",
)

def flutter_swiftpm_pin(name = "swiftpm_pin", out = "swiftpm_model.json", host_inputs = [], host_env = [], resolved = None, **kwargs):
    """`bazel run //:swiftpm_pin`: SwiftPM evaluates the app's packages, once.

    Call it in the BUILD file beside the app's `pubspec.yaml`. Running it resolves and evaluates the
    Swift packages of the plugins that have a `Package.swift` for iOS (`swift package resolve`,
    `dump-package`, `describe`, `show-dependencies`), merges what they report, and writes `out`: every
    package the plugins reach with its source, targets, settings, dependencies and resources, with no
    absolute path. Check that file in, with the app's `Package.resolved`. Needs a Swift toolchain (macOS).
    An app without the file builds as before; `swift_package_*` is not touched.

    Packages are evaluated in parallel and the result is cached by manifest and revision: pinning
    again evaluates nothing, and after one package changed, only that one.

    `bazel run //:swiftpm_pin -- --check` fails, naming the first stale file, when a plugin's
    `Package.swift`, `Package.resolved` or a `host_inputs` file changed; it hashes files and needs no
    Swift, so it runs on Linux. See docs/swiftpm-model.md.

    A manifest that reads the host (environment, files outside its package) gives a result that
    depends on it. The pin cannot discover that: declare the files in `host_inputs` and the variable
    names in `host_env`. A manifest that reads the host without a declaration is not detected.

    Args:
      name: target name; `swiftpm_pin` is what messages name.
      out: the model file, relative to this package.
      host_inputs: files a manifest reads outside its package, `"app:<path>"` (relative to the app) or
        `"flutter_pub:<plugin>:<path>"`; hashed into the model and by `--check`.
      host_env: names of the environment variables a manifest reads; recorded in the model.
      resolved: the app's `Package.resolved`, relative to this package; by default the one Xcode writes
        under `ios/Runner.xcworkspace`.
      **kwargs: common attributes (`tags`, `visibility`).
    """
    package = native.package_name()
    args = [
        "--app",
        package or ".",
        "--out",
        out,
        "--target",
        "//%s:%s" % (package, name),
    ]
    for entry in host_inputs:
        args += ["--host-input", entry]
    for variable in host_env:
        args += ["--host-env", variable]
    if resolved:
        args += ["--resolved", resolved]
    _flutter_swiftpm_pin(name = name, args = args, **kwargs)
