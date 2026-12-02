import 'dart:convert';

import 'package:http/http.dart' as http;

/// One clip on the server (see ../server.py for the protocol).
class Clip {
  const Clip({
    required this.id,
    required this.hash,
    required this.text,
    required this.device,
    required this.ts,
    required this.changed,
  });

  factory Clip.fromJson(Map<String, dynamic> json) {
    return Clip(
      id: json['id'] as String? ?? '',
      hash: json['hash'] as String? ?? '',
      text: json['text'] as String? ?? '',
      device: json['device'] as String? ?? '',
      ts: json['ts'] as String? ?? '',
      changed: json['changed'] as bool? ?? false,
    );
  }

  final String id;
  final String hash;
  final String text;
  final String device;
  final String ts;
  final bool changed;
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
