import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String defaultServerUrl = 'http://8.148.235.80:8899';

/// Settings: the token lives in the OS keychain / credential store, everything
/// else in SharedPreferences. The token is never written to a plain file.
class SettingsStore {
  static const _kServerUrl = 'server_url';
  static const _kDeviceName = 'device_name';
  static const _kAutoSync = 'auto_sync';
  static const _kUserId = 'user_id';
  static const _kUserName = 'user_name';
  static const _kLastHash = 'last_sync_hash';
  static const _kToken = 'clip_sync_token';

  final _secure = const FlutterSecureStorage();

  String serverUrl = defaultServerUrl;
  String deviceName = '';
  String token = '';
  String userId = '';
  String userName = '';

  /// Hash of the last clip both sides agreed on. Persisted so a restart
  /// can tell "local text I already synced" apart from "new local text"
  /// (B1/B2: without it, startup cannot know whether to push or pull).
  /// '' means "no synced state known yet".
  String lastHash = '';
  bool autoSync = true;

  /// Add http:// when the user typed a bare host:port. One place only —
  /// ClipApi never normalizes, so a stored URL is always usable as-is.
  static String normalizeServerUrl(String raw) {
    final url = raw.trim();
    if (url.isEmpty) return url;
    if (url.contains('://')) return url;
    return 'http://$url';
  }

  static String defaultDeviceName() {
    if (Platform.isMacOS) return 'mac';
    if (Platform.isWindows) return 'windows';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'iphone';
    return Platform.operatingSystem;
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    serverUrl = normalizeServerUrl(
        prefs.getString(_kServerUrl) ?? defaultServerUrl);
    deviceName = prefs.getString(_kDeviceName) ?? defaultDeviceName();
    userId = prefs.getString(_kUserId) ?? '';
    userName = prefs.getString(_kUserName) ?? '';
    lastHash = prefs.getString(_kLastHash) ?? '';
    autoSync = prefs.getBool(_kAutoSync) ?? true;
    token = await _secure.read(key: _kToken) ?? '';
  }

  Future<void> save() async {
    serverUrl = normalizeServerUrl(serverUrl);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kServerUrl, serverUrl.trim());
    await prefs.setString(_kDeviceName, deviceName.trim());
    await prefs.setString(_kUserId, userId.trim());
    await prefs.setString(_kUserName, userName.trim());
    await prefs.setString(_kLastHash, lastHash);
    await prefs.setBool(_kAutoSync, autoSync);
    if (token.isEmpty) {
      await _secure.delete(key: _kToken);
    } else {
      await _secure.write(key: _kToken, value: token);
    }
  }

  /// Persist only the sync hash (called on every successful push/pull so
  /// a restart never has to guess whether local text is new).
  Future<void> saveLastHash() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kLastHash, lastHash);
  }

  bool get isConfigured => token.isNotEmpty && serverUrl.isNotEmpty;
}
