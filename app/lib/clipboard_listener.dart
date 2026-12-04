import 'dart:async';

import 'package:flutter/services.dart';

/// Native clipboard-change notifications on desktop (I10).
///
/// macOS has no push notification for pasteboard changes, so the runner
/// polls NSPasteboard.changeCount natively (~150ms) and calls back here;
/// Windows uses the real clipboard listener (WM_CLIPBOARDUPDATE). Either
/// way this fires much sooner than the 500ms Dart poll, so two quick
/// copies in a row are far less likely to lose the middle one.
///
/// Returns false from [start] when the platform has no implementation
/// (mobile, or a runner too old to have the channel) — the caller then
/// falls back to the 500ms timer poll.
class ClipboardListener {
  static const _channel = MethodChannel('clip_sync/clipboard');

  bool _listening = false;

  bool get isListening => _listening;

  /// Start native notifications. [onChanged] fires on every clipboard
  /// change the platform reports. Returns true when the native side
  /// accepted the subscription.
  Future<bool> start(VoidCallback onChanged) async {
    if (_listening) return true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onClipboardChanged') onChanged();
    });
    try {
      final ok = await _channel.invokeMethod<bool>('startListening');
      _listening = ok == true;
    } catch (_) {
      _listening = false;
    }
    return _listening;
  }

  Future<void> stop() async {
    if (!_listening) return;
    _listening = false;
    try {
      await _channel.invokeMethod<void>('stopListening');
    } catch (_) {
      // Runner gone or never had the channel; nothing to clean up.
    }
  }
}
