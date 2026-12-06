import 'package:mixed_dart/mixed_dart.dart';

/// Reaches `Pure` through `mixed_dart`, which re-exports it from `mixed_pure`:
/// this module depends on neither `mixed_pure` nor imports it.
Future<int> flutterValue() async => (await computePure()).value;
