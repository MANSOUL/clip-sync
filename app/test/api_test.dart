import 'dart:typed_data';

import 'package:clip_sync/api.dart';
import 'package:clip_sync/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Clip.fromJson tolerates a {"changed": false} body', () {
    final clip = Clip.fromJson({'changed': false});
    expect(clip.changed, isFalse);
    expect(clip.text, isEmpty);
  });

  test('Clip.fromJson parses a full clip', () {
    final clip = Clip.fromJson({
      'id': 'abc123',
      'hash': 'deadbeef',
      'text': 'hello',
      'device': 'mac',
      'ts': '2026-12-01T00:00:00+00:00',
      'changed': true,
    });
    expect(clip.id, 'abc123');
    expect(clip.text, 'hello');
    expect(clip.changed, isTrue);
  });

  test('Clip.fromJson parses a v2 ciphertext clip (no plaintext)', () {
    final clip = Clip.fromJson({
      'id': 'v2abc',
      'hash': 'aabbcc',
      'text': '',
      'device': 'mac',
      'ts': '2026-12-04T00:00:00+00:00',
      'changed': true,
      'cipher': 'QUJDREVGR0g=',
      'kid': '00112233',
      'v': 2,
    });
    expect(clip.version, 2);
    expect(clip.text, isEmpty);
    expect(clip.cipher, 'QUJDREVGR0g=');
    expect(clip.kid, '00112233');
    expect(clip.changed, isTrue);
  });

  test('Clip.fromJson defaults to v1 when the version is missing', () {
    final clip = Clip.fromJson({'text': 'hello', 'changed': true});
    expect(clip.version, 1);
    expect(clip.cipher, isEmpty);
    expect(clip.kid, isEmpty);
  });

  test('TokenGrant.fromJson parses an issued token', () {
    final grant = TokenGrant.fromJson({
      'user_id': 'u_abc12345',
      'token': 'tok-xyz',
      'name': '小明',
    });
    expect(grant.userId, 'u_abc12345');
    expect(grant.token, 'tok-xyz');
    expect(grant.name, '小明');
  });

  test('TokenGrant.fromJson parses the Phase 3 device_id', () {
    final grant = TokenGrant.fromJson({
      'user_id': 'u_abc12345',
      'token': 'tok-xyz',
      'name': '小明',
      'device_id': 'dev_1',
    });
    expect(grant.deviceId, 'dev_1');
  });

  test('DeviceInfo.fromJson parses a device', () {
    final device = DeviceInfo.fromJson({
      'device_id': 'dev_abc',
      'device': 'mac',
      'created_at': '2026-12-01T00:00:00+00:00',
      'last_seen': '2026-12-04T00:00:00+00:00',
      'is_current': true,
    });
    expect(device.deviceId, 'dev_abc');
    expect(device.device, 'mac');
    expect(device.isCurrent, isTrue);
    expect(device.lastActive, '2026-12-04T00:00:00+00:00');
  });

  test('DeviceInfo.fromJson falls back to created_at for lastActive', () {
    final device = DeviceInfo.fromJson({
      'device_id': 'dev_x',
      'device': 'phone',
      'created_at': '2026-12-01T00:00:00+00:00',
    });
    expect(device.lastActive, '2026-12-01T00:00:00+00:00');
    expect(device.isCurrent, isFalse);
  });

  test('DeviceTokenGrant.fromJson parses a device token grant', () {
    final grant = DeviceTokenGrant.fromJson({
      'token': 'tok-new',
      'device_id': 'dev_2',
      'user_id': 'u_abc',
    });
    expect(grant.token, 'tok-new');
    expect(grant.deviceId, 'dev_2');
    expect(grant.userId, 'u_abc');
  });

  test('DeviceTokenGrant.fromJson tolerates missing fields', () {
    final grant = DeviceTokenGrant.fromJson({});
    expect(grant.token, isEmpty);
    expect(grant.deviceId, isEmpty);
    expect(grant.userId, isEmpty);
  });

  test('MeInfo.fromJson parses an identity', () {
    final me = MeInfo.fromJson({'user_id': 'u_abc', 'name': '小红'});
    expect(me.userId, 'u_abc');
    expect(me.name, '小红');
  });

  test('hashOf matches sha256 of the utf8 bytes', () {
    // echo -n "hello" | sha256sum
    expect(
      SyncService.hashOf('hello'),
      '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824',
    );
  });

  test('Clip.fromJson parses an image entry (reference, no cipher)', () {
    final clip = Clip.fromJson({
      'id': 'img1',
      'hash': 'aabbcc',
      'kind': 'image',
      'format': 'jpeg',
      'width': 800,
      'height': 600,
      'size': 123456,
      'thumb': 'VEhVTUI=',
      'kid': '00112233',
      'v': 2,
      'device': 'mac',
      'ts': '2026-12-04T00:00:00+00:00',
      'changed': true,
    });
    expect(clip.isImage, isTrue);
    expect(clip.format, 'jpeg');
    expect(clip.width, 800);
    expect(clip.height, 600);
    expect(clip.size, 123456);
    expect(clip.thumb, 'VEhVTUI=');
    expect(clip.cipher, isEmpty);
    expect(clip.text, isEmpty);
    expect(clip.imageLabel, '800×600 · 121KB');
  });

  test('Clip.fromJson defaults to text when kind is missing', () {
    final clip = Clip.fromJson({'text': 'hello', 'changed': true});
    expect(clip.isImage, isFalse);
    expect(clip.kind, 'text');
    expect(clip.imageLabel, isEmpty);
  });

  test('Clip.copyWith carries the decrypted thumbnail', () {
    final clip = Clip.fromJson({
      'id': 'img1',
      'hash': 'aabbcc',
      'kind': 'image',
      'format': 'png',
      'width': 10,
      'height': 10,
      'size': 100,
      'v': 2,
      'changed': true,
    });
    expect(clip.thumbnail, isNull);
    final withThumb =
        clip.copyWith(thumbnail: Uint8List.fromList([1, 2, 3]));
    expect(withThumb.thumbnail, [1, 2, 3]);
    expect(withThumb.hash, clip.hash);
  });

  test('ImageBlob.fromJson parses a blob', () {
    final blob = ImageBlob.fromJson({
      'hash': 'aabbcc',
      'cipher': 'QUJD',
      'kid': '00112233',
      'format': 'png',
      'width': 100,
      'height': 50,
      'size': 999,
    });
    expect(blob.hash, 'aabbcc');
    expect(blob.cipher, 'QUJD');
    expect(blob.format, 'png');
    expect(blob.width, 100);
    expect(blob.size, 999);
  });

  test('ImageBlob.fromJson tolerates missing fields', () {
    final blob = ImageBlob.fromJson({});
    expect(blob.hash, isEmpty);
    expect(blob.cipher, isEmpty);
    expect(blob.size, 0);
  });
}
