import 'package:mid/mid.dart';

/// Uses `Mid` and what it inherits from `Base`, which `//app` does not
/// import and `//mid` does.
String report() => '${mid.describe()} ${mid.value}';
