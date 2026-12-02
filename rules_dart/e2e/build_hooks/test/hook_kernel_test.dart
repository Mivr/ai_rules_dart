// Reads each build hook's kernel and checks that it names its libraries by
// stable `org-dartlang-root:` URIs: no `file:` URI of a hook or package
// source, and no exec root or sandbox path, so the kernel is the same on every
// machine, output base and sandbox slot.
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

String _rlocation(String path) {
  final dir = Platform.environment['RUNFILES_DIR'];
  return dir == null ? path : '$dir/$path';
}

// A `file:` URI of a Dart file under a package's `hook/` or `lib/`: what the
// kernel recorded when it was compiled from the exec root. (The SDK's own
// sources, which the kernel links, use `file:///` only in doc comments, and
// none of those names a `hook/` or `lib/` file.)
final _sourceFileUri = RegExp(r'file:///[!-~]*?/(hook|lib)/[!-~]*?\.dart');

void main(List<String> args) {
  test('there are hook kernels to check', () {
    expect(args, hasLength(3));
  });

  for (final path in args) {
    group(path.split('/').last, () {
      final String text = latin1.decode(
        File(_rlocation(path)).readAsBytesSync(),
      );

      test('names the hook by a stable URI', () {
        expect(
          text,
          matches(RegExp(r'org-dartlang-root:///[!-~]*hook/build\.dart')),
        );
      });

      test('names no source by its absolute path', () {
        expect(_sourceFileUri.firstMatch(text)?.group(0), isNull);
        expect(text, isNot(contains('execroot')));
        expect(text, isNot(contains('/sandbox/')));
      });
    });
  }
}
