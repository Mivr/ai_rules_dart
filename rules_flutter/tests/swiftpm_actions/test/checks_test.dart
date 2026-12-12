// Each property is shown to fail when it is broken on purpose: the "good" build passes, the broken one
// is refused with the problem named.
import 'package:swiftpm_actions/actions.dart';
import 'package:swiftpm_actions/checks.dart';
import 'package:test/test.dart';

const _sha = 'a80d06fb907c97a3525c53255f4fc2f7f2cdf57b97fb136f64b7d23982e1dc01';
String _pkg(String name, String target) =>
    '@@r++flutter+swift_${name}_$_sha//:$target';
const _plugin = '@@r++flutter+deps__firebase_core//:firebase_core_apple_ios';

Spawn _spawn(String mnemonic, String label) => Spawn(
  label: label,
  mnemonic: mnemonic,
  cacheHit: false,
  remotable: true,
  cacheable: true,
);

Action _action(
  String mnemonic,
  String label, {
  String key = 'k',
  List<String> args = const [],
  Map<String, String> env = const {},
  Map<String, String> info = const {},
}) => Action(
  label: label,
  mnemonic: mnemonic,
  key: key,
  arguments: args,
  environment: env,
  executionInfo: info,
  configuration: 'ios_sim_arm64',
);

void main() {
  group('parsing', () {
    test('an execution log of pretty-printed objects, and an empty one', () {
      const log =
          '{\n "mnemonic": "SwiftCompile",\n "targetLabel": "//:a}b",\n "cacheHit": false\n}\n{\n "mnemonic": "ObjcLink", "targetLabel": "//:app"\n}\n';
      final List<Spawn> spawns = parseExecutionLog(log);
      expect(spawns.map((s) => s.mnemonic), ['SwiftCompile', 'ObjcLink']);
      expect(spawns.first.label, '//:a}b');
      expect(parseExecutionLog(''), isEmpty);
    });

    test('a package of the model is found in a label', () {
      expect(
        swiftPackageOf(_pkg('firebase-ios-sdk', 'FirebaseCore_lib')),
        'firebase-ios-sdk',
      );
      expect(swiftPackageOf(_plugin), isNull);
    });
  });

  group('nothing changed', () {
    test('passes on no spawn, fails on one', () {
      expect(checkNothingRan([]), isEmpty);
      expect(checkNothingRan([_spawn('ObjcLink', '//:app')]), hasLength(1));
    });
  });

  group('edit of a plugin module', () {
    test('body edit: only the module compiles', () {
      expect(
        checkEdit(
          [_spawn('SwiftCompile', _plugin)],
          module: 'deps__firebase_core',
          interfaceChanged: false,
        ),
        isEmpty,
      );
    });
    test('fails when an importer runs though the interface is the same', () {
      expect(
        checkEdit(
          [_spawn('SwiftCompile', _plugin), _spawn('ObjcLink', '//:app')],
          module: 'deps__firebase_core',
          interfaceChanged: false,
        ),
        hasLength(1),
      );
    });
    test('fails when a package of the model compiles', () {
      final List<String> problems = checkEdit(
        [
          _spawn('SwiftCompile', _plugin),
          _spawn('ObjcCompile', _pkg('promises', 'FBLPromises_lib')),
        ],
        module: 'deps__firebase_core',
        interfaceChanged: false,
      );
      expect(problems.single, contains('package of the model'));
    });
    test('fails when the module did not compile', () {
      expect(
        checkEdit([], module: 'deps__firebase_core', interfaceChanged: false),
        isNotEmpty,
      );
    });
    test('interface edit: the app links again; fails when it does not', () {
      expect(
        checkEdit(
          [_spawn('SwiftCompile', _plugin), _spawn('ObjcLink', '//:app')],
          module: 'deps__firebase_core',
          interfaceChanged: true,
        ),
        isEmpty,
      );
      expect(
        checkEdit(
          [_spawn('SwiftCompile', _plugin)],
          module: 'deps__firebase_core',
          interfaceChanged: true,
        ),
        hasLength(1),
      );
    });
  });

  group('a package changes', () {
    final dependsOn = {
      'firebase-ios-sdk': {
        'googleutilities',
        'promises',
        'nanopb',
        'googledatatransport',
      },
      'googledatatransport': {'nanopb', 'promises'},
      'googleutilities': <String>{},
      'nanopb': <String>{},
      'promises': <String>{},
    };
    test('dependents are found through the graph', () {
      expect(dependentsOf('promises', dependsOn), {
        'firebase-ios-sdk',
        'googledatatransport',
      });
      expect(dependentsOf('googleutilities', dependsOn), {'firebase-ios-sdk'});
    });
    test(
      'passes for the package and its dependents, fails for another package',
      () {
        final Set<String> dependents = dependentsOf('promises', dependsOn);
        expect(
          checkPackageChange(
            [
              _spawn('ObjcCompile', _pkg('promises', 'x')),
              _spawn('ObjcCompile', _pkg('firebase-ios-sdk', 'y')),
            ],
            package: 'promises',
            dependents: dependents,
          ),
          isEmpty,
        );
        expect(
          checkPackageChange(
            [
              _spawn('ObjcCompile', _pkg('promises', 'x')),
              _spawn('ObjcCompile', _pkg('googleutilities', 'z')),
            ],
            package: 'promises',
            dependents: dependents,
          ),
          hasLength(1),
        );
        expect(
          checkPackageChange(
            [_spawn('ObjcCompile', _pkg('firebase-ios-sdk', 'y'))],
            package: 'promises',
            dependents: dependents,
          ),
          hasLength(1),
        );
      },
    );
  });

  group('shape', () {
    final Map<String, int> budget = parseBudget(
      '# c\nObjcCompile 100\nSwiftCompile 6\n',
    );
    test('within 5 %, both ways', () {
      expect(
        checkShape({'ObjcCompile': 105, 'SwiftCompile': 6}, budget),
        isEmpty,
      );
      expect(
        checkShape({'ObjcCompile': 95, 'SwiftCompile': 6}, budget),
        isEmpty,
      );
    });
    test('fails above, below, and for a new mnemonic', () {
      expect(
        checkShape({'ObjcCompile': 106, 'SwiftCompile': 6}, budget),
        hasLength(1),
      );
      expect(
        checkShape({'ObjcCompile': 94, 'SwiftCompile': 6}, budget),
        hasLength(1),
      );
      expect(
        checkShape({
          'ObjcCompile': 100,
          'SwiftCompile': 6,
          'CppCompile': 1,
        }, budget),
        hasLength(1),
      );
      expect(checkShape({'ObjcCompile': 100}, budget), hasLength(1));
    });
    test('a malformed budget line is refused', () {
      expect(() => parseBudget('ObjcCompile many'), throwsFormatException);
    });
  });

  group('remote cache', () {
    final forbidden = {
      'checkout': '/tmp/a/ws',
      'home': '/Users/me',
      'host': 'build-host',
    };
    test('clean actions pass; each kind of leak fails', () {
      expect(
        checkNoHostText([
          _action(
            'ObjcCompile',
            _plugin,
            args: ['-iquote', 'external/x'],
            env: {'PATH': '/usr/bin'},
          ),
        ], forbidden),
        isEmpty,
      );
      expect(
        checkNoHostText([
          _action('ObjcCompile', _plugin, args: ['-I/tmp/a/ws/x']),
        ], forbidden),
        hasLength(1),
      );
      expect(
        checkNoHostText([
          _action('ObjcCompile', _plugin, env: {'HOME': '/Users/me'}),
        ], forbidden),
        hasLength(1),
      );
      expect(
        checkNoHostText([
          _action('ObjcCompile', _plugin, args: ['-DHOST=build-host']),
        ], forbidden),
        hasLength(1),
      );
    });
    test(
      'equal keys in two directories; a differing or missing action fails',
      () {
        final List<Action> a = [
          _action('ObjcCompile', _plugin, key: '1'),
          _action('SwiftCompile', _plugin, key: '2'),
        ];
        expect(
          checkEqualKeys(a, [
            _action('SwiftCompile', _plugin, key: '2'),
            _action('ObjcCompile', _plugin, key: '1'),
          ]),
          isEmpty,
        );
        expect(
          checkEqualKeys(a, [
            _action('ObjcCompile', _plugin, key: '1'),
            _action('SwiftCompile', _plugin, key: 'x'),
          ]),
          hasLength(1),
        );
        expect(
          checkEqualKeys(a, [_action('ObjcCompile', _plugin, key: '1')]),
          hasLength(1),
        );
      },
    );
    test('a local-only action may differ, a compile may not', () {
      final List<Action> a = [
        _action('SymlinkTree', '//:app', key: '1'),
        _action('ObjcCompile', _plugin, key: '1'),
      ];
      expect(
        checkEqualKeys(a, [
          _action('SymlinkTree', '//:app', key: '2'),
          _action('ObjcCompile', _plugin, key: '1'),
        ]),
        isEmpty,
      );
      expect(
        checkEqualKeys(a, [
          _action('SymlinkTree', '//:app', key: '2'),
          _action('ObjcCompile', _plugin, key: '2'),
        ]),
        hasLength(1),
      );
      expect(
        checkEqualKeys(a, [
          _action('SymlinkTree', '//:app', key: '2'),
          _action('ObjcCompile', _plugin, key: '2'),
        ], localOnly: {}),
        hasLength(2),
      );
    });
    test('compiles of packages: blocking requirements fail unless a reason is written', () {
      final Action ok = _action(
        'ObjcCompile',
        _pkg('promises', 'p'),
        info: {'requires-darwin': ''},
      );
      expect(checkRemoteCacheable([ok]), isEmpty);
      for (final tag in ['no-cache', 'local', 'no-remote']) {
        final Action bad = _action(
          'ObjcCompile',
          _pkg('promises', 'p'),
          info: {tag: ''},
        );
        expect(checkRemoteCacheable([bad]), hasLength(1), reason: tag);
        expect(
          checkRemoteCacheable([bad], allowed: {'ObjcCompile': 'a reason'}),
          isEmpty,
        );
      }
    });
    test('a check that saw no package compile fails', () {
      expect(
        checkRemoteCacheable([_action('ObjcCompile', _plugin)]),
        isNotEmpty,
      );
    });
  });

  group('app without a model', () {
    test('same counts pass, a changed count fails', () {
      expect(checkSameCounts({'ObjcCompile': 3}, {'ObjcCompile': 3}), isEmpty);
      expect(
        checkSameCounts({'ObjcCompile': 3}, {'ObjcCompile': 4}),
        hasLength(1),
      );
      expect(
        checkSameCounts(
          {'ObjcCompile': 3},
          {'ObjcCompile': 3, 'SwiftCompile': 1},
        ),
        hasLength(1),
      );
    });
  });
}
