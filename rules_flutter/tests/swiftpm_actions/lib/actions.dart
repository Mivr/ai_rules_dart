/// Reads what Bazel reports about a build: `aquery --output=jsonproto` (the actions of a target) and
/// `--execution_log_json_file` (the actions a build ran).
library;

import 'dart:convert';

/// One action of `bazel aquery --output=jsonproto --include_commandline`.
class Action {
  Action({
    required this.label,
    required this.mnemonic,
    required this.key,
    required this.arguments,
    required this.environment,
    required this.executionInfo,
    required this.configuration,
  });

  /// The label of the target that owns the action, as `@@canonical//pkg:name`.
  final String label;
  final String mnemonic;

  /// Bazel's action key: a digest of the command line, the environment and the execution requirements.
  final String key;
  final List<String> arguments;
  final Map<String, String> environment;

  /// The execution requirements (`no-cache`, `requires-darwin`, ...), a value of '' for a bare tag.
  final Map<String, String> executionInfo;

  /// The mnemonic of the configuration the action was analysed in (`ios_sim_arm64-dbg-...`).
  final String configuration;
}

/// The actions of an `aquery` in `jsonproto` form. A [configurationContains] keeps the actions of the
/// configurations whose mnemonic has that text (the app's, not the tools' it needs).
List<Action> parseAquery(String jsonText, {String? configurationContains}) {
  final root = jsonDecode(jsonText) as Map<String, dynamic>;
  final labels = {
    for (final t
        in (root['targets'] as List? ?? const []).cast<Map<String, dynamic>>())
      t['id'] as int: t['label'] as String,
  };
  final configs = {
    for (final c
        in (root['configuration'] as List? ?? const [])
            .cast<Map<String, dynamic>>())
      c['id'] as int: c['mnemonic'] as String,
  };
  Map<String, String> pairs(Object? value) => {
    for (final p in (value as List? ?? const []).cast<Map<String, dynamic>>())
      p['key'] as String: (p['value'] as String?) ?? '',
  };
  final actions = <Action>[];
  for (final a
      in (root['actions'] as List? ?? const []).cast<Map<String, dynamic>>()) {
    final config = configs[a['configurationId']] ?? '';
    if (configurationContains != null &&
        !config.contains(configurationContains))
      continue;
    actions.add(
      Action(
        label: labels[a['targetId']] ?? '',
        mnemonic: a['mnemonic'] as String,
        key: a['actionKey'] as String,
        arguments: ((a['arguments'] as List?) ?? const []).cast<String>(),
        environment: pairs(a['environmentVariables']),
        executionInfo: pairs(a['executionInfo']),
        configuration: config,
      ),
    );
  }
  return actions;
}

/// One action a build ran, from `--execution_log_json_file`.
class Spawn {
  Spawn({
    required this.label,
    required this.mnemonic,
    required this.cacheHit,
    required this.remotable,
    required this.cacheable,
  });
  final String label;
  final String mnemonic;
  final bool cacheHit;
  final bool remotable;
  final bool cacheable;
}

/// The spawns of an execution log: pretty-printed JSON objects, one after the other, in no array. An
/// empty log (a build that ran nothing) gives none.
List<Spawn> parseExecutionLog(String text) {
  final spawns = <Spawn>[];
  var depth = 0;
  var start = -1;
  var inString = false;
  var escaped = false;
  for (var i = 0; i < text.length; i++) {
    final c = text[i];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (c == r'\') {
        escaped = true;
      } else if (c == '"') {
        inString = false;
      }
      continue;
    }
    if (c == '"') {
      inString = true;
    } else if (c == '{') {
      if (depth == 0) start = i;
      depth++;
    } else if (c == '}') {
      depth--;
      if (depth == 0) {
        final o =
            jsonDecode(text.substring(start, i + 1)) as Map<String, dynamic>;
        spawns.add(
          Spawn(
            label: (o['targetLabel'] as String?) ?? '',
            mnemonic: (o['mnemonic'] as String?) ?? '',
            cacheHit: (o['cacheHit'] as bool?) ?? false,
            remotable: (o['remotable'] as bool?) ?? false,
            cacheable: (o['cacheable'] as bool?) ?? false,
          ),
        );
      }
    }
  }
  return spawns;
}

/// The package of a model repository's label (`...+swift_<identity>_<sha256>//:Target`), or null for a
/// label that belongs to none. The identity is what the model calls the package.
String? swiftPackageOf(String label) {
  final m = RegExp(r'\+swift_(.+?)_[0-9a-f]{64}//').firstMatch(label);
  return m?.group(1);
}
