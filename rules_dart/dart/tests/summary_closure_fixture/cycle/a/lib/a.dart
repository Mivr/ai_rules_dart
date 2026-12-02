import 'package:closure_cycle_b/b.dart';

/// One.
int a() => 1;

/// The other member's value.
int viaB() => b();
