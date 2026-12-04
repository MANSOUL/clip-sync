import 'dart:convert';

import 'package:flutter/services.dart';

/// Text shared into the app from other apps on Android (I11):
/// ACTION_SEND (share menu) and ACTION_PROCESS_TEXT (selected-text menu).
/// The native side holds the text until Dart asks for it (cold start) or
/// pushes it through the channel (app already running).
///
/// Phase 5: ACTION_SEND with an image (EXTRA_STREAM) works the same
/// way — the native side hands over base64 image bytes through
/// onSharedImage / getInitialSharedImage, and Dart syncs them like a
/// normal copy (see SyncService.shareImage).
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

  /// Image delivered with the launch intent, if any (base64). One-shot.
  Future<Uint8List?> getInitialImage() async {
    try {
      final b64 =
          await _channel.invokeMethod<String?>('getInitialSharedImage');
      if (b64 == null || b64.isEmpty) return null;
      return base64.decode(b64);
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

  /// Texts and images arriving while the app is already running.
  /// [onImage] receives the raw shared image bytes.
  void setListenerWithImage(
    void Function(String text) onText,
    void Function(Uint8List bytes) onImage,
  ) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onSharedText') {
        final text = call.arguments as String?;
        if (text != null && text.isNotEmpty) onText(text);
      } else if (call.method == 'onSharedImage') {
        final b64 = call.arguments as String?;
        if (b64 != null && b64.isNotEmpty) {
          try {
            onImage(base64.decode(b64));
          } catch (_) {
            // Bad base64 from the native side: ignore, never crash.
          }
        }
      }
    });
  }
}
