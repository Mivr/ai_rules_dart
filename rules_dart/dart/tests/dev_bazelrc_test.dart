// `dart/dev.bazelrc` holds only settings that were measured, each one written
// as `<command>:dev --flag[=value]`, and never relaxes a gate.
import 'dart:io';

import 'package:runfiles/runfiles.dart';
import 'package:test/test.dart';

/// The flags the preset may hold, each admitted by a paired A/B measurement
/// (rules_dart/README.md "The edit-loop preset"). A new flag needs its
/// measurement first, then a line here.
const Set<String> _known = {'--watchfs'};

/// Flags that weaken a gate, the lockfile, sandboxing or output checking.
const List<String> _forbidden = [
  'lockfile_mode',
  'spawn_strategy',
  'strategy',
  'sandbox',
  'ignore_',
  'check_visibility',
  'noexperimental_check_',
];

void main(List<String> args) {
  final runfiles = Runfiles.create();
  final List<List<String>> settings = [
    for (final String l in File(runfiles.rlocation(args[0])).readAsLinesSync())
      if (l.trim().isNotEmpty && !l.trim().startsWith('#'))
        l.trim().split(RegExp(r'\s+')),
  ];

  test('has at least one setting', () => expect(settings, isNotEmpty));

  for (final words in settings) {
    test('`${words.join(' ')}` is a known setting of the dev config', () {
      expect(words.length, 2, reason: 'one flag per line');
      expect(words[0], matches(RegExp(r'^[a-z]+:dev$')));
      final String flag = words[1].split('=').first;
      expect(_known, contains(flag), reason: 'measure it first, then list it');
      for (final String bad in _forbidden) {
        expect(flag, isNot(contains(bad)));
      }
    });
  }

  test('every known flag is used', () {
    final Set<String> used = {
      for (final List<String> w in settings) w[1].split('=').first,
    };
    expect(used, _known);
  });
}
