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
  static const _kToken = 'clip_sync_token';

  final _secure = const FlutterSecureStorage();

  String serverUrl = defaultServerUrl;
  String deviceName = '';
  String token = '';
  String userId = '';
  String userName = '';
  bool autoSync = true;

  static String defaultDeviceName() {
    if (Platform.isMacOS) return 'mac';
    if (Platform.isWindows) return 'windows';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'iphone';
    return Platform.operatingSystem;
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    serverUrl = prefs.getString(_kServerUrl) ?? defaultServerUrl;
    deviceName = prefs.getString(_kDeviceName) ?? defaultDeviceName();
    userId = prefs.getString(_kUserId) ?? '';
    userName = prefs.getString(_kUserName) ?? '';
    autoSync = prefs.getBool(_kAutoSync) ?? true;
    token = await _secure.read(key: _kToken) ?? '';
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kServerUrl, serverUrl.trim());
    await prefs.setString(_kDeviceName, deviceName.trim());
    await prefs.setString(_kUserId, userId.trim());
    await prefs.setString(_kUserName, userName.trim());
    await prefs.setBool(_kAutoSync, autoSync);
    if (token.isEmpty) {
      await _secure.delete(key: _kToken);
    } else {
      await _secure.write(key: _kToken, value: token);
    }
  }

  bool get isConfigured => token.isNotEmpty && serverUrl.isNotEmpty;
}
