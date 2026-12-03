import 'dart:io';

import 'package:flutter_dev/src/defines.dart';
import 'package:test/test.dart';

void main() {
  test('AppDefines.environment: the file, then the defines', () {
    final Directory tmp = Directory.systemTemp.createTempSync('defines_test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final file = File('${tmp.path}/app.dart_defines')
      ..writeAsStringSync('-DA=1\n-DB=2=3\n\n-DC=x\n');
    expect(
      AppDefines(
        defines: <String>['C=y', 'D='],
        definesFile: file.path,
      ).environment(),
      <String, String>{'A': '1', 'B': '2=3', 'C': 'y', 'D': ''},
    );
    expect(
      AppDefines(defines: <String>['A=1'], definesFile: null).environment(),
      <String, String>{'A': '1'},
    );
  });

  test('StockArgs.parse: defines in each spelling, the last one winning', () {
    final args = StockArgs.parse(<String>[
      '-d',
      'emulator-5554',
      '--dart-define=A=1',
      '--dart-define',
      'B=2',
      '-DC=3',
      '-D',
      'D=4',
      '--dart-defines=E=5',
      '--dart-define=A=6',
      '--flavor',
      'dev',
      '--no-track-widget-creation',
    ]);
    expect(args.defines, <String, String>{
      'A': '6',
      'B': '2',
      'C': '3',
      'D': '4',
      'E': '5',
    });
    expect(args.flavor, 'dev');
    expect(args.trackWidgetCreation, isFalse);
    expect(args.definesFromFile, isFalse);
    expect(args.frontEndOption, isNull);
    expect(StockArgs.parse(<String>['--flavor=qa']).flavor, 'qa');
    expect(StockArgs.parse(<String>[]).trackWidgetCreation, isNull);
    expect(
      StockArgs.parse(<String>['--dart-define-from-file=env.json'])
          .definesFromFile,
      isTrue,
    );
    expect(
      StockArgs.parse(<String>['--enable-experiment=x']).frontEndOption,
      '--enable-experiment',
    );
  });

  group('appDefineArgs', () {
    const env = <String, String>{
      'APP_ENV': 'dev',
      'API_URL': 'https://dev.example.com/a=b,c',
      'FLUTTER_APP_FLAVOR': 'dev',
    };
    List<String> argsFor(List<String> given) =>
        appDefineArgs(env, StockArgs.parse(given));

    test(
      'no flags: every app define, sorted, but the ones the stock tool sets',
      () {
        expect(argsFor(<String>[]), <String>[
          '--dart-define=API_URL=https://dev.example.com/a=b,c',
          '--dart-define=APP_ENV=dev',
        ]);
      },
    );

    test("a user's define overrides the app's, and adds to them", () {
      expect(
        argsFor(<String>['-DAPP_ENV=prod', '--dart-define=EXTRA=1']),
        <String>[
          '--dart-define=API_URL=https://dev.example.com/a=b,c',
        ],
      );
    });

    test('a flavor stays with the stock tool: --flavor, never a define', () {
      expect(
        argsFor(<String>['--flavor', 'prod']),
        isNot(contains(startsWith('--dart-define=FLUTTER_APP_FLAVOR'))),
      );
    });

    test('none with a defines file, whose entries a define would override', () {
      expect(argsFor(<String>['--dart-define-from-file=env.json']), isEmpty);
    });
  });
}
