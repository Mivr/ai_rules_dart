import 'package:app/app.dart';

Future<void> main() async =>
    print('closed ${report()} ${(await compute()).v}');
