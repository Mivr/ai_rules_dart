import 'package:flutter/services.dart';

/// A plugin of the app's workspace: each call answers from one half of its iOS side.
class PathGreeter {
  static const MethodChannel _channel = MethodChannel('path_greeter');

  /// The line of the plugin's Swift file.
  static Future<String?> swiftLine() => _channel.invokeMethod<String>('swiftLine');

  /// The line of the plugin's Objective-C file.
  static Future<String?> objcLine() => _channel.invokeMethod<String>('objcLine');
}
