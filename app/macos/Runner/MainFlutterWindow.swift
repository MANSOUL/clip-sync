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
}
