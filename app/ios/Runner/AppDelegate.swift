import Flutter
import UIKit
import UniformTypeIdentifiers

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
        // hasImages is a detection API: it does not trigger the
        // iOS 16+ paste-permission prompt. Only touch the actual
        // content when an image is really there — Dart checks on
        // every resume/manual sync, and prompting when the
        // clipboard holds plain text would be hostile.
        guard UIPasteboard.general.hasImages,
              let image = UIPasteboard.general.image,
              let png = image.pngData()
        else {
          result(nil)
          return
        }
        result(["format": "png", "data": png.base64EncodedString()])
      case "setClipboardImage":
        guard let args = call.arguments as? [String: Any],
              let b64 = args["data"] as? String,
              let data = Data(base64Encoded: b64)
        else {
          result(false)
          return
        }
        // Store the PNG bytes as-is (no UIImage re-encode round
        // trip); fall back to the image API if the data is not a
        // decodable PNG.
        if UIImage(data: data) != nil {
          UIPasteboard.general.setItems(
            [[UTType.png.identifier: data]])
          result(true)
        } else {
          result(false)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
