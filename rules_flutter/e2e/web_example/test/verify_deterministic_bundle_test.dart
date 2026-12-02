/// Verifies that one bundle built twice, as `:app_js` and `:app_js_twin`,
/// comes out byte for byte the same.
///
/// Flutter's tool versions the service worker with a random number, written
/// into `flutter_bootstrap.js` and `index.html` (and so into the hashes of
/// `flutter_service_worker.js`); the rules replace it with a hash of the
/// bundle. Anything random in a bundle makes every build of it new, so a
/// cache never serves it or anything packaged from it.
///
/// Runs as a Bazel dart_test with the bundles as data dependencies.
library;

// This script's diagnostics are its product: it reports what it found in
// the built artifact to the bazel test log, so `print` is its output
// channel rather than a stray debugging statement.
// ignore_for_file: avoid_print

import 'dart:io';

/// Every file under [dir], by its path relative to [dir].
Map<String, File> _files(Directory dir) => <String, File>{
  for (final File file in dir.listSync(recursive: true).whereType<File>())
    file.path.substring(dir.path.length + 1): file,
};

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

void main() {
  final testSrcDir = Platform.environment['TEST_SRCDIR'];
  final testWorkspace = Platform.environment['TEST_WORKSPACE'];
  if (testSrcDir == null || testWorkspace == null) {
    stderr.writeln('Missing TEST_SRCDIR or TEST_WORKSPACE env vars');
    exit(1);
  }
  final root = '$testSrcDir/$testWorkspace';
  final first = _files(Directory('$root/app_js_web'));
  final second = _files(Directory('$root/app_js_twin_web'));

  final differences = <String>[
    for (final path in <String>{...first.keys, ...second.keys})
      if (first[path] == null || second[path] == null)
        '$path is in only one bundle'
      else if (!_same(
        first[path]!.readAsBytesSync(),
        second[path]!.readAsBytesSync(),
      ))
        '$path differs',
  ]..sort();
  if (!first.containsKey('flutter_bootstrap.js') ||
      !first.containsKey('flutter_service_worker.js')) {
    differences.add('the bundle has no flutter_bootstrap.js or service worker');
  }
  if (differences.isNotEmpty) {
    differences.forEach(stderr.writeln);
    exit(1);
  }
  print('${first.length} files, the same in both builds.');
}
