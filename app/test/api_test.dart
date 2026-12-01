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

  test('hashOf matches sha256 of the utf8 bytes', () {
    // echo -n "hello" | sha256sum
    expect(
      SyncService.hashOf('hello'),
      '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824',
    );
  });
}
