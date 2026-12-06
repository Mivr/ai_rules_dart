import 'package:base/base.dart';
import 'package:mid/mid.dart';

/// `base` is reached through `//mid` only: an undeclared import.
String report() => '${greeting()} ${mid.value}';
