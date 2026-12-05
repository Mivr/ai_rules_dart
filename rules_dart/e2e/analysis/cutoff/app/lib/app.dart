// The type of `total` is inferred, so it follows `base.count`.
// ignore_for_file: specify_nonobvious_property_types

import 'package:base/base.dart' as base;

/// The count, with its type taken from [base.count].
final total = base.count();

/// One more than [total].
int plusOne() => total + 1;
