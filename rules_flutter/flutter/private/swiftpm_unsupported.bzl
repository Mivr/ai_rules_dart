"""A rule that fails at analysis, for a SwiftPM model target the build cannot translate yet.

The generated BUILD file of a model package names this rule for a target with resources
(slice 5 of docs/swiftpm-model.md adds them), and for a binary target no plugin reaches. The failure comes when the target is
analysed, so a target nothing reaches costs nothing and does not fail.
"""

def _unsupported_impl(ctx):
    fail("{label}: {message}".format(label = ctx.label, message = ctx.attr.message))

swiftpm_unsupported = rule(
    implementation = _unsupported_impl,
    attrs = {
        "message": attr.string(mandatory = True, doc = "The analysis failure: the target and the feature it needs."),
    },
    doc = "Fails at analysis with `message`.",
)
