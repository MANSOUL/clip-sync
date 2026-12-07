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
    // PNG first (screenshots, browser copy-image), then the other
    // UTIs apps actually put on the pasteboard, TIFF last (what
    // macOS itself offers for copied images). All handed over
    // as-is — Dart decodes and normalizes (package:image).
    let candidates: [(NSPasteboard.PasteboardType, String)] = [
      (.png, "png"),
      (NSPasteboard.PasteboardType("public.jpeg"), "jpeg"),
      (NSPasteboard.PasteboardType("public.webp"), "webp"),
      (.tiff, "tiff"),
    ]
    for (type, format) in candidates {
      if let data = pb.data(forType: type) {
        return ["format": format, "data": data.base64EncodedString()]
      }
    }
    return nil
  }

  private func writeClipboardImage(base64: String) -> Bool {
    guard let png = Data(base64Encoded: base64) else { return false }
    let pb = NSPasteboard.general
    pb.clearContents()
    // PNG as-is (no re-encode), plus TIFF for apps that only paste
    // TIFF. Success means at least the PNG landed.
    var types: [NSPasteboard.PasteboardType] = [.png]
    var tiff: Data? = nil
    if let image = NSImage(data: png), let rep = image.tiffRepresentation {
      tiff = rep
      types.append(.tiff)
    }
    pb.declareTypes(types, owner: nil)
    var ok = pb.setData(png, forType: .png)
    if let tiff = tiff {
      ok = pb.setData(tiff, forType: .tiff) || ok
    }
    return ok
  }
}
