"""The same target built with closed outlines on and off must be the same bytes.

`mixed_closed_outlines_identity_test` takes one kernel target twice, once
through a transition that sets `@rules_dart//dart:closed_outlines` to True and
once to False, and compares the two files byte for byte. The chain under test
mixes a Flutter module, a `dart_library` and a Flutter-free Dart package, the
seam where each side reads the other's `DartKernelInfo` fields.
"""

visibility("private")

_FLAG = "@rules_dart//dart:closed_outlines"

def _transition(value):
    return transition(
        implementation = lambda settings, attr: {_FLAG: value},
        inputs = [],
        outputs = [_FLAG],
    )

def _impl(ctx):
    closed = ctx.file.closed
    plain = ctx.file.plain
    script = ctx.actions.declare_file(ctx.label.name + ".sh")
    ctx.actions.write(
        script,
        "#!/bin/sh\nset -eu\ncmp '%s' '%s' && echo 'closed outlines on and off: identical'\n" % (closed.short_path, plain.short_path),
        is_executable = True,
    )
    return [DefaultInfo(
        executable = script,
        runfiles = ctx.runfiles(files = [closed, plain]),
    )]

mixed_closed_outlines_identity_test = rule(
    implementation = _impl,
    attrs = {
        "closed": attr.label(allow_single_file = True, cfg = _transition(True), mandatory = True),
        "plain": attr.label(allow_single_file = True, cfg = _transition(False), mandatory = True),
        "_allowlist_function_transition": attr.label(default = "@bazel_tools//tools/allowlists/function_transition_allowlist"),
    },
    test = True,
)
