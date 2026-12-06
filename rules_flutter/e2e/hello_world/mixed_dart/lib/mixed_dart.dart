import 'package:mixed_pure/pure.dart';

export 'package:mixed_pure/pure.dart' show Pure;

/// Names `Pure` in a signature, so this module's outline names `mixed_pure`.
Future<Pure> computePure() async => const Pure(3);
