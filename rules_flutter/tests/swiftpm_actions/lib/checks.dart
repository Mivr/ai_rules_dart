/// The assertions of the SwiftPM model's action tests. Each takes what a build reported and returns the
/// problems it found, none when the property holds: the tests of this directory feed each one a
/// build that breaks the property and see it fail.
library;

import 'actions.dart';

/// Mnemonics of the actions that compile or archive a package's sources.
const compileMnemonics = {
  'SwiftCompile',
  'ObjcCompile',
  'CppCompile',
  'CppArchive',
};

/// Execution requirements that keep an action out of the remote cache or off remote executors.
const blockingRequirements = {
  'no-cache',
  'no-remote',
  'no-remote-cache',
  'no-remote-exec',
  'local',
  'no-remote-cache-upload',
};

/// Nothing changed: the build runs no action. (Bazel counts one internal action, which spawns nothing.)
List<String> checkNothingRan(List<Spawn> spawns) => [
  for (final s in spawns)
    'an action ran in a build where nothing changed: ${s.mnemonic} ${s.label}',
];

/// A Swift file of one module changed. [module] is the text in the label of the module's own targets.
/// The module's own compile must have run, no compile of a package of the model, and, if the interface
/// did not change ([interfaceChanged] false), nothing beyond the module's own actions: an importer
/// whose input (the module's interface) is the same does not run again.
List<String> checkEdit(
  List<Spawn> spawns, {
  required String module,
  required bool interfaceChanged,
}) {
  final problems = <String>[];
  if (!spawns.any(
    (s) => s.mnemonic == 'SwiftCompile' && s.label.contains(module),
  )) {
    problems.add('the edit did not recompile the module $module');
  }
  for (final s in spawns) {
    if (swiftPackageOf(s.label) != null)
      problems.add(
        'the edit ran an action of a package of the model: ${s.mnemonic} ${s.label}',
      );
  }
  final others = spawns
      .where(
        (s) => !s.label.contains(module) && swiftPackageOf(s.label) == null,
      )
      .toList();
  if (interfaceChanged) {
    if (!others.any(
      (s) => s.mnemonic == 'ObjcLink' || s.mnemonic == 'CppLink',
    )) {
      problems.add(
        'the interface of the module changed and the app was not linked again',
      );
    }
  } else {
    for (final s in others) {
      problems.add(
        'the interface did not change but ${s.mnemonic} ${s.label} ran',
      );
    }
  }
  return problems;
}

/// A package's sources changed (what a new version is, to the build). The compile of that package must
/// have run and every package that ran must be it or [dependents] (packages that depend on it, by the
/// model's `deps`).
List<String> checkPackageChange(
  List<Spawn> spawns, {
  required String package,
  required Set<String> dependents,
}) {
  final problems = <String>[];
  final ran = {for (final s in spawns) ?swiftPackageOf(s.label)};
  if (!ran.contains(package))
    problems.add('the change to $package ran no action of $package');
  for (final p in ran) {
    if (p != package && !dependents.contains(p))
      problems.add('an action of $p ran: it does not depend on $package');
  }
  return problems;
}

/// The count of actions per mnemonic, from the actions of one configuration.
Map<String, int> countByMnemonic(Iterable<Action> actions) {
  final counts = <String, int>{};
  for (final a in actions) {
    counts[a.mnemonic] = (counts[a.mnemonic] ?? 0) + 1;
  }
  return counts;
}

/// `Mnemonic count` lines; `#` starts a comment.
Map<String, int> parseBudget(String text) {
  final budget = <String, int>{};
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final parts = line.split(RegExp(r'\s+'));
    if (parts.length != 2 || int.tryParse(parts[1]) == null)
      throw FormatException('not "Mnemonic count": $line');
    budget[parts[0]] = int.parse(parts[1]);
  }
  return budget;
}

/// The counts are within [tolerance] (a fraction) of the first measurement in [budget], both ways, and
/// no mnemonic is missing from either. A smaller build is a change too: it moves the budget on purpose.
List<String> checkShape(
  Map<String, int> counts,
  Map<String, int> budget, {
  double tolerance = 0.05,
}) {
  final problems = <String>[];
  for (final m in {...counts.keys, ...budget.keys}.toList()..sort()) {
    final want = budget[m];
    final have = counts[m] ?? 0;
    if (want == null) {
      problems.add('$m has $have actions and the budget has no line for it');
    } else if ((have - want).abs() > want * tolerance) {
      problems.add(
        '$m has $have actions, the budget is $want with ${(tolerance * 100).round()} % tolerance',
      );
    }
  }
  return problems;
}

/// No command line or environment value of any action holds one of [forbidden] (the checkout's path,
/// the home directory, the host name): an action that does cannot be a hit from another machine.
List<String> checkNoHostText(
  Iterable<Action> actions,
  Map<String, String> forbidden,
) {
  final problems = <String>[];
  for (final a in actions) {
    final texts = [
      ...a.arguments,
      ...a.environment.entries.map((e) => '${e.key}=${e.value}'),
    ];
    for (final entry in forbidden.entries) {
      if (entry.value.isEmpty) continue;
      for (final t in texts) {
        if (t.contains(entry.value)) {
          problems.add(
            '${a.mnemonic} ${a.label} has the ${entry.key} (${entry.value}) in "${_clip(t)}"',
          );
          break;
        }
      }
    }
  }
  return problems;
}

String _clip(String s) => s.length <= 160 ? s : '${s.substring(0, 160)}...';

/// The same workspace analysed from two directories has the same actions: equal keys for equal
/// (label, mnemonic). Nothing is rewritten: labels of the checkout's own repository are `//...` in both.
/// The [localOnly] mnemonics are Bazel's own, never run on an executor and never cached: they link the
/// runfiles of `//:app` to the checkout's files, so their key holds the checkout's path.
const localOnlyMnemonics = {'SourceSymlinkManifest', 'SymlinkTree'};

List<String> checkEqualKeys(
  Iterable<Action> a,
  Iterable<Action> b, {
  Set<String> localOnly = localOnlyMnemonics,
}) {
  Map<String, Set<String>> keys(Iterable<Action> actions) {
    final result = <String, Set<String>>{};
    for (final x in actions.where((x) => !localOnly.contains(x.mnemonic))) {
      (result['${x.mnemonic} ${x.label}'] ??= {}).add(x.key);
    }
    return result;
  }

  final ka = keys(a), kb = keys(b);
  final problems = <String>[];
  for (final id in {...ka.keys, ...kb.keys}.toList()..sort()) {
    final x = ka[id], y = kb[id];
    if (x == null || y == null) {
      problems.add('$id is in only one of the two directories');
    } else if (x.length != y.length || !x.containsAll(y)) {
      problems.add('$id has other action keys in the two directories');
    }
  }
  return problems;
}

/// Every compile of a package of the model may run remotely and be cached: no action of a package has a
/// requirement of [blockingRequirements], unless its mnemonic has a reason in [allowed].
List<String> checkRemoteCacheable(
  Iterable<Action> actions, {
  Map<String, String> allowed = const {},
}) {
  final problems = <String>[];
  var seen = 0;
  for (final a in actions) {
    if (swiftPackageOf(a.label) == null ||
        !compileMnemonics.contains(a.mnemonic))
      continue;
    seen++;
    final blocking = a.executionInfo.keys
        .where(blockingRequirements.contains)
        .toList();
    if (blocking.isNotEmpty && !allowed.containsKey(a.mnemonic)) {
      problems.add(
        '${a.mnemonic} ${a.label} has ${blocking.join(', ')} and no written reason',
      );
    }
  }
  if (seen == 0)
    problems.add(
      'no compile action of a package of the model was found: the check looked at nothing',
    );
  return problems;
}

/// The same per-mnemonic counts, exactly: an app without a model builds as it did.
List<String> checkSameCounts(Map<String, int> before, Map<String, int> after) {
  final problems = <String>[];
  for (final m in {...before.keys, ...after.keys}.toList()..sort()) {
    if ((before[m] ?? 0) != (after[m] ?? 0))
      problems.add(
        '$m: ${before[m] ?? 0} actions before, ${after[m] ?? 0} now',
      );
  }
  return problems;
}

/// The packages that depend on [package] directly or not, from `package -> packages it names in deps`.
Set<String> dependentsOf(String package, Map<String, Set<String>> dependsOn) {
  final result = <String>{};
  var grew = true;
  while (grew) {
    grew = false;
    for (final e in dependsOn.entries) {
      if (result.contains(e.key)) continue;
      if (e.value.contains(package) || e.value.any(result.contains)) {
        result.add(e.key);
        grew = true;
      }
    }
  }
  return result;
}
