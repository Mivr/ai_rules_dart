import 'package:test/test.dart';

import 'app_jit_aot_args.dart';

/// The snapshot format the AOT link picks per platform: a macOS
/// `dartaotruntime` is killed on an ELF snapshot, so macOS links Mach-O.
void main() {
  group('linkSnapshotAsMachO', () {
    test('is Mach-O for an aot-snapshot on a macOS host', () {
      expect(
        linkSnapshotAsMachO(mode: 'aot-snapshot', hostIsMacOS: true),
        true,
      );
    });

    test('is ELF for an aot-snapshot on other hosts', () {
      expect(
        linkSnapshotAsMachO(mode: 'aot-snapshot', hostIsMacOS: false),
        false,
      );
    });

    test('follows the target OS when cross-compiling', () {
      expect(
        linkSnapshotAsMachO(
          mode: 'aot-snapshot',
          targetOs: 'linux',
          hostIsMacOS: true,
        ),
        false,
      );
      expect(
        linkSnapshotAsMachO(
          mode: 'aot-snapshot',
          targetOs: 'macos',
          hostIsMacOS: false,
        ),
        true,
      );
    });

    test('keeps an exe ELF, as it is appended to the runtime', () {
      expect(linkSnapshotAsMachO(mode: 'exe', hostIsMacOS: true), false);
    });
  });

  group('snapshotLinkFlags', () {
    test('names the Mach-O kind and output', () {
      expect(snapshotLinkFlags('o.aot', macho: true), [
        '--snapshot_kind=app-aot-macho-dylib',
        '--macho=o.aot',
      ]);
    });

    test('names the ELF kind and output', () {
      expect(snapshotLinkFlags('o.aot', macho: false), [
        '--snapshot_kind=app-aot-elf',
        '--elf=o.aot',
      ]);
    });
  });
}
