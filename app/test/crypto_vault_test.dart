import 'dart:convert';
import 'dart:typed_data';

import 'package:clip_sync/crypto_vault.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:flutter_test/flutter_test.dart';

void main() {
  final vault = CryptoVault();
  // Test-only key, generated fresh in this file: bytes 0..31.
  final testKey = Uint8List.fromList(List<int>.generate(32, (i) => i));
  final otherKey =
      Uint8List.fromList(List<int>.generate(32, (i) => 255 - i));

  test('round-trip keeps short, empty, unicode and 200KB text', () async {
    for (final text in [
      'hello 同步',
      '',
      '密码 123456 验证码 8848 🎉',
      'x' * 200000,
    ]) {
      final envelope = await vault.encrypt(testKey, text);
      expect(await vault.decrypt(testKey, envelope), text);
    }
  });

  test('two encryptions of the same text differ (random nonce)', () async {
    final a = await vault.encrypt(testKey, 'same text');
    final b = await vault.encrypt(testKey, 'same text');
    expect(a, isNot(b));
    expect(await vault.decrypt(testKey, a), 'same text');
    expect(await vault.decrypt(testKey, b), 'same text');
  });

  test('envelope is base64(nonce 24B || ciphertext || tag 16B)', () async {
    final envelope = await vault.encrypt(testKey, 'abc');
    final raw = base64.decode(envelope);
    // 3 bytes plaintext + 24 nonce + 16 tag = 43 bytes.
    expect(raw.length, 24 + 3 + 16);
  });

  test('tampering with any part fails closed', () async {
    final envelope = await vault.encrypt(testKey, 'do not touch');
    final raw = base64.decode(envelope);
    for (final pos in [0, 10, 24, raw.length - 1]) {
      final tampered = Uint8List.fromList(raw)..[pos] ^= 0x01;
      await expectLater(
        vault.decrypt(testKey, base64.encode(tampered)),
        throwsA(isA<CryptoError>()),
      );
    }
  });

  test('wrong key fails closed', () async {
    final envelope = await vault.encrypt(testKey, 'secret');
    await expectLater(
      vault.decrypt(otherKey, envelope),
      throwsA(isA<CryptoError>()),
    );
  });

  test('decrypt rejects bad base64 and too-short input', () async {
    await expectLater(
      vault.decrypt(testKey, '!!!not-base64!!!'),
      throwsA(isA<CryptoError>()),
    );
    await expectLater(
      vault.decrypt(testKey, base64.encode([1, 2, 3])),
      throwsA(isA<CryptoError>()),
    );
  });

  test('generateKey makes 32 fresh random bytes', () async {
    final a = await vault.generateKey();
    final b = await vault.generateKey();
    expect(a.length, 32);
    expect(a, isNot(b));
  });

  test('kidOf is stable per key and differs across keys', () {
    expect(CryptoVault.kidOf(testKey), CryptoVault.kidOf(testKey));
    expect(CryptoVault.kidOf(testKey), isNot(CryptoVault.kidOf(otherKey)));
    expect(CryptoVault.kidOf(testKey).length, 16);
    // First 16 hex of sha256(bytes 0..31).
    expect(
      CryptoVault.kidOf(testKey),
      crypto_pkg.sha256.convert(testKey).toString().substring(0, 16),
    );
  });

  test('fingerprint is deterministic, key-dependent, not plain sha256',
      () {
    final fp = CryptoVault.fingerprint(testKey, '验证码 8848');
    expect(fp, CryptoVault.fingerprint(testKey, '验证码 8848'));
    expect(fp, isNot(CryptoVault.fingerprint(otherKey, '验证码 8848')));
    expect(fp, isNot(CryptoVault.fingerprint(testKey, '验证码 8849')));
    expect(
      fp,
      isNot(crypto_pkg.sha256.convert(utf8.encode('验证码 8848')).toString()),
    );
    expect(fp.length, 64);
  });

  test('keyFromBase64 accepts only exactly 32 bytes', () {
    expect(
      CryptoVault.keyFromBase64(base64.encode(testKey)),
      testKey,
    );
    expect(CryptoVault.keyFromBase64(base64.encode(List.filled(16, 1))),
        isNull);
    expect(CryptoVault.keyFromBase64(base64.encode(List.filled(33, 1))),
        isNull);
    expect(CryptoVault.keyFromBase64('!!!'), isNull);
    expect(CryptoVault.keyFromBase64(null), isNull);
    expect(CryptoVault.keyFromBase64(''), isNull);
  });

  test('keyToBase64 round-trips through keyFromBase64', () {
    expect(
      CryptoVault.keyFromBase64(CryptoVault.keyToBase64(testKey)),
      testKey,
    );
  });
}
