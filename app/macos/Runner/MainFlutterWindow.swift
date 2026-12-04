import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var clipboardChannel: FlutterMethodChannel?
  private var pasteboardTimer: Timer?
  private var lastChangeCount: Int = NSPasteboard.general.changeCount

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    // Native clipboard-change notifications (I10). macOS has no push
    // notification for pasteboard changes, so poll changeCount natively
    // at 150ms — far cheaper than waking the Dart isolate every 500ms,
    // and quick enough that two rapid copies rarely lose the middle one.
    let channel = FlutterMethodChannel(
      name: "clip_sync/clipboard",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    self.clipboardChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      switch call.method {
      case "startListening":
        result(self.startPasteboardWatching())
      case "stopListening":
        self.stopPasteboardWatching()
        result(nil)
      case "getClipboardImage":
        // Phase 5: PNG first (most screenshots), then TIFF (what macOS
        // puts on the pasteboard for copied images). TIFF is handed
        // over as-is — Dart decodes it (package:image) and normalizes.
        result(self.readClipboardImage())
      case "setClipboardImage":
        // Phase 5: Dart hands over PNG bytes (base64); write them as
        // PNG so other apps can paste the image back.
        if let args = call.arguments as? [String: Any],
           let data = args["data"] as? String {
          result(self.writeClipboardImage(base64: data))
        } else {
          result(false)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    super.awakeFromNib()
  }

  private func startPasteboardWatching() -> Bool {
    if pasteboardTimer != nil { return true }
    lastChangeCount = NSPasteboard.general.changeCount
    pasteboardTimer = Timer.scheduledTimer(
      withTimeInterval: 0.15, repeats: true
    ) { [weak self] _ in
      guard let self = self else { return }
      let current = NSPasteboard.general.changeCount
      if current != self.lastChangeCount {
        self.lastChangeCount = current
        self.clipboardChannel?.invokeMethod(
          "onClipboardChanged", arguments: nil)
      }
    }
    return true
  }

  private func stopPasteboardWatching() {
    pasteboardTimer?.invalidate()
    pasteboardTimer = nil
  }

  private func readClipboardImage() -> [String: Any]? {
    let pb = NSPasteboard.general
    if let png = pb.data(forType: .png) {
      return ["format": "png", "data": png.base64EncodedString()]
    }
    if let tiff = pb.data(forType: .tiff) {
      return ["format": "tiff", "data": tiff.base64EncodedString()]
    }
    return nil
  }

  private func writeClipboardImage(base64: String) -> Bool {
    guard let data = Data(base64Encoded: base64),
          let image = NSImage(data: data),
          let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:])
    else { return false }
    let pb = NSPasteboard.general
    pb.clearContents()
    return pb.setData(png, forType: .png)
  }
}
