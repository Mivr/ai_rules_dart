"""The `gen_snapshot` flags that link an AOT snapshot, by the host's format.

A macOS `dartaotruntime` of Dart 3.14 is killed (SIGKILL, exit 137) when it
loads an `app-aot-elf` snapshot, and loads the Mach-O dylib that `dart compile
aot-snapshot` writes. So the snapshot tools the rules build and ship for macOS
are linked as Mach-O, and every other host keeps ELF. The Dart tools choose the
same way in `//dart/private/tools:app_jit_aot_args.dart`.
"""

visibility(["//dart/..."])

def snapshot_link_flags(output, macho):
    """The `gen_snapshot` flags that link a snapshot to `output`.

    Args:
      output: The path of the snapshot to write.
      macho: Whether to link a Mach-O dylib (a macOS host) rather than an ELF.

    Returns:
      The flags, without `--deterministic` and the kernel.
    """
    if macho:
        return ["--snapshot_kind=app-aot-macho-dylib", "--macho=" + output]
    return ["--snapshot_kind=app-aot-elf", "--elf=" + output]
