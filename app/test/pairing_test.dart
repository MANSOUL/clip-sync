import 'dart:convert';

import 'package:clip_sync/api.dart';
import 'package:clip_sync/pairing.dart';
import 'package:clip_sync/settings_store.dart';
import 'package:clip_sync/sync_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Fake server for join tests: only /me matters for pairing, plus the
/// no-op latest/history the adopt step calls afterwards.
class FakeJoinApi extends ClipApi {
  FakeJoinApi() : super(baseUrl: 'http://test', token: 'test-token');

  MeInfo? meInfo;
  Object? meError;

  @override
  Future<MeInfo> me() async {
    if (meError != null) throw meError!;
    return meInfo ?? const MeInfo(userId: 'u_qr', name: '扫码用户');
  }

  @override
  Future<DeviceTokenGrant> issueDeviceToken({required String device}) async {
    return const DeviceTokenGrant(
        token: 'device-token', deviceId: 'dev_qr', userId: 'u_qr');
  }

  @override
  Future<Clip?> latest({String since = ''}) async => null;

  @override
  Future<List<Clip>> history({int limit = 20}) async => [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});
  final secureValues = <String, String?>{};

  setUp(() {
    secureValues.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
            (MethodCall call) async {
      final args = call.arguments as Map?;
      final key = args?['key'] as String?;
      if (key == null) return null;
      switch (call.method) {
        case 'read':
          return secureValues[key];
        case 'write':
          secureValues[key] = args?['value'] as String?;
          return null;
        case 'delete':
          secureValues.remove(key);
          return null;
        case 'deleteAll':
          secureValues.clear();
          return null;
        case 'readAll':
          return Map<String, String>.from(
              secureValues.map((k, v) => MapEntry(k, v ?? '')));
        default:
          return null;
      }
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
            null);
  });

  SettingsStore settings() {
    return SettingsStore()
      ..serverUrl = 'http://old-server:8899'
      ..token = 'old-token'
      ..deviceName = 'test'
      ..userId = 'u_old'
      ..userName = '旧用户';
  }

  const goodPayload = PairingPayload(
    server: 'http://8.148.235.80:8899',
    token: 'qr-token',
    name: 'Jackson 的 Mac',
  );

  group('PairingPayload codec', () {
    test('encode/decode round-trip keeps server, token, name', () {
      final decoded = PairingPayload.decode(goodPayload.encode());
      expect(decoded.server, 'http://8.148.235.80:8899');
      expect(decoded.token, 'qr-token');
      expect(decoded.name, 'Jackson 的 Mac');
      expect(decoded.key, isNull);
    });

    test('toJson always carries v=2 and a key field (reserved)', () {
      final json = goodPayload.toJson();
      expect(json['v'], 2);
      expect(json.containsKey('key'), isTrue);
      expect(json['key'], isNull);
    });

    test('round-trip keeps a base64 key when present (Phase 2 reserve)', () {
      const withKey = PairingPayload(
        server: 'http://8.148.235.80:8899',
        token: 'qr-token',
        key: 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
        name: 'Mac',
      );
      final decoded = PairingPayload.decode(withKey.encode());
      expect(decoded.key, withKey.key);
    });

    test('decode rejects malformed payloads with plain messages', () {
      const bad = [
        '',
        'not json at all',
        '[1, 2, 3]',
        '{"v": 1, "server": "http://x", "token": "t"}',
        '{"v": 3, "server": "http://x", "token": "t"}',
        '{"server": "http://x", "token": "t"}',
        '{"v": 2, "token": "t"}',
        '{"v": 2, "server": "ftp://x", "token": "t"}',
        '{"v": 2, "server": "not a url", "token": "t"}',
        '{"v": 2, "server": "http://x"}',
        '{"v": 2, "server": "http://x", "token": ""}',
        '{"v": 2, "server": "http://x", "token": "t", "key": "!!!"}',
        '{"v": 2, "server": "http://x", "token": "t", "key": 123}',
      ];
      for (final raw in bad) {
        expect(
          () => PairingPayload.decode(raw),
          throwsA(isA<PairingError>()),
          reason: 'should reject: $raw',
        );
      }
    });

    test('decode rejects keys that are not exactly 32 bytes', () {
      // 31 bytes and 33 bytes, base64-encoded. A truncated or padded
      // key must never be accepted and then fail at decrypt time.
      final shortKey = base64.encode(List<int>.generate(31, (i) => i));
      final longKey = base64.encode(List<int>.generate(33, (i) => i));
      for (final k in [shortKey, longKey]) {
        expect(
          () => PairingPayload.decode(
              '{"v": 2, "server": "http://x", "token": "t", "key": "$k"}'),
          throwsA(isA<PairingError>()),
          reason: 'should reject key of ${base64.decode(k).length} bytes',
        );
      }
    });

    test('decode accepts https servers and trims whitespace', () {
      final decoded = PairingPayload.decode(
        '  {"v": 2, "server": "https://clip.example.com/", "token": " t "}  ',
      );
      expect(decoded.server, 'https://clip.example.com/');
      expect(decoded.token, 't');
    });
  });

  group('SyncService.joinViaQr', () {
    test('success saves server, token and identity, records source', () async {
      final api = FakeJoinApi();
      final s = settings();
      final sync = SyncService(s, api: api);
      final err = await sync.joinViaQr(goodPayload, api: api);
      expect(err, isNull);
      expect(s.serverUrl, 'http://8.148.235.80:8899');
      // The scanned shared token is exchanged for this device's own.
      expect(s.token, 'device-token');
      expect(s.deviceId, 'dev_qr');
      expect(s.userId, 'u_qr');
      expect(s.userName, '扫码用户');
      expect(s.pairedDevices.map((d) => d.name), ['Jackson 的 Mac']);
      expect(sync.status, SyncStatus.ok);
    });

    test('401 leaves previous settings untouched (no partial state)', () async {
      final api = FakeJoinApi()
        ..meError = ApiException(401, 'unauthorized');
      final s = settings();
      final sync = SyncService(s, api: api);
      final err = await sync.joinViaQr(goodPayload, api: api);
      expect(err, contains('token 无效'));
      expect(s.serverUrl, 'http://old-server:8899');
      expect(s.token, 'old-token');
      expect(s.userId, 'u_old');
      expect(s.pairedDevices, isEmpty);
    });

    test('404 explains the server is too old', () async {
      final api = FakeJoinApi()..meError = ApiException(404, 'not found');
      final sync = SyncService(settings(), api: api);
      final err = await sync.joinViaQr(goodPayload, api: api);
      expect(err, contains('服务器太旧'));
    });

    test('network failure leaves previous settings untouched', () async {
      final api = FakeJoinApi()..meError = Exception('boom');
      final s = settings();
      final sync = SyncService(s, api: api);
      final err = await sync.joinViaQr(goodPayload, api: api);
      expect(err, isNotNull);
      expect(s.serverUrl, 'http://old-server:8899');
      expect(s.token, 'old-token');
    });

    test('re-scanning the same code is a harmless no-op', () async {
      final api = FakeJoinApi();
      final s = settings()
        ..serverUrl = 'http://8.148.235.80:8899'
        ..token = 'device-token'
        ..deviceId = 'dev_qr'
        ..userId = 'u_qr';
      final sync = SyncService(s, api: api);
      final err = await sync.joinViaQr(goodPayload, api: api);
      expect(err, isNull);
      // Already holds its own working token for this account: kept.
      expect(s.token, 'device-token');
      expect(s.deviceId, 'dev_qr');
    });
  });

  group('paired devices list', () {
    test('addPairedDevice dedupes and caps at 10', () async {
      final s = SettingsStore();
      await s.load();
      for (var i = 0; i < 11; i++) {
        await s.addPairedDevice('设备$i');
      }
      expect(s.pairedDevices.length, 10);
      expect(s.pairedDevices.first.name, '设备10');
      await s.addPairedDevice('设备5');
      expect(s.pairedDevices.length, 10);
      expect(s.pairedDevices.first.name, '设备5');

      // Persists across a fresh load.
      final s2 = SettingsStore();
      await s2.load();
      expect(s2.pairedDevices.first.name, '设备5');
    });
  });
}
