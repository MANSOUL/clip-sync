import 'package:flutter/services.dart';

/// Text shared into the app from other apps on Android (I11):
/// ACTION_SEND (share menu) and ACTION_PROCESS_TEXT (selected-text menu).
/// The native side holds the text until Dart asks for it (cold start) or
/// pushes it through the channel (app already running).
class ShareIntent {
  static const _channel = MethodChannel('clip_sync/share');

  /// Text delivered with the launch intent, if any. One-shot: the native
  /// side clears it after the first read.
  Future<String?> getInitialText() async {
    try {
      return await _channel.invokeMethod<String?>('getInitialSharedText');
    } catch (_) {
      return null;
    }
  }

  /// Tell the native side Dart is listening; texts arriving afterwards
  /// are pushed through onSharedText instead of being stashed.
  Future<void> notifyReady() async {
    try {
      await _channel.invokeMethod<void>('shareReady');
    } catch (_) {
      // No native implementation (e.g. iOS/desktop): sharing is
      // Android-only, nothing to signal.
    }
  }

  /// Texts arriving while the app is already running.
  void setListener(void Function(String text) onText) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onSharedText') {
        final text = call.arguments as String?;
        if (text != null && text.isNotEmpty) onText(text);
      }
    });
  }
}
