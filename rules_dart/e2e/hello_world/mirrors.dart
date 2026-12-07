import 'dart:io';
// The program exists to show that a kernel takes `dart:mirrors`.
// ignore: deprecated_member_use
import 'dart:mirrors';

void main() {
  stdout.writeln('mirrors=${reflect('x').type.simpleName}');
}
