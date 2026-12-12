/// Running `swift package ...` and downloading archives, as the pin needs them. Both are
/// replaceable by environment (`SWIFTPM_PIN_SWIFT`, `SWIFTPM_PIN_CURL`) so that a test runs the pin
/// against a stub.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:swiftpm_pin/src/util.dart';

/// A `swift` executable and what it was asked, so that the pin can count its calls.
class Swift {
  /// Runs [executable] with [environment].
  Swift(this.executable, this.environment);

  /// The program to start: `swift`, or the stub of a test.
  final String executable;

  /// The environment of every call.
  final Map<String, String> environment;

  /// The toolchain's version (`6.4.2`), from `swift --version`.
  Future<String> version() async {
    final String out = await _run(['--version'], null);
    final RegExpMatch? m = RegExp(r'[Ss]wift version (\d+(?:\.\d+)*)')
        .firstMatch(out);
    if (m == null) {
      throw PinException(
        '`$executable --version` did not say "Swift version <x.y.z>":\n${_cut(out)}',
      );
    }
    return m.group(1)!;
  }

  /// `swift package --package-path <dir> --scratch-path <scratch> <args>`; its standard output.
  Future<String> package(
    String dir,
    String scratch,
    List<String> args,
  ) => _run([
    'package',
    '--package-path',
    dir,
    '--scratch-path',
    scratch,
    ...args,
  ], dir);

  Future<String> _run(List<String> args, String? where) async {
    final ProcessResult r;
    try {
      r = await Process.run(
        executable,
        args,
        environment: environment,
        includeParentEnvironment: false,
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
    } on ProcessException catch (e) {
      throw PinException(
        'cannot run `$executable`: ${e.message}. The pin needs a Swift toolchain (macOS: Xcode); '
        '`-- --check` does not',
      );
    }
    if (r.exitCode != 0) {
      throw PinException(
        '`swift ${args.join(' ')}` failed with ${r.exitCode}${where == null ? '' : ' in $where'}:\n'
        '${_cut('${r.stderr}'.isEmpty ? '${r.stdout}' : '${r.stderr}')}',
      );
    }
    return '${r.stdout}';
  }
}

String _cut(String text) {
  final List<String> lines = const LineSplitter().convert(text);
  return lines.length <= 20
      ? text.trim()
      : '${lines.take(20).join('\n')}\n... (${lines.length - 20} more lines)';
}

/// The sha256 of the bytes at [url], downloaded with [curl].
Future<String> archiveSha256(
  String curl,
  Map<String, String> environment,
  String url,
) async {
  final Process process;
  try {
    process = await Process.start(
      curl,
      ['-fsSL', '--', url],
      environment: environment,
      includeParentEnvironment: false,
    );
  } on ProcessException catch (e) {
    throw PinException('cannot run `$curl` to download $url: ${e.message}');
  }
  final sink = _DigestSink();
  final ByteConversionSink input = sha256.startChunkedConversion(sink);
  final Future<String> errors = process.stderr.transform(utf8.decoder).join();
  await process.stdout.forEach(input.add);
  input.close();
  final int code = await process.exitCode;
  if (code != 0) {
    throw PinException(
      'downloading $url failed with $code: ${_cut(await errors)}',
    );
  }
  return '${sink.value}';
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
