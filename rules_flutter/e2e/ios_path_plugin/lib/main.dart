// One line per call into a plugin's native side on the console. The path plugin answers from its
// Swift file and from its Objective-C file; an edit of either shows in the next launch.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:path_greeter/path_greeter.dart';
import 'package:url_launcher/url_launcher.dart';

Future<void> _probe(String plugin, Future<Object?> Function() call) async {
  try {
    final result = await call().timeout(const Duration(seconds: 20));
    debugPrint('rdf-path $plugin OK $result');
  } on Object catch (error) {
    debugPrint('rdf-path $plugin ERR ${error.runtimeType}');
  }
}

Future<void> probePlugins() async {
  await _probe('url_launcher', () => canLaunchUrl(Uri.parse('https://example.com')));
  await _probe('path_greeter.swift', PathGreeter.swiftLine);
  await _probe('path_greeter.objc', PathGreeter.objcLine);
  debugPrint('rdf-path done');
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  unawaited(probePlugins());
  runApp(const MaterialApp(home: Scaffold(body: Center(child: Text('rdf-ios-path-plugin')))));
}
