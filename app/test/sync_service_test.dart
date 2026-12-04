import 'package:clip_sync/api.dart';
import 'package:clip_sync/clipboard_listener.dart';
import 'package:clip_sync/settings_store.dart';
import 'package:clip_sync/sync_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// In-memory fake of the server (subset of ../server.py behaviour).
class FakeClipApi extends ClipApi {
  FakeClipApi() : super(baseUrl: 'http://test', token: 'test-token');

  Clip? serverClip;
  List<Clip> serverHistory = [];
  final List<String> pushedTexts = [];
  ApiException? latestError;
  ApiException? pushError;
  MeInfo? meInfo;
  ApiException? meError;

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
    if (meError != null) throw meError!;
    return meInfo ?? const MeInfo(userId: 'u_test', name: '测试');
  }

  @override
  Future<TokenGrant> requestToken({
    required String name,
    required String device,
  }) async {
    return TokenGrant(userId: 'u_new', token: 'new-token', name: name);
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

  setUp(() {
    api = FakeClipApi();
    clipboard = FakeClipboard();
    secureValues.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, clipboard.handle);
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

  test('adopt pushes new local content instead of overwriting it (B1)', () async {
    api.serverClip = serverClip('server old');
    clipboard.text = 'fresh local';
    final sync = SyncService(
        settings(lastHash: SyncService.hashOf('server old')),
        api: api);
    await sync.adoptServerState();
    expect(api.pushedTexts, ['fresh local']);
    expect(clipboard.written, isEmpty);
    expect(sync.lastHash, SyncService.hashOf('fresh local'));
    expect(sync.currentClip?.text, 'fresh local');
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
    expect(sync.lastHash, SyncService.hashOf('synced'));
    expect(api.pushedTexts, isEmpty);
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
    // Once adopt succeeds, the same local text pushes.
    api.latestError = null;
    await sync.syncNow();
    expect(api.pushedTexts, ['local text']);
  });

  test('oversize text is skipped and poll still runs (B4)', () async {
    api.serverClip = serverClip('from server');
    clipboard.text = 'x' * (maxTextChars + 1);
    final sync = SyncService(
        settings(lastHash: SyncService.hashOf('old')),
        api: api);
    await sync.syncNow();
    expect(api.pushedTexts, isEmpty);
    expect(sync.statusMessage, contains('200KB'));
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
    expect(api.pushedTexts, ['old one']);
    expect(sync.currentClip?.text, 'old one');
    expect(sync.lastHash, SyncService.hashOf('old one'));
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
    expect(SyncService.friendlyError(ApiException(413, 'x')),
        '内容超 200KB，无法同步');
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
}
