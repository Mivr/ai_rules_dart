import 'package:unused_f/sub.dart';

export 'package:unused_f/sub.dart' show Sub;

/// A constant whose value comes from `Base`'s const constructor, in a module
/// this one reaches only through `Sub`'s.
const Object superConst = Sub();
