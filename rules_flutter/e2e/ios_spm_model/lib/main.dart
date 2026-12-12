import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/widgets.dart';

// The plugins are only in the app's Dart graph; nothing here talks to Firebase.
// ignore: unused_element
Future<void> _unused() async {
  await Firebase.initializeApp();
  await FirebaseMessaging.instance.getToken();
}

void main() {
  runApp(
    const Directionality(
      textDirection: TextDirection.ltr,
      child: Text('ios_spm_model'),
    ),
  );
}
