import 'package:app/app.dart';

Future<void> main() async {
  final int ws = (await workspaceResult()).v;
  print('closed ${report()} ${await external()} $ws');
}
