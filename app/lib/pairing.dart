import 'dart:convert';

/// QR pairing payload, v2 format. The format was decided once (Phase 1
/// plan) so Phase 2 can reuse it without making users re-pair:
///
/// ```json
/// {"v": 2, "server": "http://8.148.235.80:8899", "token": "...",
///  "key": null, "name": "Jackson 的 Mac"}
/// ```
///
/// - `server` + `token` are used by Phase 1 (this file).
/// - `key` is reserved for Phase 2 E2E encryption (base64 master key);
///   it stays null until then. A non-null value must be valid base64.
/// - `name` is the human name of the device that showed the QR code,
///   recorded on the joining device as the pairing source.
class PairingPayload {
  const PairingPayload({
    required this.server,
    required this.token,
    this.key,
    this.name = '',
  });

  static const int currentVersion = 2;

  factory PairingPayload.fromJson(Map<String, dynamic> json) {
    final v = json['v'];
    if (v != currentVersion) {
      throw const PairingError('二维码版本不对，请用新版 ClipPup 生成');
    }
    final server = json['server'];
    if (server is! String || server.trim().isEmpty) {
      throw const PairingError('二维码里没有服务器地址');
    }
    final uri = Uri.tryParse(server.trim());
    if (uri == null ||
        !(uri.isScheme('http') || uri.isScheme('https')) ||
        uri.host.isEmpty) {
      throw const PairingError('二维码里的服务器地址不对');
    }
    final token = json['token'];
    if (token is! String || token.trim().isEmpty) {
      throw const PairingError('二维码里没有 token');
    }
    final key = json['key'];
    String? keyStr;
    if (key != null) {
      // Phase 2 master key: base64 of exactly 32 bytes. Anything
      // else is malformed — a short or truncated key must never be
      // accepted and then fail mysteriously at decrypt time.
      if (key is! String || key.isEmpty) {
        throw const PairingError('二维码里的加密密钥格式不对');
      }
      try {
        final bytes = base64.decode(key);
        if (bytes.length != 32) {
          throw const PairingError('二维码里的加密密钥格式不对');
        }
      } catch (e) {
        if (e is PairingError) rethrow;
        throw const PairingError('二维码里的加密密钥格式不对');
      }
      keyStr = key;
    }
    final name = json['name'];
    return PairingPayload(
      server: server.trim(),
      token: token.trim(),
      key: keyStr,
      name: name is String ? name : '',
    );
  }

  /// Parses raw scanned text. Throws [PairingError] with a
  /// plain-language message on anything malformed — never a raw
  /// FormatException, so the scanner can show it and keep scanning.
  factory PairingPayload.decode(String raw) {
    final text = raw.trim();
    if (text.isEmpty) throw const PairingError('扫到的二维码是空的');
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      throw const PairingError('这不是 ClipPup 的配对码');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const PairingError('这不是 ClipPup 的配对码');
    }
    return PairingPayload.fromJson(decoded);
  }

  final String server;
  final String token;

  /// Phase 2 E2E master key (base64); null in Phase 1.
  final String? key;

  /// Name of the device that showed the QR code.
  final String name;

  Map<String, dynamic> toJson() => {
        'v': currentVersion,
        'server': server,
        'token': token,
        'key': key,
        'name': name,
      };

  String encode() => jsonEncode(toJson());
}

/// A pairing failure the UI can show as-is. Never surfaces raw JSON or
/// exception text to the user.
class PairingError implements Exception {
  const PairingError(this.message);

  final String message;

  @override
  String toString() => message;
}
