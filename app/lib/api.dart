import 'dart:convert';

import 'package:http/http.dart' as http;

/// One clip on the server (see ../server.py for the protocol).
///
/// v1 clips carry `text` (plaintext). v2 clips (Phase 2 E2E) carry
/// `cipher` (base64 envelope) + `kid` instead, and `text` is '' —
/// the client decrypts locally. `hash` is the dedup fingerprint in
/// both versions (v1: sha256 of the text, v2: HMAC of the plaintext).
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
}

class TokenGrant {
  const TokenGrant({
    required this.userId,
    required this.token,
    required this.name,
  });

  factory TokenGrant.fromJson(Map<String, dynamic> json) {
    return TokenGrant(
      userId: json['user_id'] as String? ?? '',
      token: json['token'] as String? ?? '',
      name: json['name'] as String? ?? '',
    );
  }

  final String userId;
  final String token;
  final String name;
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
}
