"""The rule that lays out a SwiftPM resource bundle (slice 5 of docs/swiftpm-model.md); a generated BUILD file loads it."""

def _bundle_impl(ctx):
    root = ctx.attr.bundle
    outputs = []
    if len(ctx.files.files) != len(ctx.attr.dests):
        fail("{label}: `files` and `dests` must have one entry each.".format(label = ctx.label))
    for src, dest in zip(ctx.files.files, ctx.attr.dests):
        out = ctx.actions.declare_file(root + "/" + dest)
        ctx.actions.symlink(output = out, target_file = src)
        outputs.append(out)
    info = ctx.actions.declare_file(root + "/Info.plist")
    ctx.actions.write(info, ctx.attr.info)
    outputs.append(info)
    return [DefaultInfo(files = depset(outputs))]

swiftpm_resource_bundle = rule(
    implementation = _bundle_impl,
    attrs = {
        "bundle": attr.string(mandatory = True, doc = "The bundle directory name, `<Package>_<Target>.bundle`."),
        "dests": attr.string_list(doc = "The path of each file in `files` inside the bundle, in the same order."),
        "files": attr.label_list(allow_files = True, doc = "The resource files."),
        "info": attr.string(mandatory = True, doc = "The text of the bundle's `Info.plist`."),
    },
    doc = "The files of a SwiftPM resource bundle at their places under `<bundle>/`, with an `Info.plist`.",
)
