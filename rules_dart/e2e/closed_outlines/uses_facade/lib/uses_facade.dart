import 'package:facade/facade.dart';

/// Names `Result`, which `@closed_outlines_ext` re-exports from a library only
/// its `impl.dart` imports: the outline records the name and carries nothing,
/// and every dependent declares the external module.
Future<Result> compute() async => runImpl();
