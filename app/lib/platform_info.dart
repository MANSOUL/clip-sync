import 'package:flutter/foundation.dart';

/// Platform checks that also compile for Flutter Web.
///
/// `dart:io`'s Platform does not exist on web — importing it breaks
/// the web build outright — so every "which platform am I on" check
/// in the app goes through here instead. On web, [defaultTargetPlatform]
/// reports the *browser's* OS (a Mac browser says macOS), so anything
/// that must not run in a browser checks [kIsWeb] first via these
/// helpers.
bool get isDesktopPlatform =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.windows);

/// mobile_scanner supports Android / iOS / macOS. Windows and web
/// join by pasting the pairing-code text instead.
bool get canScanQr =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS);

bool get isWindowsPlatform =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

/// Friendly default device name before the user names the device.
String defaultDeviceNameForPlatform() {
  if (kIsWeb) return '网页';
  switch (defaultTargetPlatform) {
    case TargetPlatform.macOS:
      return 'Mac';
    case TargetPlatform.windows:
      return 'Windows 电脑';
    case TargetPlatform.android:
      return '安卓手机';
    case TargetPlatform.iOS:
      return 'iPhone';
    default:
      return defaultTargetPlatform.name;
  }
}
