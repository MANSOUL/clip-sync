import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    // Phase 5: clipboard images (read the foreground pasteboard, write
    // an image back). Same channel name as desktop/Android; the Dart
    // side only hands over raw PNG bytes + a format tag. The messenger
    // comes from the application registrar — the implicit-engine
    // bridge itself has no binaryMessenger member.
    let channel = FlutterMethodChannel(
      name: "clip_sync/clipboard",
      binaryMessenger: engineBridge.applicationRegistrar.messenger())
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "getClipboardImage":
        if let image = UIPasteboard.general.image,
           let png = image.pngData() {
          result(["format": "png", "data": png.base64EncodedString()])
        } else {
          result(nil)
        }
      case "setClipboardImage":
        guard let args = call.arguments as? [String: Any],
              let b64 = args["data"] as? String,
              let data = Data(base64Encoded: b64),
              let image = UIImage(data: data)
        else {
          result(false)
          return
        }
        UIPasteboard.general.image = image
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
