import 'package:closure_base/base.dart';
import 'package:closure_cycle_a/a.dart';

/// [a] plus [base].
int b() => a() + base();
