/// E2E test: verifies federated plugin resolution in generated Linux registrants.
///
/// In each scenario:
/// 1. `app_sp_wrapper` (deps `fed_sp` and `fed_wrapper`): registers `fed_sp_linux`
///    and not `fed_alt_linux`.
/// 2. `app_sp_chain` (deps `fed_sp` and `fed_chain`): registers `fed_sp_linux`
///    and not `fed_alt_linux`.
/// 3. `app_sp_alt_linux` (deps `fed_sp` and `fed_alt_linux` directly): registers
///    `fed_alt_linux` and not `fed_sp_linux`.
/// 4. `app_wrapper_only` (deps `fed_wrapper`, a plain Dart package over
///    `fed_alt_linux`): registers `fed_alt_linux`, the one implementation.
/// 5. `app_alt_via_dart_hop` (deps `fed_sp`, and `fed_alt_linux` through the
///    app's own plain Dart library `//hop`): registers `fed_alt_linux` and not
///    `fed_sp_linux`, as 3 does.
///
/// `fed_alt_linux` and the plain Dart package `fed_alt_helper` depend on each
/// other, so the hub merges them into one spoke. The alternative still
/// implements `fed_sp` (1 and 2 do not register it beside the default), and an
/// application that depends on it names it (3 registers it, not the default).
///
/// And `app_sp_wrapper` reaches `fed_alt_linux` through `fed_wrapper`: it is
/// among the plugins the application registers from, not direct, so the
/// endorsed default wins over it rather than it going unseen.
library;

import 'dart:io';

const _defaultPlugin = 'fed_sp_linux';
const _defaultPluginClass = 'FedSpLinuxPlugin';

const _altPlugin = 'fed_alt_linux';
const _altPluginClass = 'FedAltLinuxPlugin';

String _resolvePath(String relativePath) {
  final srcDir = Platform.environment['TEST_SRCDIR'];
  final workspace = Platform.environment['TEST_WORKSPACE'];
  if (srcDir != null && workspace != null) {
    final file = File('$srcDir/$workspace/$relativePath');
    if (file.existsSync()) {
      return file.path;
    }
  }
  final runfilesDir = Platform.environment['RUNFILES_DIR'];
  if (runfilesDir != null && workspace != null) {
    final file = File('$runfilesDir/$workspace/$relativePath');
    if (file.existsSync()) {
      return file.path;
    }
  }
  final local = File(relativePath);
  if (local.existsSync()) {
    return local.path;
  }
  stderr.writeln('Error: $relativePath was not found');
  exit(1);
}

bool _verifyRegistrant({
  required String application,
  required String relativeFile,
  required String expectedPlugin,
  required String expectedClass,
  required String forbiddenPlugin,
  required String forbiddenClass,
}) {
  final fullPath = _resolvePath(relativeFile);
  final content = File(fullPath).readAsStringSync();
  var passed = true;

  if (!content.contains(expectedClass)) {
    stderr.writeln(
      'FAIL: application $application: file $relativeFile does not register $expectedPlugin',
    );
    passed = false;
  }

  if (content.contains(forbiddenClass)) {
    stderr.writeln(
      'FAIL: application $application: file $relativeFile unexpectedly registers $forbiddenPlugin',
    );
    passed = false;
  }

  if (passed) {
    stdout.writeln(
      'ok: application $application correctly registers $expectedPlugin in $relativeFile',
    );
  }

  return passed;
}

bool _verifyPluginSet({
  required String application,
  required String relativeFile,
  required Map<String, String> expected,
}) {
  final lines = File(_resolvePath(relativeFile)).readAsLinesSync();
  final found = {
    for (final line in lines.where((l) => l.isNotEmpty))
      line.split(' ').first: line.split(' ').last,
  };
  var passed = true;
  for (final MapEntry(key: plugin, value: kind) in expected.entries) {
    if (found[plugin] != kind) {
      stderr.writeln(
        'FAIL: application $application: expected $plugin $kind among its '
        'plugins, found ${found[plugin] ?? 'none'} in $relativeFile',
      );
      passed = false;
    }
  }
  if (passed) {
    stdout.writeln(
      'ok: application $application registers from ${expected.keys.join(', ')}',
    );
  }
  return passed;
}

void main() {
  final results = [
    _verifyPluginSet(
      application: 'app_sp_wrapper',
      relativeFile: 'app_sp_wrapper_plugins.txt',
      expected: const {
        'fed_sp': 'direct',
        'fed_sp_linux': 'indirect',
        _altPlugin: 'indirect',
      },
    ),
    _verifyRegistrant(
      application: 'app_sp_wrapper',
      relativeFile: 'app_sp_wrapper_registrant_native_plugin_registrant.cc',
      expectedPlugin: _defaultPlugin,
      expectedClass: _defaultPluginClass,
      forbiddenPlugin: _altPlugin,
      forbiddenClass: _altPluginClass,
    ),
    _verifyRegistrant(
      application: 'app_sp_chain',
      relativeFile: 'app_sp_chain_registrant_native_plugin_registrant.cc',
      expectedPlugin: _defaultPlugin,
      expectedClass: _defaultPluginClass,
      forbiddenPlugin: _altPlugin,
      forbiddenClass: _altPluginClass,
    ),
    _verifyRegistrant(
      application: 'app_sp_alt_linux',
      relativeFile: 'app_sp_alt_linux_registrant_native_plugin_registrant.cc',
      expectedPlugin: _altPlugin,
      expectedClass: _altPluginClass,
      forbiddenPlugin: _defaultPlugin,
      forbiddenClass: _defaultPluginClass,
    ),
    _verifyRegistrant(
      application: 'app_alt_via_dart_hop',
      relativeFile:
          'app_alt_via_dart_hop_registrant_native_plugin_registrant.cc',
      expectedPlugin: _altPlugin,
      expectedClass: _altPluginClass,
      forbiddenPlugin: _defaultPlugin,
      forbiddenClass: _defaultPluginClass,
    ),
    _verifyRegistrant(
      application: 'app_wrapper_only',
      relativeFile: 'app_wrapper_only_registrant_native_plugin_registrant.cc',
      expectedPlugin: _altPlugin,
      expectedClass: _altPluginClass,
      forbiddenPlugin: _defaultPlugin,
      forbiddenClass: _defaultPluginClass,
    ),
  ];

  if (results.contains(false)) {
    exit(1);
  }
}
