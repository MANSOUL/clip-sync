import 'dart:convert';

import 'package:clip_sync/api.dart';
import 'package:clip_sync/clipboard_listener.dart';
import 'package:clip_sync/crypto_vault.dart';
import 'package:clip_sync/image_clip.dart';
import 'package:clip_sync/pairing.dart';
import 'package:clip_sync/settings_store.dart';
import 'package:clip_sync/sync_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

/// In-memory fake of the server (subset of ../server.py behaviour).
class FakeClipApi extends ClipApi {
  FakeClipApi() : super(baseUrl: 'http://test', token: 'test-token');

  Clip? serverClip;
  List<Clip> serverHistory = [];
  final List<String> pushedTexts = [];
  final List<Map<String, dynamic>> pushedV2 = [];
  int migratedCount = 0;
  ApiException? latestError;
  ApiException? pushError;
  ApiException? pushV2Error;
  ApiException? migrateError;
  MeInfo? meInfo;
  ApiException? meError;
  int meCallCount = 0;
  int failMeOnCall = 0; // 0 = never; N = fail the Nth me() call with 401

  Clip _clip(String text, String device) => Clip(
        id: 'id${pushedTexts.length}',
        hash: SyncService.hashOf(text),
        text: text,
        device: device,
        ts: '2026-12-02T00:00:00+00:00',
        changed: true,
      );

  @override
  Future<Clip> push(String text, String device) async {
    if (pushError != null) throw pushError!;
    pushedTexts.add(text);
    final clip = _clip(text, device);
    serverClip = clip;
    serverHistory = [
      clip,
      ...serverHistory.where((c) => c.hash != clip.hash),
    ];
    return clip;
  }

  @override
  Future<Clip> pushV2({
    required String cipher,
    required String hash,
    required String kid,
    required String device,
  }) async {
    if (pushV2Error != null) throw pushV2Error!;
    pushedV2.add(
        {'cipher': cipher, 'hash': hash, 'kid': kid, 'device': device});
    final clip = Clip(
      id: 'v2-${pushedV2.length}',
      hash: hash,
      text: '',
      device: device,
      ts: '2026-12-02T00:00:00+00:00',
      changed: true,
      cipher: cipher,
      kid: kid,
      version: 2,
    );
    serverClip = clip;
    serverHistory = [
      clip,
      ...serverHistory.where((c) => c.hash != clip.hash),
    ];
    return clip;
  }

  @override
  Future<int> migrate(List<Map<String, dynamic>> clips) async {
    if (migrateError != null) throw migrateError!;
    migratedCount = clips.length;
    final v2clips = clips
        .map((e) => Clip(
              id: 'mig-${e['hash']}',
              hash: e['hash'] as String,
              text: '',
              device: e['device'] as String,
              ts: e['ts'] as String,
              changed: true,
              cipher: e['cipher'] as String,
              kid: e['kid'] as String,
              version: 2,
            ))
        .toList();
    serverHistory = v2clips;
    serverClip = v2clips.isNotEmpty ? v2clips.first : null;
    return clips.length;
  }

  @override
  Future<Clip?> latest({String since = ''}) async {
    if (latestError != null) throw latestError!;
    final cur = serverClip;
    if (cur == null) return null;
    if (since.isNotEmpty && since == cur.hash) {
      return Clip(
        id: '',
        hash: cur.hash,
        text: '',
        device: '',
        ts: '',
        changed: false,
      );
    }
    return cur;
  }

  @override
  Future<List<Clip>> history({int limit = 20}) async =>
      serverHistory.take(limit).toList();

  @override
  Future<bool> health() async => true;

  @override
  Future<MeInfo> me() async {
    meCallCount++;
    if (failMeOnCall > 0 && meCallCount == failMeOnCall) {
      throw ApiException(401, '{"error": "unauthorized"}');
    }
    if (meError != null) throw meError!;
    return meInfo ?? const MeInfo(userId: 'u_test', name: '测试');
  }

  @override
  Future<TokenGrant> requestToken({
    required String name,
    required String device,
  }) async {
    return TokenGrant(
        userId: 'u_new', token: 'new-token', name: name, deviceId: 'dev_1');
  }

  // ---- Phase 3 privacy closed loop ----

  List<DeviceInfo> devices = [];
  ApiException? devicesError;
  String deviceToken = 'device-token-2';
  ApiException? issueDeviceTokenError;
  final List<String> issuedDevices = [];
  final List<String> revokedDevices = [];
  ApiException? revokeError;
  String? rotatedToken;
  ApiException? rotateError;
  int rotateCalls = 0;
  ApiException? clearError;
  ApiException? deleteError;
  final List<String> deletedAccounts = [];

  @override
  Future<List<DeviceInfo>> getDevices() async {
    if (devicesError != null) throw devicesError!;
    return List<DeviceInfo>.from(devices);
  }

  @override
  Future<DeviceTokenGrant> issueDeviceToken({required String device}) async {
    if (issueDeviceTokenError != null) throw issueDeviceTokenError!;
    issuedDevices.add(device);
    return DeviceTokenGrant(
        token: deviceToken, deviceId: 'dev_2', userId: 'u_test');
  }

  @override
  Future<void> revokeDevice(String deviceId) async {
    if (revokeError != null) throw revokeError!;
    revokedDevices.add(deviceId);
    devices.removeWhere((d) => d.deviceId == deviceId);
  }

  @override
  Future<DeviceTokenGrant> rotateToken() async {
    if (rotateError != null) throw rotateError!;
    rotateCalls++;
    return DeviceTokenGrant(
        token: rotatedToken ?? 'rotated-token',
        deviceId: 'dev_1',
        userId: 'u_test');
  }

  @override
  Future<int> clearHistory() async {
    if (clearError != null) throw clearError!;
    final n = serverHistory.length;
    serverClip = null;
    serverHistory = [];
    return n;
  }

  @override
  Future<void> deleteAccount(String name) async {
    if (deleteError != null) throw deleteError!;
    deletedAccounts.add(name);
  }

  // ---- Phase 5 image sync ----

  final List<Map<String, dynamic>> pushedImages = [];
  ApiException? pushImageError;
  ApiException? getBlobError;
  final Map<String, String> serverBlobs = {}; // hash -> cipher

  @override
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
    if (pushImageError != null) throw pushImageError!;
    pushedImages.add({
      'cipher': cipher,
      'hash': hash,
      'kid': kid,
      'device': device,
      'format': format,
      'width': width,
      'height': height,
      'size': size,
      'thumb': thumb,
    });
    serverBlobs[hash] = cipher;
    final clip = Clip(
      id: 'img-${pushedImages.length}',
      hash: hash,
      text: '',
      device: device,
      ts: '2026-12-04T00:00:00+00:00',
      changed: true,
      cipher: '',
      kid: kid,
      version: 2,
      kind: 'image',
      format: format,
      width: width,
      height: height,
      size: size,
      thumb: thumb,
    );
    serverClip = clip;
    serverHistory = [
      clip,
      ...serverHistory.where((c) => c.hash != clip.hash),
    ];
    return clip;
  }

  @override
  Future<ImageBlob> getBlob(String hash) async {
    if (getBlobError != null) throw getBlobError!;
    final cipher = serverBlobs[hash];
    if (cipher == null) throw ApiException(404, '{"error": "not found"}');
    final entry = serverHistory.firstWhere(
      (c) => c.hash == hash,
      orElse: () => serverClip!,
    );
    return ImageBlob(
      hash: hash,
      cipher: cipher,
      kid: entry.kid,
      format: entry.format,
      width: entry.width,
      height: entry.height,
      size: entry.size,
    );
  }

  @override
  Future<List<Clip>> images({int limit = 20}) async {
    return serverHistory.where((c) => c.isImage).take(limit).toList();
  }
}

/// Fake system clipboard behind the platform channel.
/// [text] null = clipboard holds no text (empty / image / read failed).
class FakeClipboard {
  String? text;
  bool failWrite = false;
  final List<String> written = [];

  Future<Object?> handle(MethodCall call) async {
    if (call.method == 'Clipboard.getData') {
      final t = text;
      if (t == null) return null;
      return <String, Object?>{'text': t};
    }
    if (call.method == 'Clipboard.setData') {
      if (failWrite) throw PlatformException(code: 'locked');
      final t = (call.arguments as Map)['text'] as String;
      written.add(t);
      text = t;
      return null;
    }
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  late FakeClipApi api;
  late FakeClipboard clipboard;
  final secureValues = <String, String?>{};

  /// Phase 5: bytes the native clipboard-image channel hands over
  /// (null = no image on the clipboard), images written back through
  /// it, and a switch to make writes fail.
  Uint8List? fakeImageBytes;
  bool failImageWrite = false;
  final List<Uint8List> writtenImages = [];

  setUp(() {
    api = FakeClipApi();
    clipboard = FakeClipboard();
    secureValues.clear();
    fakeImageBytes = null;
    failImageWrite = false;
    writtenImages.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, clipboard.handle);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('clip_sync/clipboard'),
            (MethodCall call) async {
      if (call.method == 'getClipboardImage') {
        final bytes = fakeImageBytes;
        if (bytes == null) return null;
        return {'format': 'png', 'data': base64.encode(bytes)};
      }
      if (call.method == 'setClipboardImage') {
        if (failImageWrite) return false;
        final args = call.arguments as Map;
        writtenImages.add(base64.decode(args['data'] as String));
        return true;
      }
      return null;
    });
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
        .setMockMethodCallHandler(SystemChannels.platform, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('clip_sync/clipboard'), null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), null);
  });

  SettingsStore settings({String lastHash = ''}) {
    final s = SettingsStore()
      ..serverUrl = 'http://test'
      ..token = 'test-token'
      ..deviceName = 'test'
      ..lastHash = lastHash;
    return s;
  }

  Clip serverClip(String text) => Clip(
        id: 'srv',
        hash: SyncService.hashOf(text),
        text: text,
        device: 'other',
        ts: '2026-12-02T00:00:00+00:00',
        changed: true,
      );

  /// The master key SyncService generated/stored (test-only, fresh per
  /// test via the secure-storage mock). Reads the same key the app
  /// persists under 'clip_master_key'.
  Uint8List? storedTestKey() {
    final b64 = secureValues['clip_master_key'];
    if (b64 == null || b64.isEmpty) return null;
    return CryptoVault.keyFromBase64(b64);
  }

  /// A fixed test-only key (never a real key): bytes 0..31.
  Uint8List testKey() =>
      Uint8List.fromList(List<int>.generate(32, (i) => i));

  /// Seed the fake server with a v2 clip encrypted under [key].
  Future<Clip> seedV2(String text, Uint8List key, {String device = 'other'}) async {
    final vault = CryptoVault();
    final cipher = await vault.encrypt(key, text);
    return api.pushV2(
      cipher: cipher,
      hash: CryptoVault.fingerprint(key, text),
      kid: CryptoVault.kidOf(key),
      device: device,
    );
  }

  /// Settings pre-loaded with a known master key (a device that already
  /// paired / generated one).
  SettingsStore settingsWithKey(Uint8List key, {String lastHash = ''}) {
    return settings(lastHash: lastHash)
      ..masterKeyBase64 = CryptoVault.keyToBase64(key);
  }

  test('adopt pushes new local content instead of overwriting it (B1)', () async {
    api.serverClip = serverClip('server old');
    clipboard.text = 'fresh local';
    final sync = SyncService(
        settings(lastHash: SyncService.hashOf('server old')),
        api: api);
    await sync.adoptServerState();
    // Phase 2: the push is encrypted — no plaintext ever reaches the
    // fake server, and the ciphertext decrypts back to the local text.
    expect(api.pushedTexts, isEmpty);
    expect(api.pushedV2, hasLength(1));
    expect(api.pushedV2.first['kid'], sync.kid);
    expect(api.pushedV2.first['kid'], isNotEmpty);
    final key = storedTestKey();
    expect(key, isNotNull);
    expect(await CryptoVault().decrypt(
        key!, api.pushedV2.first['cipher'] as String), 'fresh local');
    expect(clipboard.written, isEmpty);
    expect(sync.lastHash, api.serverClip?.hash);
    expect(sync.currentClip?.text, 'fresh local');
    expect(sync.encryptionOn, isTrue);
  });

  test('adopt pulls server when local is already synced (B1)', () async {
    api.serverClip = serverClip('from server');
    clipboard.text = 'synced';
    final sync = SyncService(
        settings(lastHash: SyncService.hashOf('synced')),
        api: api);
    await sync.adoptServerState();
    expect(api.pushedTexts, isEmpty);
    expect(clipboard.written, ['from server']);
    expect(sync.lastHash, SyncService.hashOf('from server'));
    expect(sync.currentClip?.text, 'from server');
  });

  test('adopt leaves a non-text clipboard alone (B1)', () async {
    api.serverClip = serverClip('from server');
    clipboard.text = null; // image / empty / read failed
    final sync = SyncService(
        settings(lastHash: SyncService.hashOf('old')),
        api: api);
    await sync.adoptServerState();
    expect(api.pushedTexts, isEmpty);
    expect(clipboard.written, isEmpty);
    // Server state is still adopted; the image stays put.
    expect(sync.lastHash, SyncService.hashOf('from server'));
    expect(sync.currentClip?.text, 'from server');
  });

  test('adopt write failure does not corrupt the hash (B3)', () async {
    api.serverClip = serverClip('newer');
    clipboard.text = 'synced';
    clipboard.failWrite = true;
    final sync = SyncService(
        settings(lastHash: SyncService.hashOf('synced')),
        api: api);
    await sync.adoptServerState();
    // Phase 2: the hash is now the HMAC fingerprint under the
    // generated key — still the fingerprint of 'synced', uncorrupted
    // by the failed write.
    final key = storedTestKey();
    expect(key, isNotNull);
    expect(sync.lastHash, CryptoVault.fingerprint(key!, 'synced'));
    expect(api.pushedTexts, isEmpty);
    expect(api.pushedV2, isEmpty);
  });

  test('push refused while server state unknown after adopt failure (B2)',
      () async {
    api.latestError = ApiException(500, 'boom');
    clipboard.text = 'local text';
    final sync = SyncService(settings(), api: api);
    await sync.adoptServerState();
    expect(sync.serverKnown, isFalse);
    await sync.syncNow();
    expect(api.pushedTexts, isEmpty);
    // Once adopt succeeds, the same local text pushes (encrypted).
    api.latestError = null;
    await sync.syncNow();
    expect(api.pushedTexts, isEmpty);
    expect(api.pushedV2, hasLength(1));
    final key = storedTestKey();
    expect(key, isNotNull);
    expect(await CryptoVault().decrypt(
        key!, api.pushedV2.first['cipher'] as String), 'local text');
    expect(sync.currentClip?.text, 'local text');
  });

  test('oversize text is skipped and poll still runs (B4)', () async {
    api.serverClip = serverClip('from server');
    clipboard.text = 'x' * (maxTextChars + 1);
    final sync = SyncService(
        settings(lastHash: SyncService.hashOf('old')),
        api: api);
    await sync.syncNow();
    expect(api.pushedTexts, isEmpty);
    expect(sync.statusMessage, contains('太大了'));
    // Poll still ran: server state adopted, oversize text left alone.
    expect(sync.lastHash, SyncService.hashOf('from server'));
    expect(clipboard.written, isEmpty);
    expect(clipboard.text ?? '', startsWith('x'));
  });

  test('token switch resets sync state (B5)', () async {
    api.serverClip = serverClip('mine');
    clipboard.text = 'mine';
    final sync = SyncService(
        settings(lastHash: SyncService.hashOf('mine')),
        api: api);
    await sync.adoptServerState();
    sync.history = [serverClip('mine')];
    await sync.resetForTokenChange();
    expect(sync.lastHash, isEmpty);
    expect(sync.currentClip, isNull);
    expect(sync.history, isEmpty);
    expect(sync.serverKnown, isFalse);
    // Phase 2: the old account's key is dropped too.
    expect(sync.encryptionOn, isFalse);
    expect(sync.needsKeyPairing, isFalse);
    expect(storedTestKey(), isNull);
  });

  test('history restore writes clipboard, updates state, pushes once (B7)',
      () async {
    api.serverClip = serverClip('current');
    clipboard.text = 'current';
    final sync = SyncService(
        settings(lastHash: SyncService.hashOf('current')),
        api: api);
    await sync.adoptServerState();
    final err = await sync.restoreFromHistory(serverClip('old one'));
    expect(err, isNull);
    expect(clipboard.written, contains('old one'));
    // Phase 2: the restore push is encrypted.
    expect(api.pushedTexts, isEmpty);
    expect(api.pushedV2, hasLength(1));
    final key = storedTestKey();
    expect(key, isNotNull);
    expect(await CryptoVault().decrypt(
        key!, api.pushedV2.first['cipher'] as String), 'old one');
    expect(sync.currentClip?.text, 'old one');
    expect(sync.lastHash, api.serverClip?.hash);
  });

  test('history restore reports a clipboard write failure (B7)', () async {
    api.serverClip = serverClip('current');
    clipboard.text = 'current';
    clipboard.failWrite = true;
    final sync = SyncService(
        settings(lastHash: SyncService.hashOf('current')),
        api: api);
    await sync.adoptServerState();
    final err = await sync.restoreFromHistory(serverClip('old one'));
    expect(err, isNotNull);
    expect(api.pushedTexts, isEmpty);
  });

  test('verifyIdentity clears the name on 401 (B6)', () async {
    final s = settings()
      ..userId = 'u_old'
      ..userName = '小明';
    final sync = SyncService(s, api: api);
    api.meError = ApiException(401, '{"error": "unauthorized"}');
    expect(await sync.verifyIdentity(), isFalse);
    expect(s.userId, isEmpty);
    expect(s.userName, isEmpty);
  });

  test('verifyIdentity stores the name from /me (B6)', () async {
    final s = settings();
    final sync = SyncService(s, api: api);
    api.meInfo = const MeInfo(userId: 'u_abc', name: '小红');
    expect(await sync.verifyIdentity(), isTrue);
    expect(s.userId, 'u_abc');
    expect(s.userName, '小红');
  });

  test('friendlyError maps status codes to plain language (B8)', () {
    expect(SyncService.friendlyError(ApiException(401, 'x')),
        'token 无效，请检查设置');
    // 413 covers both channels now: text over 200KB and images over
    // 5MB, so the message stays generic (Phase 5).
    expect(SyncService.friendlyError(ApiException(413, 'x')),
        '内容太大，无法同步');
    expect(SyncService.friendlyError(ApiException(429, 'x')),
        '请求太频繁，稍后再试');
  });

  test('normalizeServerUrl adds http:// when the scheme is missing (I13)',
      () {
    expect(SettingsStore.normalizeServerUrl('8.148.235.80:8899'),
        'http://8.148.235.80:8899');
    expect(SettingsStore.normalizeServerUrl('http://8.148.235.80:8899'),
        'http://8.148.235.80:8899');
    expect(SettingsStore.normalizeServerUrl('https://example.com'),
        'https://example.com');
    expect(SettingsStore.normalizeServerUrl(''), '');
  });

  test('ClipboardListener falls back when no native plugin exists (I10)',
      () async {
    expect(await ClipboardListener().start(() {}), isFalse);
  });

  group('Phase 2 E2E encryption', () {
    test('pull decrypts a v2 clip from another device', () async {
      final key = testKey();
      await seedV2('from server 2', key);
      // Local text is already synced (its fingerprint matches), so
      // adopt falls through to the server pull instead of pushing.
      clipboard.text = 'synced';
      final sync = SyncService(
          settingsWithKey(key,
              lastHash: CryptoVault.fingerprint(key, 'synced')),
          api: api);
      await sync.adoptServerState();
      expect(clipboard.written, ['from server 2']);
      expect(sync.currentClip?.text, 'from server 2');
      expect(sync.lastHash, api.serverClip?.hash);
    });

    test('unknown kid prompts re-pair and leaves the clipboard alone',
        () async {
      final otherKey = testKey();
      await seedV2('from another key', otherKey);
      final myKey =
          Uint8List.fromList(List<int>.generate(32, (i) => 255 - i));
      clipboard.text = null;
      final sync = SyncService(settingsWithKey(myKey), api: api);
      await sync.adoptServerState();
      expect(clipboard.written, isEmpty);
      expect(sync.currentClip, isNull);
      expect(sync.statusMessage, contains('重新扫码配对'));
      // Server state is still recorded so we don't loop.
      expect(sync.lastHash, api.serverClip?.hash);
    });

    test('corrupt v2 cipher fails closed with a readable error', () async {
      final key = testKey();
      final clip = await seedV2('secret text', key);
      // Corrupt one byte of the ciphertext (keep valid base64).
      final raw = base64.decode(clip.cipher);
      raw[30] ^= 0x01;
      api.serverClip = Clip(
        id: clip.id,
        hash: clip.hash,
        text: '',
        device: clip.device,
        ts: clip.ts,
        changed: true,
        cipher: base64.encode(raw),
        kid: clip.kid,
        version: 2,
      );
      clipboard.text = null;
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      expect(clipboard.written, isEmpty);
      expect(sync.currentClip, isNull);
      expect(sync.statusMessage, contains('篡改'));
    });

    test('no key + v2 on server means pair via QR, never generate',
        () async {
      final key = testKey();
      await seedV2('already encrypted', key);
      api.pushedV2.clear(); // the seed itself is not a sync push
      clipboard.text = 'my local text';
      final sync = SyncService(settings(), api: api);
      await sync.adoptServerState();
      expect(sync.needsKeyPairing, isTrue);
      expect(sync.encryptionOn, isFalse);
      expect(storedTestKey(), isNull);
      expect(sync.statusMessage, contains('扫码'));
      expect(api.pushedTexts, isEmpty);
      expect(api.pushedV2, isEmpty);
      expect(clipboard.written, isEmpty);
    });

    test('migration encrypts v1 history client-side', () async {
      api.serverHistory = [serverClip('newest'), serverClip('older')];
      api.serverClip = serverClip('newest');
      clipboard.text = 'newest';
      final sync = SyncService(
          settings(lastHash: SyncService.hashOf('newest')), api: api);
      await sync.adoptServerState();
      expect(api.migratedCount, 2);
      expect(sync.encryptionOn, isTrue);
      final key = storedTestKey();
      expect(key, isNotNull);
      // Every migrated envelope decrypts back to the original text,
      // and the server never saw plaintext (pushedTexts stays empty).
      expect(api.pushedTexts, isEmpty);
      final vault = CryptoVault();
      final texts = <String>[];
      for (final c in api.serverHistory) {
        expect(c.version, 2);
        texts.add(await vault.decrypt(key!, c.cipher));
      }
      expect(texts, ['newest', 'older']);
      expect(sync.currentClip?.text, 'newest');
      expect(sync.lastHash, api.serverClip?.hash);
    });

    test('migration 409 drops the local key and asks for pairing',
        () async {
      api.serverHistory = [serverClip('theirs')];
      api.serverClip = serverClip('theirs');
      api.migrateError = ApiException(409, 'already migrated');
      clipboard.text = null;
      final sync = SyncService(settings(), api: api);
      await sync.adoptServerState();
      expect(sync.encryptionOn, isFalse);
      expect(sync.needsKeyPairing, isTrue);
      expect(storedTestKey(), isNull);
      expect(sync.statusMessage, contains('另一台设备'));
    });

    test('join via QR adopts the key and pulls v2 clips', () async {
      final key = testKey();
      await seedV2('paired content', key);
      // Local text is already synced, so adopt pulls the server clip.
      clipboard.text = 'synced';
      final sync = SyncService(
          settings(lastHash: CryptoVault.fingerprint(key, 'synced')),
          api: api);
      final payload = PairingPayload(
        server: 'http://test',
        token: 'test-token',
        name: 'other',
        key: CryptoVault.keyToBase64(key),
      );
      final err = await sync.joinViaQr(payload, api: api);
      expect(err, isNull);
      expect(sync.encryptionOn, isTrue);
      expect(sync.kid, CryptoVault.kidOf(key));
      expect(clipboard.written, ['paired content']);
      expect(sync.currentClip?.text, 'paired content');
    });

    test('join via QR without a key on an encrypted account needs pairing',
        () async {
      final key = testKey();
      await seedV2('encrypted', key);
      clipboard.text = null;
      final sync = SyncService(settings(), api: api);
      const payload = PairingPayload(
        server: 'http://test',
        token: 'test-token',
        name: 'other',
      );
      final err = await sync.joinViaQr(payload, api: api);
      expect(err, isNull);
      expect(sync.needsKeyPairing, isTrue);
      expect(sync.encryptionOn, isFalse);
      expect(storedTestKey(), isNull);
      expect(clipboard.written, isEmpty);
    });

    test('rotating the key changes the kid and the status message',
        () async {
      final oldKey = testKey();
      await seedV2('before rotation', oldKey);
      // Local text is already synced, so adopt pulls the server clip.
      clipboard.text = 'synced';
      final sync = SyncService(
          settingsWithKey(oldKey,
              lastHash: CryptoVault.fingerprint(oldKey, 'synced')),
          api: api);
      await sync.adoptServerState();
      expect(clipboard.written, ['before rotation']);
      final oldKid = sync.kid;
      final err = await sync.rotateKey();
      expect(err, isNull);
      expect(sync.encryptionOn, isTrue);
      expect(sync.kid, isNot(oldKid));
      expect(sync.kid, isNotEmpty);
      expect(sync.statusMessage, contains('加密密钥已重置'));
    });

    test('a pairing code in the clipboard is never pushed to the server',
        () async {
      final code = PairingPayload(
        server: 'http://test',
        token: 'someone-elses-token',
        name: 'other',
        key: CryptoVault.keyToBase64(testKey()),
      ).encode();
      clipboard.text = code;
      final sync = SyncService(settings(), api: api);
      await sync.adoptServerState();
      expect(api.pushedTexts, isEmpty);
      expect(api.pushedV2, isEmpty);
      await sync.syncNow();
      expect(api.pushedTexts, isEmpty);
      expect(api.pushedV2, isEmpty);
    });

    test('history restore does not push a pairing code', () async {
      final key = testKey();
      final code = PairingPayload(
        server: 'http://test',
        token: 't',
        name: 'x',
        key: CryptoVault.keyToBase64(key),
      ).encode();
      clipboard.text = 'current';
      api.serverClip = serverClip('current');
      final sync = SyncService(
          settingsWithKey(key,
              lastHash: CryptoVault.fingerprint(key, 'current')),
          api: api);
      await sync.adoptServerState();
      expect(api.pushedV2, isEmpty);
      final err = await sync.restoreFromHistory(serverClip(code));
      expect(err, contains('不会同步'));
      expect(clipboard.written, contains(code));
      expect(api.pushedTexts, isEmpty);
      expect(api.pushedV2, isEmpty);
    });

    test('refreshHistory decrypts v2 items and skips unreadable ones',
        () async {
      final key = testKey();
      final otherKey =
          Uint8List.fromList(List<int>.generate(32, (i) => 255 - i));
      final good = await seedV2('good one', key);
      final vault = CryptoVault();
      final badCipher = await vault.encrypt(otherKey, 'not mine');
      api.serverHistory = [
        good,
        Clip(
          id: 'bad',
          hash: CryptoVault.fingerprint(otherKey, 'not mine'),
          text: '',
          device: 'other',
          ts: '2026-12-02T00:00:00+00:00',
          changed: true,
          cipher: badCipher,
          kid: CryptoVault.kidOf(otherKey),
          version: 2,
        ),
      ];
      clipboard.text = null;
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      await sync.refreshHistory();
      expect(sync.history.map((c) => c.text), ['good one']);
      expect(sync.statusMessage, contains('无法解密'));
    });
  });

  group('Phase 3 privacy closed loop', () {
    test('loadDevices returns the server device list', () async {
      api.devices = [
        const DeviceInfo(
          deviceId: 'dev_1',
          device: 'phone',
          createdAt: '2026-12-01T00:00:00+00:00',
          lastSeen: '',
          isCurrent: false,
        ),
        const DeviceInfo(
          deviceId: 'dev_2',
          device: 'mac',
          createdAt: '2026-12-02T00:00:00+00:00',
          lastSeen: '2026-12-04T00:00:00+00:00',
          isCurrent: true,
        ),
      ];
      final sync = SyncService(settings(), api: api);
      final devices = await sync.loadDevices();
      expect(devices, hasLength(2));
      expect(devices!.firstWhere((d) => d.isCurrent).device, 'mac');
      expect(devices.first.lastActive, '2026-12-01T00:00:00+00:00');
    });

    test('loadDevices fails closed on server errors', () async {
      api.devicesError = ApiException(500, 'boom');
      final sync = SyncService(settings(), api: api);
      expect(await sync.loadDevices(), isNull);
      expect(sync.statusMessage, isNotEmpty);
    });

    test('revokeDevice succeeds and removes the device', () async {
      api.devices = [
        const DeviceInfo(
          deviceId: 'dev_2',
          device: 'mac',
          createdAt: '2026-12-02T00:00:00+00:00',
          lastSeen: '',
          isCurrent: false,
        ),
      ];
      final sync = SyncService(settings(), api: api);
      expect(await sync.revokeDevice('dev_2'), isNull);
      expect(api.revokedDevices, ['dev_2']);
      expect(api.devices, isEmpty);
    });

    test('revokeDevice reports a missing device plainly', () async {
      api.revokeError = ApiException(404, 'not found');
      final sync = SyncService(settings(), api: api);
      final err = await sync.revokeDevice('dev_nope');
      expect(err, contains('已经不在列表里'));
      expect(api.revokedDevices, isEmpty);
    });

    test('revokeDevice refuses the current device', () async {
      api.revokeError = ApiException(400, 'cannot revoke current device');
      final sync = SyncService(settings(), api: api);
      final err = await sync.revokeDevice('dev_mine');
      expect(err, contains('不能吊销本机'));
    });

    test('rotateToken writes the new token to secure storage', () async {
      api.rotatedToken = 'rotated-token-9';
      final s = settings();
      final sync = SyncService(s, api: api);
      expect(await sync.rotateToken(), isNull);
      expect(s.token, 'rotated-token-9');
      expect(secureValues['clip_sync_token'], 'rotated-token-9');
      expect(s.deviceId, 'dev_1');
      expect(api.rotateCalls, 1);
    });

    test('rotateToken failure leaves the old token untouched', () async {
      api.rotateError = ApiException(429, 'too many requests');
      final s = settings();
      final sync = SyncService(s, api: api);
      final err = await sync.rotateToken();
      expect(err, isNotNull);
      expect(s.token, 'test-token');
      expect(secureValues['clip_sync_token'], isNull);
      expect(api.rotateCalls, 0);
    });

    test('clearHistory empties local state without re-pushing the clipboard',
        () async {
      final key = testKey();
      await seedV2('one', key);
      await seedV2('two', key);
      await seedV2('three', key);
      clipboard.text = 'three';
      final sync = SyncService(
          settingsWithKey(key,
              lastHash: CryptoVault.fingerprint(key, 'three')),
          api: api);
      await sync.adoptServerState();
      expect(sync.currentClip?.text, 'three');
      api.pushedV2.clear(); // the seeds are not sync pushes
      final deleted = await sync.clearHistory();
      expect(deleted, 3);
      expect(sync.currentClip, isNull);
      expect(sync.history, isEmpty);
      expect(sync.serverKnown, isTrue);
      // The clipboard still holds the cleared text, but its
      // fingerprint still matches _lastHash: the next tick must NOT
      // re-push it.
      await sync.syncNow();
      expect(api.pushedV2, isEmpty);
      expect(api.pushedTexts, isEmpty);
    });

    test('clearHistory failure keeps local state untouched', () async {
      final key = testKey();
      await seedV2('keep me', key);
      clipboard.text = 'keep me';
      final sync = SyncService(
          settingsWithKey(key,
              lastHash: CryptoVault.fingerprint(key, 'keep me')),
          api: api);
      await sync.adoptServerState();
      api.clearError = ApiException(500, 'boom');
      final deleted = await sync.clearHistory();
      expect(deleted, isNull);
      expect(sync.currentClip?.text, 'keep me');
      expect(api.serverClip, isNotNull);
    });

    test('deleteAccount wipes token, key, identity and history locally',
        () async {
      final key = testKey();
      await seedV2('mine', key);
      clipboard.text = 'mine';
      final s = settingsWithKey(key,
          lastHash: CryptoVault.fingerprint(key, 'mine'))
        ..userId = 'u_test'
        ..userName = '测试';
      final sync = SyncService(s, api: api);
      await sync.adoptServerState();
      sync.history = [serverClip('mine')];
      expect(await sync.deleteAccount('测试'), isNull);
      expect(s.token, isEmpty);
      expect(s.userId, isEmpty);
      expect(s.userName, isEmpty);
      expect(s.masterKeyBase64, isEmpty);
      expect(secureValues['clip_sync_token'], isNull);
      expect(secureValues['clip_master_key'], isNull);
      expect(sync.encryptionOn, isFalse);
      expect(sync.currentClip, isNull);
      expect(sync.history, isEmpty);
      expect(sync.serverKnown, isFalse);
      expect(sync.status, SyncStatus.unconfigured);
      expect(api.deletedAccounts, ['测试']);
    });

    test('deleteAccount with a wrong nickname fails closed', () async {
      final key = testKey();
      await seedV2('mine', key);
      clipboard.text = 'mine';
      final s = settingsWithKey(key,
          lastHash: CryptoVault.fingerprint(key, 'mine'))
        ..userId = 'u_test'
        ..userName = '测试';
      final sync = SyncService(s, api: api);
      await sync.adoptServerState();
      api.deleteError = ApiException(400, 'name does not match');
      final err = await sync.deleteAccount('不对');
      expect(err, contains('昵称不对'));
      // Fail closed: nothing local is touched.
      expect(s.token, 'test-token');
      expect(s.userName, '测试');
      expect(sync.encryptionOn, isTrue);
      expect(sync.currentClip?.text, 'mine');
      expect(api.deletedAccounts, isEmpty);
    });

    test('requestToken stores the granted device id', () async {
      final s = settings();
      final sync = SyncService(s, api: api);
      expect(await sync.requestToken('新人'), isNull);
      expect(s.token, 'new-token');
      expect(s.deviceId, 'dev_1');
    });

    test('join via QR on the same account exchanges a per-device token',
        () async {
      final key = testKey();
      await seedV2('paired content', key);
      clipboard.text = 'synced';
      final s = settingsWithKey(key,
          lastHash: CryptoVault.fingerprint(key, 'synced'))
        ..userId = 'u_test'
        ..userName = '测试';
      final sync = SyncService(s, api: api);
      final payload = PairingPayload(
        server: 'http://test',
        token: 'test-token',
        name: 'other',
        key: CryptoVault.keyToBase64(key),
      );
      final err = await sync.joinViaQr(payload, api: api);
      expect(err, isNull);
      expect(s.token, 'device-token-2');
      expect(s.deviceId, 'dev_2');
      expect(api.issuedDevices, ['test']);
      // Same account: no reset — the key and the last-synced state
      // survive, and the new content still pulls.
      expect(sync.encryptionOn, isTrue);
      expect(sync.kid, CryptoVault.kidOf(key));
      expect(clipboard.written, ['paired content']);
    });

    test('re-scanning the same code reuses this device token', () async {
      final key = testKey();
      await seedV2('paired content', key);
      clipboard.text = 'synced';
      final s = settingsWithKey(key,
          lastHash: CryptoVault.fingerprint(key, 'synced'))
        ..userId = 'u_test'
        ..userName = '测试'
        ..token = 'device-token-2'
        ..deviceId = 'dev_2';
      final sync = SyncService(s, api: api);
      final payload = PairingPayload(
        server: 'http://test',
        token: 'test-token',
        name: 'other',
        key: CryptoVault.keyToBase64(key),
      );
      final err = await sync.joinViaQr(payload, api: api);
      expect(err, isNull);
      // Already has its own working token: keep it, issue nothing.
      expect(s.token, 'device-token-2');
      expect(s.deviceId, 'dev_2');
      expect(api.issuedDevices, isEmpty);
      expect(clipboard.written, ['paired content']);
    });

    test('re-scanning after a revoke exchanges a fresh token', () async {
      final key = testKey();
      await seedV2('paired content', key);
      clipboard.text = 'synced';
      final s = settingsWithKey(key,
          lastHash: CryptoVault.fingerprint(key, 'synced'))
        ..userId = 'u_test'
        ..userName = '测试'
        ..token = 'device-token-2'
        ..deviceId = 'dev_2';
      final sync = SyncService(s, api: api);
      // The scanned code verifies (1st /me), but this device's own
      // token was revoked elsewhere, so the 2nd /me (current token)
      // 401s — the dead token must not be kept.
      api.failMeOnCall = 2;
      api.deviceToken = 'device-token-3';
      final payload = PairingPayload(
        server: 'http://test',
        token: 'test-token',
        name: 'other',
        key: CryptoVault.keyToBase64(key),
      );
      final err = await sync.joinViaQr(payload, api: api);
      expect(err, isNull);
      expect(api.issuedDevices, ['test']);
      expect(s.token, 'device-token-3');
      expect(s.deviceId, 'dev_2');
      expect(clipboard.written, ['paired content']);
    });

    test('join via QR falls back to the scanned token on an old server',
        () async {
      final key = testKey();
      await seedV2('paired content', key);
      clipboard.text = 'synced';
      final s = settingsWithKey(key,
          lastHash: CryptoVault.fingerprint(key, 'synced'))
        ..userId = 'u_test'
        ..userName = '测试';
      final sync = SyncService(s, api: api);
      api.issueDeviceTokenError = ApiException(404, 'not found');
      final payload = PairingPayload(
        server: 'http://test',
        token: 'test-token',
        name: 'other',
        key: CryptoVault.keyToBase64(key),
      );
      final err = await sync.joinViaQr(payload, api: api);
      expect(err, isNull);
      expect(s.token, 'test-token');
      expect(api.issuedDevices, isEmpty);
      expect(clipboard.written, ['paired content']);
    });
  });

  group('Phase 5 image sync', () {
    /// A small test image (PNG, no alpha) for the clipboard mock.
    Uint8List testImagePng({int width = 120, int height = 80}) {
      final image = img.Image(width: width, height: height);
      img.fill(image, color: img.ColorRgb8(10, 200, 90));
      return img.encodePng(image);
    }

    /// Seed the fake server with a v2 image encrypted under [key].
    Future<Clip> seedV2Image(Uint8List imageBytes, Uint8List key) async {
      final vault = CryptoVault();
      final prepared = ImageClip.prepare(imageBytes)!;
      final cipher = await vault.encryptBytes(key, prepared.bytes);
      final thumb = ImageClip.thumbnail(prepared.bytes)!;
      final thumbCipher = await vault.encryptBytes(key, thumb);
      return api.pushImage(
        cipher: cipher,
        hash: CryptoVault.fingerprintBytes(key, prepared.bytes),
        kid: CryptoVault.kidOf(key),
        device: 'other',
        format: prepared.format,
        width: prepared.width,
        height: prepared.height,
        size: prepared.bytes.length,
        thumb: thumbCipher,
      );
    }

    test('adopt pushes a new local image when the clipboard holds no text',
        () async {
      final key = testKey();
      fakeImageBytes = testImagePng();
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      expect(api.pushedImages, hasLength(1));
      expect(api.pushedTexts, isEmpty);
      final pushed = api.pushedImages.first;
      expect(pushed['format'], 'jpeg');
      expect(pushed['width'], 120);
      expect(pushed['height'], 80);
      // The ciphertext decrypts to the prepared image bytes.
      final decrypted = await CryptoVault()
          .decryptBytes(key, pushed['cipher'] as String);
      expect(decrypted.length, pushed['size']);
      expect(img.decodeImage(decrypted)!.width, 120);
      expect(CryptoVault.fingerprintBytes(key, decrypted),
          pushed['hash']);
      expect(sync.lastHash, pushed['hash']);
      expect(sync.currentClip?.isImage, isTrue);
      expect(sync.currentClip?.thumbnail, isNotNull);
      expect(clipboard.written, isEmpty);
      expect(writtenImages, isEmpty);
    });

    test('text on the clipboard wins over an image', () async {
      final key = testKey();
      clipboard.text = 'some text';
      fakeImageBytes = testImagePng();
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      expect(api.pushedV2, hasLength(1));
      expect(api.pushedImages, isEmpty);
      expect(sync.currentClip?.text, 'some text');
    });

    test('adopt pulls a server image onto the clipboard', () async {
      final key = testKey();
      await seedV2Image(testImagePng(), key);
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      expect(writtenImages, hasLength(1));
      expect(img.decodeImage(writtenImages.first)!.width, 120);
      expect(sync.currentClip?.isImage, isTrue);
      expect(sync.currentClip?.thumbnail, isNotNull);
      expect(sync.lastHash, api.serverClip?.hash);
    });

    test('a corrupt image thumbnail fails closed and leaves the clipboard alone',
        () async {
      final key = testKey();
      api.serverClip = Clip(
        id: 'bad',
        hash: 'a' * 64,
        text: '',
        device: 'other',
        ts: '2026-12-04T00:00:00+00:00',
        changed: true,
        kid: CryptoVault.kidOf(key),
        version: 2,
        kind: 'image',
        format: 'png',
        width: 10,
        height: 10,
        size: 100,
        thumb: 'not-valid-base64!!!',
      );
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      expect(writtenImages, isEmpty);
      expect(sync.lastHash, 'a' * 64);
      expect(sync.currentClip, isNull);
    });

    test('a missing blob is retried later, never skipped', () async {
      final key = testKey();
      await seedV2Image(testImagePng(), key);
      api.getBlobError = ApiException(404, '{"error": "not found"}');
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      expect(writtenImages, isEmpty);
      // The hash is deliberately NOT recorded: the next round retries
      // the fetch instead of skipping the image forever.
      expect(sync.lastHash, isEmpty);
      expect(sync.currentClip?.isImage, isTrue);
    });

    test('restoreImageFromHistory writes the image and pushes it once',
        () async {
      final key = testKey();
      final clip = await seedV2Image(testImagePng(), key);
      final sync = SyncService(
          settingsWithKey(key, lastHash: 'prior-hash'), api: api);
      api.pushedImages.clear();
      writtenImages.clear();
      final err = await sync.restoreImageFromHistory(clip);
      expect(err, isNull);
      expect(writtenImages, hasLength(1));
      expect(img.decodeImage(writtenImages.first)!.width, 120);
      expect(api.pushedImages, hasLength(1));
      expect(sync.currentClip?.hash, clip.hash);
    });

    test('shareImage syncs a shared image', () async {
      final key = testKey();
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.shareImage(testImagePng());
      expect(api.pushedImages, hasLength(1));
      expect(writtenImages, hasLength(1));
      expect(sync.statusMessage, '已同步分享的图片');
    });

    test('garbage bytes on the clipboard are not pushed as an image',
        () async {
      final key = testKey();
      fakeImageBytes = Uint8List.fromList([1, 2, 3, 4]);
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      expect(api.pushedImages, isEmpty);
      expect(api.pushedV2, isEmpty);
    });

    test('refreshHistory decrypts image thumbnails', () async {
      final key = testKey();
      await seedV2Image(testImagePng(), key);
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.refreshHistory();
      expect(sync.history, hasLength(1));
      expect(sync.history.first.isImage, isTrue);
      expect(sync.history.first.thumbnail, isNotNull);
    });

    // ---- Clipboard-image gate (empty/unchanged text must not block
    // the image check; this is why images never synced in real use)

    test('empty text + image pushes the image', () async {
      final key = testKey();
      clipboard.text = '';
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      expect(api.pushedImages, isEmpty);
      // Image-only clipboard, reported as empty text (the common
      // platform behaviour that used to skip the image entirely).
      fakeImageBytes = testImagePng();
      await sync.syncNow();
      expect(api.pushedImages, hasLength(1));
      expect(api.pushedV2, isEmpty);
      // Dedup: same image again is not re-pushed.
      await sync.syncNow();
      expect(api.pushedImages, hasLength(1));
    });

    test('unchanged text + new image pushes the image, no ping-pong',
        () async {
      final key = testKey();
      clipboard.text = 'hello';
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      expect(api.pushedV2, hasLength(1));
      // Browser "copy image": same companion text, new image.
      fakeImageBytes = testImagePng();
      await sync.syncNow();
      expect(api.pushedImages, hasLength(1));
      expect(api.pushedV2, hasLength(1));
      // Neither side looks "changed" again afterwards.
      await sync.syncNow();
      expect(api.pushedImages, hasLength(1));
      expect(api.pushedV2, hasLength(1));
    });

    test('adopt pushes image next to already-synced text', () async {
      final key = testKey();
      clipboard.text = 'hello';
      fakeImageBytes = testImagePng();
      final sync = SyncService(
          settingsWithKey(key,
              lastHash: CryptoVault.fingerprint(key, 'hello')),
          api: api);
      await sync.adoptServerState();
      expect(api.pushedImages, hasLength(1));
      expect(api.pushedV2, isEmpty);
    });

    test('changed text + image pushes text only, image stays seen',
        () async {
      final key = testKey();
      clipboard.text = 'hello';
      fakeImageBytes = testImagePng();
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      expect(api.pushedV2, hasLength(1));
      expect(api.pushedImages, isEmpty);
      // The companion image does not sneak in on the next round.
      await sync.syncNow();
      expect(api.pushedImages, isEmpty);
      expect(api.pushedV2, hasLength(1));
      // Copying a different image (same text) does sync it.
      fakeImageBytes = testImagePng(width: 121);
      await sync.syncNow();
      expect(api.pushedImages, hasLength(1));
    });

    test('empty clipboard pushes nothing and stays quiet', () async {
      final key = testKey();
      clipboard.text = '';
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      await sync.syncNow();
      expect(api.pushedImages, isEmpty);
      expect(api.pushedV2, isEmpty);
      expect(sync.statusMessage, '');
    });

    test('unusable clipboard image explains itself in the status',
        () async {
      final key = testKey();
      clipboard.text = '';
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      fakeImageBytes = Uint8List.fromList([1, 2, 3, 4]);
      await sync.syncNow();
      expect(api.pushedImages, isEmpty);
      expect(sync.statusMessage, contains('格式不支持'));
      // The explanation survives the next round instead of
      // flickering off.
      await sync.syncNow();
      expect(sync.statusMessage, contains('格式不支持'));
    });

    test('poll does not clobber an unsynced local image', () async {
      final key = testKey();
      clipboard.text = '';
      final sync = SyncService(settingsWithKey(key), api: api);
      await sync.adoptServerState();
      // Local image that cannot push right now + newer server text.
      fakeImageBytes = testImagePng();
      api.pushImageError = ApiException(500, 'boom');
      await seedV2('from other device', key);
      await sync.syncNow();
      expect(clipboard.written, isEmpty);
      expect(clipboard.text, '');
      // Once pushes work again the local image syncs.
      api.pushImageError = null;
      await sync.syncNow();
      expect(api.pushedImages, hasLength(1));
    });
  });

  group('Web manual mode (browser clipboard blocked on HTTP)', () {
    SyncService manualSync(SettingsStore s) =>
        SyncService(s, api: api, clipboardAvailable: false);

    test('adopt shows server clip in UI, never touches clipboard',
        () async {
      final key = testKey();
      await seedV2('from phone', key);
      clipboard.text = 'local stuff that must not be pushed or clobbered';
      final sync = manualSync(settingsWithKey(key));
      await sync.adoptServerState();
      expect(sync.currentClip?.text, 'from phone');
      expect(clipboard.written, isEmpty);
      expect(api.pushedV2, hasLength(1)); // only the seed
      expect(sync.statusMessage, contains('HTTPS'));
    });

    test('syncNow pulls inbound but never auto-pushes local text',
        () async {
      final key = testKey();
      final sync = manualSync(settingsWithKey(key));
      await sync.adoptServerState();
      clipboard.text = 'copied in another tab';
      await seedV2('new letter', key);
      await sync.syncNow();
      expect(sync.currentClip?.text, 'new letter');
      expect(clipboard.written, isEmpty);
      // The seed is the only v2 push; local clipboard text stayed put.
      expect(api.pushedV2, hasLength(1));
    });

    test('manualSendText pushes encrypted through the normal path',
        () async {
      final key = testKey();
      final sync = manualSync(settingsWithKey(key));
      await sync.adoptServerState();
      final err = await sync.manualSendText('手动寄的信');
      expect(err, isNull);
      expect(api.pushedTexts, isEmpty);
      expect(api.pushedV2, hasLength(1));
      expect(
          await CryptoVault()
              .decrypt(key, api.pushedV2.first['cipher'] as String),
          '手动寄的信');
      expect(sync.currentClip?.text, '手动寄的信');
      expect(clipboard.written, isEmpty);
    });

    test('manualSendText rejects empty and pairing codes', () async {
      final sync = manualSync(settingsWithKey(testKey()));
      await sync.adoptServerState();
      expect(await sync.manualSendText('  '), contains('粘贴'));
      final code = PairingPayload(
        server: 'http://test',
        token: 'test-token',
        key: CryptoVault.keyToBase64(testKey()),
      ).encode();
      expect(await sync.manualSendText(code), contains('配对码'));
      expect(api.pushedV2, isEmpty);
    });

    test('restore in manual mode pushes and explains manual copy',
        () async {
      final key = testKey();
      final clip = await seedV2('old letter', key);
      final sync = manualSync(settingsWithKey(key));
      await sync.adoptServerState();
      final readable = sync.currentClip!;
      expect(readable.text, 'old letter');
      final err = await sync.restoreFromHistory(readable);
      expect(err, contains('手动复制'));
      expect(clipboard.written, isEmpty);
      expect(clip.hash, readable.hash);
    });

    test('fresh device join exchanges a per-device token', () async {
      final key = testKey();
      await seedV2('paired content', key);
      clipboard.text = '';
      final s = settings()
        ..token = ''
        ..userId = '';
      final sync = SyncService(s, api: api);
      final payload = PairingPayload(
        server: 'http://test',
        token: 'test-token',
        name: 'other',
        key: CryptoVault.keyToBase64(key),
      );
      final err = await sync.joinViaQr(payload, api: api);
      expect(err, isNull);
      // Not the scanned shared token: this device got its own.
      expect(s.token, 'device-token-2');
      expect(s.deviceId, 'dev_2');
      expect(api.issuedDevices, ['test']);
      expect(sync.currentClip?.text, 'paired content');
    });
  });
}
