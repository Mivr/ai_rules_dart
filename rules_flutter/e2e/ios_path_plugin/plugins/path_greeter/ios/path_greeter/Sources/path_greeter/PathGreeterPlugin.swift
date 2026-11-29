import Flutter
import UIKit

// The Swift half of the plugin: one line of its own, and one from its Objective-C half
// (`RdfObjcGreeting`, a public header of the same module).
public class PathGreeterPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "path_greeter", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(PathGreeterPlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "swiftLine":
      result("swift says v1")
    case "objcLine":
      result(RdfObjcGreeting.line())
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
