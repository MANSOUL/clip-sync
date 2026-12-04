import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// One clip on the server (see ../server.py for the protocol).
///
/// v1 clips carry `text` (plaintext). v2 clips (Phase 2 E2E) carry
/// `cipher` (base64 envelope) + `kid` instead, and `text` is '' —
/// the client decrypts locally. `hash` is the dedup fingerprint in
/// both versions (v1: sha256 of the text, v2: HMAC of the plaintext).
///
/// Image clips (Phase 5) have `kind` == 'image' and carry a reference
/// instead of content: `format`/`width`/`height`/`size` plus `thumb`
/// (base64 envelope of the thumbnail, '' when there is none). The full
/// ciphertext lives in a blob file on the server and is fetched with
/// [ClipApi.getBlob]; `thumbnail` holds the decrypted thumbnail bytes
/// once the client has decoded them (never from JSON).
class Clip {
  const Clip({
    required this.id,
    required this.hash,
    required this.text,
    required this.device,
    required this.ts,
    required this.changed,
    this.cipher = '',
    this.kid = '',
    this.version = 1,
    this.kind = 'text',
    this.format = '',
    this.width = 0,
    this.height = 0,
    this.size = 0,
    this.thumb = '',
    this.thumbnail,
  });

  factory Clip.fromJson(Map<String, dynamic> json) {
    return Clip(
      id: json['id'] as String? ?? '',
      hash: json['hash'] as String? ?? '',
      text: json['text'] as String? ?? '',
      device: json['device'] as String? ?? '',
      ts: json['ts'] as String? ?? '',
      changed: json['changed'] as bool? ?? false,
      cipher: json['cipher'] as String? ?? '',
      kid: json['kid'] as String? ?? '',
      version: json['v'] as int? ?? 1,
      kind: json['kind'] as String? ?? 'text',
      format: json['format'] as String? ?? '',
      width: json['width'] as int? ?? 0,
      height: json['height'] as int? ?? 0,
      size: json['size'] as int? ?? 0,
      thumb: json['thumb'] as String? ?? '',
    );
  }

  final String id;
  final String hash;
  final String text;
  final String device;
  final String ts;
  final bool changed;

  /// v2 only: base64(nonce ‖ ciphertext ‖ tag) envelope.
  final String cipher;

  /// v2 only: key id the envelope was sealed with.
  final String kid;

  /// 1 = plaintext era, 2 = end-to-end encrypted.
  final int version;

  /// 'text' or 'image' (Phase 5).
  final String kind;

  /// Image only: 'png' | 'jpeg' | 'webp' (the prepared form).
  final String format;

  /// Image only: prepared dimensions in pixels.
  final int width;
  final int height;

  /// Image only: plaintext byte count of the prepared image.
  final int size;

  /// Image only: base64 envelope of the thumbnail ('' when none).
  final String thumb;

  /// Image only, client-side: decrypted thumbnail bytes for display.
  /// Never serialized; set by [SyncService] after decrypting [thumb].
  final Uint8List? thumbnail;

  bool get isImage => kind == 'image';

  /// "800×600 · 123KB" for the UI; '' for text clips.
  String get imageLabel {
    if (!isImage) return '';
    final kb = size >= 1024 ? '${(size / 1024).round()}KB' : '$size B';
    return '$width×$height · $kb';
  }

  Clip copyWith({Uint8List? thumbnail, String? text}) => Clip(
        id: id,
        hash: hash,
        text: text ?? this.text,
        device: device,
        ts: ts,
        changed: changed,
        cipher: cipher,
        kid: kid,
        version: version,
        kind: kind,
        format: format,
        width: width,
        height: height,
        size: size,
        thumb: thumb,
        thumbnail: thumbnail ?? this.thumbnail,
      );
}

/// One image's full ciphertext (Phase 5, `GET /blob/<hash>`).
class ImageBlob {
  const ImageBlob({
    required this.hash,
    required this.cipher,
    required this.kid,
    required this.format,
    required this.width,
    required this.height,
    required this.size,
  });

  factory ImageBlob.fromJson(Map<String, dynamic> json) {
    return ImageBlob(
      hash: json['hash'] as String? ?? '',
      cipher: json['cipher'] as String? ?? '',
      kid: json['kid'] as String? ?? '',
      format: json['format'] as String? ?? '',
      width: json['width'] as int? ?? 0,
      height: json['height'] as int? ?? 0,
      size: json['size'] as int? ?? 0,
    );
  }

  final String hash;

  /// base64(nonce ‖ ciphertext ‖ tag) of the prepared image bytes.
  final String cipher;
  final String kid;
  final String format;
  final int width;
  final int height;
  final int size;
}

class TokenGrant {
  const TokenGrant({
    required this.userId,
    required this.token,
    required this.name,
    this.deviceId = '',
  });

  factory TokenGrant.fromJson(Map<String, dynamic> json) {
    return TokenGrant(
      userId: json['user_id'] as String? ?? '',
      token: json['token'] as String? ?? '',
      name: json['name'] as String? ?? '',
      deviceId: json['device_id'] as String? ?? '',
    );
  }

  final String userId;
  final String token;
  final String name;

  /// The device this token belongs to (Phase 3, /request-token).
  final String deviceId;
}

/// One device on this account (Phase 3, GET /devices). Never carries
/// a token — the list endpoint never returns one.
class DeviceInfo {
  const DeviceInfo({
    required this.deviceId,
    required this.device,
    required this.createdAt,
    required this.lastSeen,
    required this.isCurrent,
  });

  factory DeviceInfo.fromJson(Map<String, dynamic> json) {
    return DeviceInfo(
      deviceId: json['device_id'] as String? ?? '',
      device: json['device'] as String? ?? '',
      createdAt: json['created_at'] as String? ?? '',
      lastSeen: json['last_seen'] as String? ?? '',
      isCurrent: json['is_current'] as bool? ?? false,
    );
  }

  final String deviceId;
  final String device;
  final String createdAt;
  final String lastSeen;
  final bool isCurrent;

  /// "最近活跃" shown in the UI: last_seen when known, else created_at.
  String get lastActive => lastSeen.isNotEmpty ? lastSeen : createdAt;
}

/// A fresh per-device token (Phase 3, POST /token/device or
/// /token/rotate). Same shape as [TokenGrant] plus the device id.
class DeviceTokenGrant {
  const DeviceTokenGrant({
    required this.token,
    required this.deviceId,
    required this.userId,
  });

  factory DeviceTokenGrant.fromJson(Map<String, dynamic> json) {
    return DeviceTokenGrant(
      token: json['token'] as String? ?? '',
      deviceId: json['device_id'] as String? ?? '',
      userId: json['user_id'] as String? ?? '',
    );
  }

  final String token;
  final String deviceId;
  final String userId;
}

class MeInfo {
  const MeInfo({required this.userId, required this.name});

  factory MeInfo.fromJson(Map<String, dynamic> json) {
    return MeInfo(
      userId: json['user_id'] as String? ?? '',
      name: json['name'] as String? ?? '',
    );
  }

  final String userId;
  final String name;
}

class ApiException implements Exception {
  ApiException(this.statusCode, this.message);

  final int statusCode;
  final String message;

  @override
  String toString() => 'HTTP $statusCode: $message';
}

/// Minimal client for the clip-sync server.
class ClipApi {
  ClipApi({required this.baseUrl, required this.token});

  final String baseUrl; // e.g. http://8.148.235.80:8899, no trailing slash
  final String token;

  Map<String, String> get _headers => {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/json',
      };

  Future<Clip> push(String text, String device) async {
    final res = await http
        .post(
          Uri.parse('$baseUrl/clip'),
          headers: _headers,
          body: jsonEncode({'text': text, 'device': device}),
        )
        .timeout(const Duration(seconds: 5));
    if (res.statusCode == 200) {
      return Clip.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// v2 push: the server stores the ciphertext envelope as-is and
  /// never sees plaintext. Throws [ApiException] (409 when this
  /// user's storage has migrated and a v1 write is attempted — that
  /// path goes through [push], not here).
  Future<Clip> pushV2({
    required String cipher,
    required String hash,
    required String kid,
    required String device,
  }) async {
    final res = await http
        .post(
          Uri.parse('$baseUrl/clip'),
          headers: _headers,
          body: jsonEncode({
            'v': 2,
            'cipher': cipher,
            'hash': hash,
            'kid': kid,
            'device': device,
          }),
        )
        .timeout(const Duration(seconds: 5));
    if (res.statusCode == 200) {
      return Clip.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// v2 image push (Phase 5): the server stores the full ciphertext
  /// in a blob file and the history entry keeps only the reference +
  /// thumbnail envelope. [size] is the plaintext byte count of the
  /// prepared image; the server checks it against the envelope length.
  /// 30s timeout: a 5MB image upload takes longer than a text push.
  /// Throws [ApiException] (413 when the image or thumb is too big).
  Future<Clip> pushImage({
    required String cipher,
    required String hash,
    required String kid,
    required String device,
    required String format,
    required int width,
    required int height,
    required int size,
    String thumb = '',
  }) async {
    final res = await http
        .post(
          Uri.parse('$baseUrl/clip/image'),
          headers: _headers,
          body: jsonEncode({
            'v': 2,
            'cipher': cipher,
            'hash': hash,
            'kid': kid,
            'device': device,
            'format': format,
            'width': width,
            'height': height,
            'size': size,
            'thumb': thumb,
          }),
        )
        .timeout(const Duration(seconds: 30));
    if (res.statusCode == 200) {
      return Clip.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// Fetch one image's full ciphertext (Phase 5, `GET /blob/<hash>`).
  /// 404 when the blob is gone (expired, cleared, or never existed).
  Future<ImageBlob> getBlob(String hash) async {
    final res = await http
        .get(Uri.parse('$baseUrl/blob/$hash'), headers: _headers)
        .timeout(const Duration(seconds: 30));
    if (res.statusCode == 200) {
      return ImageBlob.fromJson(
          jsonDecode(res.body) as Map<String, dynamic>);
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// Image-only history (Phase 5, GET /images). The server counts
  /// images separately (latest 20); entries carry the reference +
  /// thumbnail envelope, never the full ciphertext.
  Future<List<Clip>> images({int limit = 20}) async {
    final uri = Uri.parse('$baseUrl/images')
        .replace(queryParameters: {'limit': '$limit'});
    final res =
        await http.get(uri, headers: _headers).timeout(const Duration(seconds: 5));
    if (res.statusCode == 200) {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final clips = body['clips'] as List<dynamic>? ?? [];
      return clips
          .map((c) => Clip.fromJson(c as Map<String, dynamic>))
          .toList();
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// Client-side migration (Phase 2): replace this user's whole
  /// history with v2 envelopes (newest first) and mark the account
  /// migrated. Returns the number of clips the server stored.
  /// 409 means the account was already migrated with a different key.
  Future<int> migrate(List<Map<String, dynamic>> clips) async {
    final res = await http
        .post(
          Uri.parse('$baseUrl/migrate'),
          headers: _headers,
          body: jsonEncode({'clips': clips}),
        )
        .timeout(const Duration(seconds: 30));
    if (res.statusCode == 200) {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      return body['migrated'] as int? ?? 0;
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// Returns null when the server is still empty (204).
  /// Returns a Clip with changed=false when [since] matches the latest.
  Future<Clip?> latest({String since = ''}) async {
    final uri = Uri.parse('$baseUrl/clip').replace(
      queryParameters: since.isEmpty ? null : {'since': since},
    );
    final res =
        await http.get(uri, headers: _headers).timeout(const Duration(seconds: 5));
    if (res.statusCode == 204) return null;
    if (res.statusCode == 200) {
      return Clip.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
    }
    throw ApiException(res.statusCode, res.body);
  }

  Future<List<Clip>> history({int limit = 20}) async {
    final uri = Uri.parse('$baseUrl/history')
        .replace(queryParameters: {'limit': '$limit'});
    final res =
        await http.get(uri, headers: _headers).timeout(const Duration(seconds: 5));
    if (res.statusCode == 200) {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final clips = body['clips'] as List<dynamic>? ?? [];
      return clips
          .map((c) => Clip.fromJson(c as Map<String, dynamic>))
          .toList();
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// No auth needed; true when the server answers 200.
  Future<bool> health() async {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/health'))
          .timeout(const Duration(seconds: 5));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Who this token belongs to (GET /me). Throws [ApiException] (401 for
  /// a bad token, 404 on servers too old to have /me).
  Future<MeInfo> me() async {
    final res = await http
        .get(Uri.parse('$baseUrl/me'), headers: _headers)
        .timeout(const Duration(seconds: 5));
    if (res.statusCode == 200) {
      return MeInfo.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// Ask the server for a fresh token (no auth needed, auto-issued).
  /// Throws [ApiException] with the server's status code on failure.
  Future<TokenGrant> requestToken({
    required String name,
    required String device,
  }) async {
    final res = await http
        .post(
          Uri.parse('$baseUrl/request-token'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'name': name, 'device': device}),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 200 || res.statusCode == 201) {
      return TokenGrant.fromJson(
          jsonDecode(res.body) as Map<String, dynamic>);
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// This account's devices (Phase 3, GET /devices). Throws
  /// [ApiException] (404 on servers too old to have it).
  Future<List<DeviceInfo>> getDevices() async {
    final res = await http
        .get(Uri.parse('$baseUrl/devices'), headers: _headers)
        .timeout(const Duration(seconds: 5));
    if (res.statusCode == 200) {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final devices = body['devices'] as List<dynamic>? ?? [];
      return devices
          .map((d) => DeviceInfo.fromJson(d as Map<String, dynamic>))
          .toList();
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// Issue a token for another device of this account (Phase 3).
  /// QR join uses it so each device gets its own token — revoking one
  /// device later cannot kill the others.
  Future<DeviceTokenGrant> issueDeviceToken({required String device}) async {
    final res = await http
        .post(
          Uri.parse('$baseUrl/token/device'),
          headers: _headers,
          body: jsonEncode({'device': device}),
        )
        .timeout(const Duration(seconds: 5));
    if (res.statusCode == 201) {
      return DeviceTokenGrant.fromJson(
          jsonDecode(res.body) as Map<String, dynamic>);
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// Revoke one device's token (Phase 3). 400 when it is the current
  /// device, 404 when the device is not on this account.
  Future<void> revokeDevice(String deviceId) async {
    final res = await http
        .post(
          Uri.parse('$baseUrl/token/revoke'),
          headers: _headers,
          body: jsonEncode({'device_id': deviceId}),
        )
        .timeout(const Duration(seconds: 5));
    if (res.statusCode == 200) return;
    throw ApiException(res.statusCode, res.body);
  }

  /// Rotate this device's token (Phase 3): the old one dies at once.
  Future<DeviceTokenGrant> rotateToken() async {
    final res = await http
        .post(Uri.parse('$baseUrl/token/rotate'), headers: _headers)
        .timeout(const Duration(seconds: 5));
    if (res.statusCode == 200) {
      return DeviceTokenGrant.fromJson(
          jsonDecode(res.body) as Map<String, dynamic>);
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// Clear the server history + current clip (Phase 3). Returns the
  /// number of clips deleted.
  Future<int> clearHistory() async {
    final res = await http
        .delete(Uri.parse('$baseUrl/history'), headers: _headers)
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 200) {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      return body['deleted'] as int? ?? 0;
    }
    throw ApiException(res.statusCode, res.body);
  }

  /// Delete the whole account (Phase 3). [name] must match the
  /// registered nickname (or the user id when no nickname was set);
  /// a mismatch is a 400 and nothing is deleted.
  Future<void> deleteAccount(String name) async {
    final res = await http
        .delete(
          Uri.parse('$baseUrl/account'),
          headers: _headers,
          body: jsonEncode({'name': name}),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 200) return;
    throw ApiException(res.statusCode, res.body);
  }
}
