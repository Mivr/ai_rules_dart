// Closed outlines: which modules a request reads, and which a compile carries.

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'module_closure.dart';

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('module_closure_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  String module(String dir, Map<String, Object?> index) {
    Directory(dir).createSync(recursive: true);
    File('$dir/index.json').writeAsStringSync(jsonEncode(index));
    File('$dir/outline.dill').writeAsStringSync('dill $dir');
    return dir;
  }

  test('a directory that carries nothing is read as it is', () {
    final String a = module('${tmp.path}/a', {'outline': 'outline.dill'});
    final InputModules modules = expandInputModules([a]);
    expect(modules.dirs, [a]);
    expect(modules.carriedBy(a), [a]);
  });

  test('carried modules follow the declared ones, once each', () {
    final String a = module('${tmp.path}/a', {
      'outline': 'outline.dill',
      'id': 'aa',
      'closure': ['cc', 'dd'],
    });
    final String b = module('${tmp.path}/b', {
      'outline': 'outline.dill',
      'id': 'bb',
      'closure': ['dd', 'aa'],
    });
    final InputModules modules = expandInputModules([a, b]);
    expect(modules.dirs, [a, b, '$a/closure/cc', '$a/closure/dd']);
    expect(modules.carrier['$a/closure/dd'], a);
    expect(modules.ids['$a/closure/cc'], 'cc');
    expect(modules.carriedBy(a), [a, '$a/closure/cc', '$a/closure/dd']);
    expect(modules.carriedBy(b), [b]);
  });

  group('the modules an outline reaches', () {
    final moduleOf = {'x': 'X', 'y': 'Y', 'z': 'Z'};
    bool ignored(String l) => l == 'self' || l.startsWith('dart:');

    test('are those it names, and those they name', () {
      expect(
        reachedModules(
          named: {'x', 'dart:core', 'self'},
          moduleOf: moduleOf,
          refsOf: {
            'X': {'y'},
            'Y': <String>{},
            'Z': <String>{},
          },
          all: ['X', 'Y', 'Z'],
          ignored: ignored,
        ),
        ['X', 'Y'],
      );
    });

    test('are none when it names none', () {
      expect(
        reachedModules(
          named: <String>{},
          moduleOf: moduleOf,
          refsOf: {'X': <String>{}},
          all: ['X', 'Y', 'Z'],
          ignored: ignored,
        ),
        isEmpty,
      );
    });

    test('are all of them when a reached module records no refs', () {
      expect(
        reachedModules(
          named: {'x'},
          moduleOf: moduleOf,
          refsOf: {'X': null},
          all: ['X', 'Y', 'Z'],
          ignored: ignored,
        ),
        ['X', 'Y', 'Z'],
      );
    });

    test('are all of them when a library belongs to no module', () {
      expect(
        reachedModules(
          named: {'x', 'lost'},
          moduleOf: moduleOf,
          refsOf: {'X': <String>{}},
          all: ['X', 'Y', 'Z'],
          ignored: ignored,
        ),
        ['X', 'Y', 'Z'],
      );
    });
  });
}
