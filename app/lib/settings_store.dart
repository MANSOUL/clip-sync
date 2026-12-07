import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'platform_info.dart';

const String defaultServerUrl = 'http://8.148.235.80:8899';

/// One device this device paired with by scanning its QR code
/// (Phase 1 device-list prototype). The list is local only — the
/// server never sees it.
class PairedDevice {
  const PairedDevice({required this.name, required this.pairedAt});

  factory PairedDevice.fromJson(Map<String, dynamic> json) {
    return PairedDevice(
      name: json['name'] as String? ?? '',
      pairedAt: DateTime.tryParse(json['at'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
    );
  }

  final String name;
  final DateTime pairedAt;

  Map<String, dynamic> toJson() => {
        'name': name,
        'at': pairedAt.toIso8601String(),
      };
}

/// Settings: the token lives in the OS keychain / credential store, everything
/// else in SharedPreferences. The token is never written to a plain file.
class SettingsStore {
  static const _kServerUrl = 'server_url';
  static const _kDeviceName = 'device_name';
  static const _kAutoSync = 'auto_sync';
  static const _kUserId = 'user_id';
  static const _kUserName = 'user_name';
  static const _kLastHash = 'last_sync_hash';
  static const _kLastTextHash = 'last_text_hash';
  static const _kLastImageHash = 'last_image_hash';
  static const _kToken = 'clip_sync_token';
  static const _kDeviceId = 'device_id';
  static const _kMasterKey = 'clip_master_key';
  static const _kPairedDevices = 'paired_devices';
  static const _kPuppyCollapsed = 'puppy_collapsed';
  static const _kDeviceNamed = 'device_named';

  final _secure = const FlutterSecureStorage();

  String serverUrl = defaultServerUrl;
  String deviceName = '';
  String token = '';

  /// The server-side id of the device this token belongs to (Phase 3,
  /// POST /token/device and /request-token return it). '' means
  /// unknown — an old server, or a token pasted by hand. QR join uses
  /// it to tell "this device already has its own token" (re-scan)
  /// apart from "a new device joining".
  String deviceId = '';
  String userId = '';
  String userName = '';

  /// Phase 2 E2E master key (base64, 32 bytes). Lives ONLY in the OS
  /// keychain / credential store, next to the token — never in
  /// SharedPreferences, never in a plain file, never uploaded.
  /// '' means this device has no key yet (fresh install, or it joined
  /// before encryption existed and still needs a QR pairing).
  String masterKeyBase64 = '';

  bool get hasMasterKey => masterKeyBase64.isNotEmpty;

  /// Hash of the last clip both sides agreed on. Persisted so a restart
  /// can tell "local text I already synced" apart from "new local text"
  /// (B1/B2: without it, startup cannot know whether to push or pull).
  /// '' means "no synced state known yet".
  String lastHash = '';

  /// Fingerprint of the last text this device pushed or adopted, and
  /// of the last image. Tracked separately from [lastHash] because a
  /// clipboard can hold text AND an image at once (browser "copy
  /// image" adds URL text): with a single hash the two would take
  /// turns looking "changed" and ping-pong pushes forever.
  String lastTextHash = '';
  String lastImageHash = '';
  bool autoSync = true;

  /// Devices this device joined from by scanning their QR code, most
  /// recent first (max 10). Local only; shown in Settings as the
  /// device-list prototype (Phase 1).
  List<PairedDevice> pairedDevices = [];

  /// 首页小狗状态区是否收起（UI 改版：状态区可收起，省出空间）。
  bool puppyCollapsed = false;

  /// 用户是否给这台设备起过名字。没起过时，首次配对成功后会请
  /// 用户起一个，而不是一直用平台代号。
  bool deviceNamed = false;

  /// Add http:// when the user typed a bare host:port. One place only —
  /// ClipApi never normalizes, so a stored URL is always usable as-is.
  static String normalizeServerUrl(String raw) {
    final url = raw.trim();
    if (url.isEmpty) return url;
    if (url.contains('://')) return url;
    return 'http://$url';
  }

  static String defaultDeviceName() => defaultDeviceNameForPlatform();

  /// 还没起过名字时的默认名（旧的平台代号也算没起名）。
  static bool isDefaultDeviceName(String name) {
    const defaults = {
      'mac',
      'windows',
      'android',
      'iphone',
      'Mac',
      'Windows 电脑',
      '安卓手机',
      'iPhone',
      '网页',
    };
    return defaults.contains(name.trim());
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    serverUrl = normalizeServerUrl(prefs.getString(_kServerUrl) ??
        (kIsWeb ? Uri.base.origin : defaultServerUrl));
    deviceName = prefs.getString(_kDeviceName) ?? defaultDeviceName();
    deviceId = prefs.getString(_kDeviceId) ?? '';
    userId = prefs.getString(_kUserId) ?? '';
    userName = prefs.getString(_kUserName) ?? '';
    lastHash = prefs.getString(_kLastHash) ?? '';
    // Upgrade path: installs from before per-type hashes seed both
    // from lastHash. Whichever type it really was matches; the other
    // simply never equals a real fingerprint, so at most one extra
    // push happens after upgrading.
    lastTextHash = prefs.getString(_kLastTextHash) ?? lastHash;
    lastImageHash = prefs.getString(_kLastImageHash) ?? lastHash;
    autoSync = prefs.getBool(_kAutoSync) ?? true;
    puppyCollapsed = prefs.getBool(_kPuppyCollapsed) ?? false;
    deviceNamed = prefs.getBool(_kDeviceNamed) ?? false;
    pairedDevices = _decodePairedDevices(prefs.getString(_kPairedDevices));
    token = await _secureRead(_kToken) ?? '';
    masterKeyBase64 = await _secureRead(_kMasterKey) ?? '';
  }


  static String _fallbackKey(String key) => 'secure_fallback_$key';

  /// Secure storage with a localStorage fallback. On web,
  /// flutter_secure_storage encrypts with WebCrypto, which browsers
  /// only expose in secure contexts (HTTPS/localhost); on plain HTTP
  /// every call throws and the token/key would vanish on reload.
  /// The fallback keeps pairing persistent there — same-origin
  /// storage only, on an origin the pairing code already transited.
  Future<String?> _secureRead(String key) async {
    try {
      final v = await _secure.read(key: key);
      if (v != null) return v;
    } catch (_) {
      // Fall through to the fallback below.
    }
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_fallbackKey(key));
  }

  Future<void> _secureWrite(String key, String value) async {
    try {
      await _secure.write(key: key, value: value);
      // A stale fallback copy must not resurrect an old token/key.
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_fallbackKey(key));
    } catch (_) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_fallbackKey(key), value);
    }
  }

  Future<void> _secureDelete(String key) async {
    try {
      await _secure.delete(key: key);
    } catch (_) {
      // Unavailable on web over plain HTTP; fallback cleared below.
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_fallbackKey(key));
  }

  static List<PairedDevice> _decodePairedDevices(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .whereType<Map<String, dynamic>>()
          .map(PairedDevice.fromJson)
          .where((d) => d.name.isNotEmpty)
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// Record a pairing source (the device whose QR code was scanned).
  /// Same name re-pairs move to the front; the list is capped at 10.
  Future<void> addPairedDevice(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    pairedDevices = [
      PairedDevice(name: trimmed, pairedAt: DateTime.now()),
      ...pairedDevices.where((d) => d.name != trimmed),
    ].take(10).toList();
    await savePairedDevices();
  }

  /// Persist the paired-devices list (normally written by
  /// addPairedDevice; deleteAccount clears it). Kept out of save()
  /// because save() runs on every token/key write.
  Future<void> savePairedDevices() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kPairedDevices,
      jsonEncode(pairedDevices.map((d) => d.toJson()).toList()),
    );
  }

  Future<void> save() async {
    serverUrl = normalizeServerUrl(serverUrl);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kServerUrl, serverUrl.trim());
    await prefs.setString(_kDeviceName, deviceName.trim());
    await prefs.setString(_kDeviceId, deviceId.trim());
    await prefs.setString(_kUserId, userId.trim());
    await prefs.setString(_kUserName, userName.trim());
    await prefs.setString(_kLastHash, lastHash);
    await prefs.setString(_kLastTextHash, lastTextHash);
    await prefs.setString(_kLastImageHash, lastImageHash);
    await prefs.setBool(_kAutoSync, autoSync);
    await prefs.setBool(_kPuppyCollapsed, puppyCollapsed);
    await prefs.setBool(_kDeviceNamed, deviceNamed);
    if (token.isEmpty) {
      await _secureDelete(_kToken);
    } else {
      await _secureWrite(_kToken, token);
    }
    if (masterKeyBase64.isEmpty) {
      await _secureDelete(_kMasterKey);
    } else {
      await _secureWrite(_kMasterKey, masterKeyBase64);
    }
  }

  /// Persist only the sync hashes (called on every successful
  /// push/pull so a restart never has to guess whether local content
  /// is new).
  Future<void> saveLastHash() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kLastHash, lastHash);
    await prefs.setString(_kLastTextHash, lastTextHash);
    await prefs.setString(_kLastImageHash, lastImageHash);
  }

  bool get isConfigured => token.isNotEmpty && serverUrl.isNotEmpty;
}
