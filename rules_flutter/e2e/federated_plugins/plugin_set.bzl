"""Writes the plugins an application registers from, before federation picks."""

load("@rules_flutter//flutter:providers.bzl", "FlutterApplicationInfo")

def _plugin_set_impl(ctx):
    out = ctx.actions.declare_file(ctx.label.name + ".txt")
    plugins = ctx.attr.application[FlutterApplicationInfo].plugins
    ctx.actions.write(out, "".join([
        "%s %s\n" % (p.name, "direct" if p.direct else "indirect")
        for p in plugins
    ]))
    return [DefaultInfo(files = depset([out]))]

plugin_set = rule(
    implementation = _plugin_set_impl,
    attrs = {
        "application": attr.label(mandatory = True, providers = [FlutterApplicationInfo]),
    },
    doc = "Writes `<name> direct|indirect` for each plugin in the application's `FlutterApplicationInfo.plugins`.",
)
