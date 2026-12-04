import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:cryptography/cryptography.dart';

/// End-to-end encryption (Phase 2): XChaCha20-Poly1305 with one
/// per-user 256-bit master key. The server never sees the key and
/// never sees plaintext — it stores ciphertext only and is a dumb relay.
///
/// Envelope (plan §2.2): base64(nonce ‖ ciphertext ‖ tag), nonce is
/// 24 random bytes per item, tag is the 16-byte Poly1305 MAC.
/// Decryption fails closed on any tampering (MAC mismatch) — it
/// never returns partial plaintext.
///
/// The key itself never leaves the device except through the QR
/// pairing channel (Phase 1 payload `key` field); it is stored only
/// in flutter_secure_storage, never in SharedPreferences or logs.
class CryptoError implements Exception {
  const CryptoError(this.message);

  /// Plain-language message the UI can show as-is.
  final String message;

  @override
  String toString() => message;
}

class CryptoVault {
  CryptoVault({Xchacha20? algorithm})
      : _algorithm = algorithm ?? Xchacha20.poly1305Aead();

  static const int keyBytes = 32;
  static const int nonceBytes = 24;
  static const int macBytes = 16;

  final Xchacha20 _algorithm;

  /// Generate a fresh 32-byte master key (secure random).
  Future<Uint8List> generateKey() async {
    final key = await _algorithm.newSecretKey();
    return Uint8List.fromList(await key.extractBytes());
  }

  /// Key id: first 16 hex chars of SHA256(key). Deterministic, so a
  /// rotated key automatically gets a new kid and no extra stored
  /// state is needed to tell keys apart.
  static String kidOf(Uint8List key) =>
      crypto_pkg.sha256.convert(key).toString().substring(0, 16);

  /// HMAC-SHA256(key, plaintext) hex — the dedup fingerprint sent to
  /// the server alongside the ciphertext. Without the key it cannot
  /// be computed or dictionary-attacked, unlike a plain sha256 of the
  /// text (short content like verification codes would be guessable).
  static String fingerprint(Uint8List key, String plaintext) =>
      fingerprintBytes(key, utf8.encode(plaintext));

  /// Same fingerprint over raw bytes (Phase 5: images are fingerprinted
  /// over the compressed image bytes, not over text).
  static String fingerprintBytes(Uint8List key, List<int> bytes) {
    final hmac = crypto_pkg.Hmac(crypto_pkg.sha256, key);
    return hmac.convert(bytes).toString();
  }

  /// Encrypt; returns the base64 envelope.
  Future<String> encrypt(Uint8List key, String plaintext) async =>
      encryptBytes(key, utf8.encode(plaintext));

  /// Encrypt raw bytes (Phase 5: images); returns the base64 envelope.
  Future<String> encryptBytes(Uint8List key, List<int> bytes) async {
    final secretKey = SecretKeyData(key);
    final nonce = _algorithm.newNonce();
    final box = await _algorithm.encrypt(
      bytes,
      secretKey: secretKey,
      nonce: nonce,
    );
    return base64.encode(box.concatenation());
  }

  /// Decrypt; throws [CryptoError] with a plain message on bad input,
  /// wrong key, or any tampering. Never returns partial plaintext.
  Future<String> decrypt(Uint8List key, String envelope) async =>
      utf8.decode(await decryptBytes(key, envelope));

  /// Decrypt to raw bytes (Phase 5: images). Same fail-closed rules.
  Future<Uint8List> decryptBytes(Uint8List key, String envelope) async {
    List<int> raw;
    try {
      raw = base64.decode(envelope);
    } catch (_) {
      throw const CryptoError('密文格式不对，无法解密');
    }
    if (raw.length < nonceBytes + macBytes) {
      // Shorter than nonce + tag: not a valid envelope. Note an empty
      // plaintext is legitimate (ciphertext length 0, total exactly 40).
      throw const CryptoError('密文太短，无法解密');
    }
    final secretKey = SecretKeyData(key);
    try {
      final box = SecretBox.fromConcatenation(
        raw,
        nonceLength: nonceBytes,
        macLength: macBytes,
      );
      final plain = await _algorithm.decrypt(box, secretKey: secretKey);
      return Uint8List.fromList(plain);
    } on SecretBoxAuthenticationError {
      throw const CryptoError('内容被篡改或密钥不对，无法解密');
    } catch (_) {
      throw const CryptoError('解密失败');
    }
  }

  /// Decode a base64 master key (e.g. from a QR payload); null unless
  /// it is exactly 32 bytes. Never throws — callers treat null as
  /// "no key in this payload".
  static Uint8List? keyFromBase64(String? b64) {
    if (b64 == null || b64.isEmpty) return null;
    try {
      final bytes = base64.decode(b64);
      if (bytes.length != keyBytes) return null;
      return Uint8List.fromList(bytes);
    } catch (_) {
      return null;
    }
  }

  static String keyToBase64(Uint8List key) => base64.encode(key);
}
