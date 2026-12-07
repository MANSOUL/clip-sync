import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import 'image_clip.dart';
import 'platform_info.dart';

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
///
/// Phase 5: the same channel also carries images. The native side only
/// hands over raw bytes + a format tag — decoding, resizing and
/// re-encoding all happen in Dart (see image_clip.dart), so the image
/// path is unit-testable without a device.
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

  /// Read an image from the clipboard (Phase 5). Returns null when
  /// the clipboard holds no image or the platform has no image
  /// implementation — null is "no image", never an error.
  ///
  /// The format tag tells Dart how to decode the bytes: 'png' /
  /// 'jpeg' / 'tiff' / 'webp' are passed straight to the image
  /// decoder, 'dib' is Windows CF_DIB (a BMP without its file
  /// header, see [ImageClip.dibToBmp]).
  Future<({String format, Uint8List bytes})?> readImage() async {
    try {
      final result = await _channel
          .invokeMapMethod<String, dynamic>('getClipboardImage');
      if (result == null) return null;
      final data = result['data'] as String?;
      final format = result['format'] as String?;
      if (data == null || data.isEmpty || format == null) return null;
      return (format: format, bytes: base64.decode(data));
    } catch (_) {
      return null;
    }
  }

  /// Write a PNG image to the clipboard (Phase 5, restoring an image
  /// from history). Returns false when the platform cannot do it —
  /// the caller reports "写入剪切板失败" and leaves state alone.
  ///
  /// Windows gets BOTH formats in one clipboard session: the
  /// registered "PNG" format (lossless, what browsers/modern apps
  /// prefer) and CF_DIB (what older apps paste). The DIB is built
  /// here ([ImageClip.pngToDib]); if that conversion fails the PNG
  /// alone is still written. Every other platform takes PNG as-is.
  Future<bool> writeImage(Uint8List pngBytes) async {
    try {
      if (isWindowsPlatform) {
        final dib = ImageClip.pngToDib(pngBytes);
        final ok = await _channel.invokeMethod<bool>(
          'setClipboardImage',
          {
            'format': dib == null ? 'png' : 'both',
            'data': base64.encode(pngBytes),
            if (dib != null) 'dib': base64.encode(dib),
          },
        );
        return ok == true;
      }
      final ok = await _channel.invokeMethod<bool>(
        'setClipboardImage',
        {'format': 'png', 'data': base64.encode(pngBytes)},
      );
      return ok == true;
    } catch (_) {
      return false;
    }
  }
}
