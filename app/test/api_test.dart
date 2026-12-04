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

  test('TokenGrant.fromJson tolerates missing fields', () {
    final grant = TokenGrant.fromJson({});
    expect(grant.userId, isEmpty);
    expect(grant.token, isEmpty);
    expect(grant.name, isEmpty);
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
}
