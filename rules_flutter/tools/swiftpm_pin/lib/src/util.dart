/// What every part of the SwiftPM pin shares: the refusal, canonical JSON, hashes.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// A refusal: what is wrong and how to fix it. The tool prints the message and exits 1.
class PinException implements Exception {
  /// A refusal that says [message].
  PinException(this.message);

  /// What to tell the user.
  final String message;

  @override
  String toString() => message;
}

/// The model schema this tool writes and reads.
const int modelSchema = 1;

/// [value] as the model file's bytes: keys sorted, one space of indent, a final newline. Equal inputs
/// give equal bytes.
String canonicalJson(Object? value) =>
    '${const JsonEncoder.withIndent(' ').convert(_sorted(value))}\n';

Object? _sorted(Object? value) {
  if (value is Map) {
    final List<String> keys = value.keys.cast<String>().toList()..sort();
    return {for (final String k in keys) k: _sorted(value[k])};
  }
  if (value is List) return [for (final Object? v in value) _sorted(v)];
  return value;
}

/// `sha256:<hex>` of [bytes], the spelling of the model's `inputs`.
String sha(List<int> bytes) => 'sha256:${sha256.convert(bytes)}';

/// `sha256:<hex>` of the file at [path], or `null` when there is none.
String? fileSha(String path) {
  final file = File(path);
  return file.existsSync() ? sha(file.readAsBytesSync()) : null;
}
