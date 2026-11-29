import 'dart:io';

import 'package:apple_pin/apple_pin.dart';

Future<void> main(List<String> args) async {
  exit(await applePin(args));
}
