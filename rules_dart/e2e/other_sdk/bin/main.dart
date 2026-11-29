import 'dart:io';

import 'package:other_sdk/other_sdk.dart';

void main() {
  stdout
    ..writeln('Dart ${Platform.version.split(' ').first}')
    ..writeln(joinAll(['usr', 'local', 'bin']));
}
