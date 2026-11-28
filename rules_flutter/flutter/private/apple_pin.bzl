"""The pin step of the Apple model as a runnable target."""

def _flutter_apple_pin_impl(ctx):
    executable = ctx.actions.declare_file(ctx.label.name)
    ctx.actions.symlink(output = executable, target_file = ctx.executable._tool, is_executable = True)
    pin_rb = [f for f in ctx.files._pin_files if f.basename == "pin.rb"][0]
    runfiles = ctx.runfiles(files = ctx.files._pin_files).merge(ctx.attr._tool[DefaultInfo].default_runfiles)
    return [
        DefaultInfo(executable = executable, runfiles = runfiles),
        # `bazel run` starts the tool in the runfiles directory of the main repository; a short path
        # is relative to it (`../<repository>/...` for a file of another repository).
        RunEnvironmentInfo(environment = {"APPLE_PIN_TOOL_DIR": pin_rb.short_path.rpartition("/")[0]}),
    ]

_flutter_apple_pin = rule(
    implementation = _flutter_apple_pin_impl,
    executable = True,
    attrs = {
        "_pin_files": attr.label(default = Label("//tools/apple_pin:pin_files")),
        "_tool": attr.label(default = Label("//tools/apple_pin"), executable = True, cfg = "target"),
    },
    doc = "Runs the Apple pin tool with its files; see `flutter_apple_pin`.",
)

def flutter_apple_pin(name = "apple_pin", out = "apple_model.json", **kwargs):
    """`bazel run //:apple_pin`: CocoaPods writes the app's Apple model, once.

    Call it in the BUILD file beside the app's `pubspec.yaml`. Running it lets stock CocoaPods install
    the app's `ios/Podfile` (resolve, download, generate the Pods project, run the Podfile's hooks) and
    writes what CocoaPods computed into `out`: every pod's source with its hash, its files, headers,
    resources, binary frameworks and settings, and what the app links and embeds. Check that file in,
    with `ios/Podfile`, `ios/Podfile.lock` and the Xcode project as CocoaPods leaves them.

    CocoaPods runs in the pin's container when Docker is there, else with the host's Ruby and Bundler
    (`--local`), always with the gems of the pin's own `Gemfile.lock`, and never as the `pod` on
    `PATH`; Linux and macOS write the same bytes. `flutter pub get` must have run (the Podfile reads
    what it writes); a build needs none of this.

    `bazel run //:apple_pin -- --check` fails when the committed file is stale (the Podfile, the
    plugins or the pods changed), without running CocoaPods; `-- --reproduce` pins again and fails
    unless the bytes are the committed ones. See docs/apple-model.md.

    Args:
      name: target name; `apple_pin` is what messages name.
      out: the model file, relative to this package.
      **kwargs: common attributes (`tags`, `visibility`).
    """
    package = native.package_name()
    _flutter_apple_pin(
        name = name,
        args = [
            "--app",
            package or ".",
            "--out",
            out,
            "--target",
            "//%s:%s" % (package, name),
        ],
        **kwargs
    )
