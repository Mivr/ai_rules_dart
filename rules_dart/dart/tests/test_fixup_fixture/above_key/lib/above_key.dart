// Reads `dart.vm.product` through a library that reads it.
import 'package:test_fixup_reads_key/reads_key.dart';

/// The value.
bool get productSeenThrough => productWhereCompiled;
