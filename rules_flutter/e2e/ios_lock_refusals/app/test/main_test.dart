import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:own_registrant/main.dart' as app;

void main() {
  testWidgets('the app shows its name', (tester) async {
    app.main();
    await tester.pump();
    expect(find.text('own_registrant'), findsOneWidget);
  });
}
