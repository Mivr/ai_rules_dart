import 'dart:io';

import 'package:swiftpm_pin/swiftpm_pin.dart';

Future<void> main(List<String> args) async {
  exit(await swiftpmPin(args));
}
