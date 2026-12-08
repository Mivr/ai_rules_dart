import 'dart:io';

import 'package:oldest_sdk/oldest_sdk.dart';

void main() {
  stdout
    ..writeln('Dart ${Platform.version.split(' ').first}')
    ..writeln(joinAll(['usr', 'local', 'bin']));
}
