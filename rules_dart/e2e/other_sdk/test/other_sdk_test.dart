import 'dart:io';

import 'package:other_sdk/other_sdk.dart';
import 'package:test/test.dart';

void main() {
  test('runs on the SDK this workspace selects', () {
    expect(Platform.version, startsWith('3.14.1 '));
  });

  test('a locked package resolves', () {
    expect(joinAll(['a', 'b', 'c']), 'a/b/c');
  });
}
