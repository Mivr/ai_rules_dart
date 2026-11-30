import 'dart:io';
import 'dart:typed_data';

import 'package:runfiles/runfiles.dart';
import 'package:test/test.dart';

import 'comma_patch.dart' as patch;

void main(List<String> args) {
  late Directory tmp;
  late List<String> sdkDirs;
  late String commaPatchSource;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('comma_patch_test_');
  });

  tearDown(() {
    tmp.deleteSync(recursive: true);
  });

  setUpAll(() {
    // Under Bazel the first argument is the `comma_patch.dart` source (see
    // BUILD.bazel) and the rest are SDK `dart` binaries; a direct `dart test`
    // run passes none, so the source sits beside this test and the running
    // `dart` names its SDK.
    final dartArgs = <String>[];
    if (args.isNotEmpty) {
      final r = Runfiles.create();
      commaPatchSource = r.rlocation(args[0]);
      dartArgs.addAll([for (final a in args.sublist(1)) r.rlocation(a)]);
    } else {
      commaPatchSource = File.fromUri(
        Platform.script.resolve('comma_patch.dart'),
      ).path;
    }
    if (dartArgs.isEmpty) dartArgs.add(Platform.resolvedExecutable);
    sdkDirs = [for (final d in dartArgs) File(d).parent.parent.path];
  });

  group('patchSnapshotSplitCommasBytes', () {
    test('patches the x64 pattern at the documented offsets', () {
      final bytes = Uint8List.fromList([
        0x00,
        0x01,
        0x48,
        0x8b,
        0x45,
        0xf0,
        0x48,
        0x8b,
        0x48,
        0x5f,
        0xf6,
        0xc1,
        0x10,
        0x0f,
        0x85,
        0x3a,
        0x01,
        0x00,
        0x00,
        0x48,
        0x8b,
        0x4d,
        0xe8,
        0x8b,
        0x51,
        0xff,
        0x02,
        0x03,
      ]);
      expect(patch.patchSnapshotSplitCommasBytes(bytes), isTrue);
      // +11 becomes nop, +12 becomes the jmp opcode; the pattern no longer
      // matches, so a second patch reports nothing to do.
      expect(bytes[2 + 11], 0x90);
      expect(bytes[2 + 12], 0xe9);
      expect(patch.patchSnapshotSplitCommasBytes(bytes), isFalse);
      expect(bytes.sublist(bytes.length - 2), [0x02, 0x03]);
    });

    test('patches the arm64 pattern at the documented offsets', () {
      final bytes = Uint8List.fromList([
        0xa3,
        0x03,
        0x5f,
        0xf8,
        0x60,
        0xf0,
        0x45,
        0xf8,
        0xc0,
        0x09,
        0x20,
        0x37,
        0xa0,
        0x83,
        0x5e,
        0xf8,
        0x01,
        0xf0,
        0x5f,
        0xf8,
      ]);
      expect(patch.patchSnapshotSplitCommasBytes(bytes), isTrue);
      expect(bytes.sublist(8, 12), [0x4e, 0x00, 0x00, 0x14]);
      expect(patch.patchSnapshotSplitCommasBytes(bytes), isFalse);
    });

    test('leaves buffers without a pattern untouched', () {
      final bytes = Uint8List.fromList([for (var i = 0; i < 256; i++) i]);
      final before = Uint8List.fromList(bytes);
      expect(patch.patchSnapshotSplitCommasBytes(bytes), isFalse);
      expect(bytes, before);
      expect(patch.patchSnapshotSplitCommasBytes(Uint8List(0)), isFalse);
    });
  });

  group('hasCommaDefineArgs', () {
    test('detects every spelling the frontend accepts', () {
      expect(patch.hasCommaDefineArgs(['-DFOO=a,b']), isTrue);
      expect(patch.hasCommaDefineArgs(['-D', 'FOO=a,b']), isTrue);
      expect(patch.hasCommaDefineArgs(['--define=FOO=a,b']), isTrue);
      expect(patch.hasCommaDefineArgs(['--define', 'FOO=a,b']), isTrue);
      expect(
        patch.hasCommaDefineArgs(['--platform=x', '-DFOO=a,b', '-o=out']),
        isTrue,
      );
    });

    test('ignores comma-free defines', () {
      expect(patch.hasCommaDefineArgs([]), isFalse);
      expect(patch.hasCommaDefineArgs(['-DFOO=a', '--define=B=c']), isFalse);
      expect(patch.hasCommaDefineArgs(['-D']), isFalse);
      expect(patch.hasCommaDefineArgs(['--define']), isFalse);
      // A comma in a non-define flag is not a define value.
      expect(patch.hasCommaDefineArgs(['--filesystem-root=a,b']), isFalse);
    });
  });

  group('unpatchedCommaDefinesError', () {
    test('fails loudly only for comma defines without a patched snapshot', () {
      expect(
        patch.unpatchedCommaDefinesError(
          [],
          snapshotPatched: false,
          snapshotKind: 'gen_kernel',
          toolName: 'test',
        ),
        isNull,
      );
      expect(
        patch.unpatchedCommaDefinesError(
          ['-DFOO=a,b'],
          snapshotPatched: true,
          snapshotKind: 'gen_kernel',
          toolName: 'test',
        ),
        isNull,
      );
      final String? error = patch.unpatchedCommaDefinesError(
        ['-DFOO=a,b'],
        snapshotPatched: false,
        snapshotKind: 'gen_kernel',
        toolName: 'test',
      );
      expect(error, isNotNull);
      expect(error, contains('comma'));
      expect(error, contains('gen_kernel'));
    });
  });

  group('patchSnapshotFile', () {
    test('reports an unreadable input without writing an output', () {
      final out = File('${tmp.path}/out.snapshot');
      final String? error = patch.patchSnapshotFile(
        inputPath: '${tmp.path}/missing.snapshot',
        outputPath: out.path,
        sdkVersion: '3.13.5',
        snapshotKind: 'kernel_worker',
      );
      expect(error, contains('cannot read'));
      expect(error, contains('kernel_worker'));
      expect(out.existsSync(), isFalse);
    });

    test('fails loudly when no pattern matches', () {
      final input = File('${tmp.path}/in.snapshot')
        ..writeAsBytesSync([for (var i = 0; i < 64; i++) i]);
      final out = File('${tmp.path}/out.snapshot');
      final String? error = patch.patchSnapshotFile(
        inputPath: input.path,
        outputPath: out.path,
        sdkVersion: '3.13.5',
        snapshotKind: 'gen_kernel',
      );
      expect(error, contains('matches no known comma-split pattern'));
      expect(error, contains('3.13.5'));
      expect(error, contains('gen_kernel'));
      expect(out.existsSync(), isFalse);
    });

    test('patches every listed SDK snapshot into the given output', () {
      var sdkIndex = 0;
      for (final sdkDir in sdkDirs) {
        sdkIndex++;
        for (final name in const [
          'bin/snapshots/kernel_worker_aot.dart.snapshot',
          'bin/snapshots/gen_kernel_aot.dart.snapshot',
        ]) {
          final input = File('$sdkDir/$name');
          if (!input.existsSync()) continue;
          final out = File(
            '${tmp.path}/sdk${sdkIndex}_${name.split('/').last}',
          );
          final String? error = patch.patchSnapshotFile(
            inputPath: input.path,
            outputPath: out.path,
            sdkVersion: 'test-sdk',
            snapshotKind: name.split('/').last,
          );
          expect(error, isNull, reason: '$name: $error');
          expect(out.existsSync(), isTrue);
          expect(out.lengthSync(), input.lengthSync());
          // The input snapshot is never modified in place.
          expect(out.readAsBytesSync(), isNot(equals(input.readAsBytesSync())));
          // The patch is one-shot: the output no longer matches.
          final String? repatch = patch.patchSnapshotFile(
            inputPath: out.path,
            outputPath: '${out.path}.again',
            sdkVersion: 'test-sdk',
            snapshotKind: name.split('/').last,
          );
          expect(repatch, contains('matches no known comma-split pattern'));
        }
      }
    });
  });

  group('resignMachOAdHoc', () {
    // A thin 64-bit Mach-O: header, a 4096-byte `__TEXT` segment, and an
    // `LC_CODE_SIGNATURE` reserving 1024 zero bytes at offset 4196, so its
    // signature covers two pages (4096 bytes, then 100).
    Uint8List syntheticMachO() {
      const sigOffset = 4196;
      final bytes = Uint8List(sigOffset + 1024);
      ByteData.sublistView(bytes)
        ..setUint32(0, 0xfeedfacf, Endian.little)
        ..setUint32(4, 0x0100000c, Endian.little)
        ..setUint32(12, 6, Endian.little)
        ..setUint32(16, 2, Endian.little)
        ..setUint32(20, 88, Endian.little)
        ..setUint32(32, 0x19, Endian.little)
        ..setUint32(36, 72, Endian.little)
        ..setUint64(64, 0x2000, Endian.little)
        ..setUint64(80, 4096, Endian.little)
        ..setUint32(104, 0x1d, Endian.little)
        ..setUint32(108, 16, Endian.little)
        ..setUint32(112, sigOffset, Endian.little)
        ..setUint32(116, 1024, Endian.little);
      bytes.setRange(40, 46, '__TEXT'.codeUnits);
      for (var i = 120; i < sigOffset; i++) {
        bytes[i] = (i * 7) & 0xff;
      }
      return bytes;
    }

    String hex(List<int> bytes) =>
        [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();

    test('leaves bytes that are not a signed Mach-O unchanged', () {
      final elf = Uint8List.fromList([
        0x7f,
        0x45,
        0x4c,
        0x46,
        ...List.filled(60, 1),
      ]);
      final before = Uint8List.fromList(elf);
      expect(patch.resignMachOAdHoc(elf), isNull);
      expect(elf, before);
      expect(patch.resignMachOAdHoc(Uint8List(0)), isNull);
    });

    test('writes an ad-hoc SHA-256 CodeDirectory over every page', () {
      final Uint8List bytes = syntheticMachO();
      final code = Uint8List.fromList(bytes.sublist(0, 4196));
      expect(patch.resignMachOAdHoc(bytes), isNull);
      // The signed contents are untouched; only the signature region changes.
      expect(bytes.sublist(0, 4196), code);
      final sig = ByteData.sublistView(bytes, 4196);
      expect(sig.getUint32(0), 0xfade0cc0); // embedded signature
      expect(sig.getUint32(8), 1); // one blob
      expect(sig.getUint32(12), 0); // the CodeDirectory slot
      final int cd = sig.getUint32(16);
      expect(sig.getUint32(cd), 0xfade0c02); // CodeDirectory
      expect(sig.getUint32(cd + 12), 0x2); // ad-hoc
      expect(sig.getUint32(cd + 24), 0); // no special slots
      expect(sig.getUint32(cd + 28), 2); // two code pages
      expect(sig.getUint32(cd + 32), 4196); // code limit
      expect(sig.getUint8(cd + 36), 32); // hash size
      expect(sig.getUint8(cd + 37), 2); // SHA-256
      expect(sig.getUint8(cd + 39), 12); // 4096-byte pages
      expect(sig.getUint32(cd + 48), 0); // no team identifier
      expect(sig.getUint64(cd + 64), 0); // exec segment base: __TEXT
      expect(sig.getUint64(cd + 72), 4096); // exec segment limit: __TEXT
      final int ident = cd + sig.getUint32(cd + 20);
      expect(
        String.fromCharCodes(bytes.sublist(4196 + ident, 4196 + ident + 8)),
        'snapshot',
      );
      final int hashes = 4196 + cd + sig.getUint32(cd + 16);
      // `shasum -a 256` of the two pages.
      expect(
        hex(bytes.sublist(hashes, hashes + 32)),
        '453c73c33845bfccc76e9e6646bed17d200288f5b3caca369079dbddff260822',
      );
      expect(
        hex(bytes.sublist(hashes + 32, hashes + 64)),
        '56fee4b12b280ea1e7c1b550002bb18b342ccbd7229cd4b147ea07aa1a691294',
      );
    });

    test('refuses a signature region too small for the new signature', () {
      final Uint8List bytes = syntheticMachO();
      ByteData.sublistView(bytes).setUint32(116, 64, Endian.little);
      expect(patch.resignMachOAdHoc(bytes), contains('does not fit'));
    });

    test('a patched macOS SDK snapshot verifies as signed', () {
      final codesign = File('/usr/bin/codesign');
      if (!Platform.isMacOS || !codesign.existsSync()) {
        markTestSkipped('needs a macOS host');
        return;
      }
      for (final sdkDir in sdkDirs) {
        final input = File(
          '$sdkDir/bin/snapshots/gen_kernel_aot.dart.snapshot',
        );
        if (!input.existsSync()) continue;
        final out = File('${tmp.path}/signed_${sdkDirs.indexOf(sdkDir)}');
        expect(
          patch.patchSnapshotFile(
            inputPath: input.path,
            outputPath: out.path,
            sdkVersion: 'test-sdk',
            snapshotKind: 'gen_kernel',
          ),
          isNull,
        );
        final Uint8List head = out.readAsBytesSync().sublist(0, 4);
        if (ByteData.sublistView(head).getUint32(0, Endian.little) !=
            0xfeedfacf) {
          continue; // An SDK whose snapshots are not Mach-O needs no signature.
        }
        final ProcessResult result = Process.runSync(codesign.path, [
          '--verify',
          '--strict',
          out.path,
        ]);
        expect(
          result.exitCode,
          0,
          reason: '$sdkDir: ${result.stdout}${result.stderr}',
        );
      }
    });
  });

  group('runPatchCli', () {
    test('rejects missing and unknown arguments without touching files', () {
      expect(patch.runPatchCli([]), 2);
      expect(patch.runPatchCli(['--bogus=1']), 2);
      expect(
        patch.runPatchCli([
          '--input=${tmp.path}/in.snapshot',
          '--output=${tmp.path}/out.snapshot',
        ]),
        2,
      );
      expect(File('${tmp.path}/out.snapshot').existsSync(), isFalse);
    });

    test('patches through the CLI and stays silent on success', () {
      final String sdkDir = sdkDirs.first;
      final input = File('$sdkDir/bin/snapshots/gen_kernel_aot.dart.snapshot');
      final out = File('${tmp.path}/cli.snapshot');
      final int exitCode = patch.runPatchCli([
        '--input=${input.path}',
        '--output=${out.path}',
        '--sdk-version=3.13.5',
        '--kind=gen_kernel',
      ]);
      expect(exitCode, 0);
      expect(out.existsSync(), isTrue);
    });

    test('exits 1 when no pattern matches', () {
      final input = File('${tmp.path}/in.snapshot')
        ..writeAsBytesSync([1, 2, 3]);
      final int exitCode = patch.runPatchCli([
        '--input=${input.path}',
        '--output=${tmp.path}/out.snapshot',
        '--sdk-version=3.13.5',
        '--kind=gen_kernel',
      ]);
      expect(exitCode, 1);
    });

    test('the CLI runs through an isolated dartvm with no SDK beside it', () {
      // Covers M-7's mechanism: the patch action executes `dartvm`
      // directly, so `dartvm` must run the tool even when no `dart`
      // launcher or SDK tree sits beside it.
      final String sdkDir = sdkDirs.first;
      final vmName = Platform.isWindows ? 'dartvm.exe' : 'dartvm';
      final vm = File('$sdkDir/bin/$vmName');
      if (!vm.existsSync()) {
        markTestSkipped('no $vmName in $sdkDir/bin');
        return;
      }
      final iso = Directory('${tmp.path}/iso')..createSync();
      final String isoVm = vm.copySync('${iso.path}/$vmName').path;
      // A loader may need DLLs the VM ships with; those are not the SDK.
      for (final FileSystemEntity entity in Directory(
        '$sdkDir/bin',
      ).listSync()) {
        if (entity is File && entity.path.endsWith('.dll')) {
          entity.copySync('${iso.path}/${entity.uri.pathSegments.last}');
        }
      }
      File(commaPatchSource).copySync('${iso.path}/comma_patch.dart');
      File('$sdkDir/bin/snapshots/gen_kernel_aot.dart.snapshot')
          .copySync('${iso.path}/in.snapshot');
      final ProcessResult result = Process.runSync(isoVm, [
        'comma_patch.dart',
        '--input=in.snapshot',
        '--output=out.snapshot',
        '--sdk-version=3.13.5',
        '--kind=gen_kernel',
      ], workingDirectory: iso.path);
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
      final out = File('${iso.path}/out.snapshot');
      expect(out.existsSync(), isTrue);
      expect(
        out.readAsBytesSync(),
        isNot(equals(File('${iso.path}/in.snapshot').readAsBytesSync())),
      );
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  group('no shared state', () {
    test('the implementation names no shared temp path', () {
      final String source = File(commaPatchSource).readAsStringSync();
      for (final banned in [
        'systemTemp',
        'TMPDIR',
        'codesign',
        'nopatch',
        'nocomma_',
      ]) {
        expect(
          source,
          isNot(contains(banned)),
          reason: 'comma_patch.dart must not reference $banned',
        );
      }
    });
  });
}
