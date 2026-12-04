import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'clipboard_listener.dart';
import 'pairing.dart';
import 'settings_store.dart';

enum SyncStatus { idle, syncing, ok, error, unconfigured }

/// Server-side text cap (server.py MAX_TEXT). Pushing past it always
/// fails with 413, so the client skips the push instead of retrying.
const int maxTextChars = 200000;

/// Sync engine. Same hash loop-prevention as the script clients
/// (see ../clients/clip-sync.py): push only when the local clipboard hash
/// differs from the last-synced hash; write to the local clipboard only
/// when the server hash differs.
///
/// Two rules the old code got wrong and this version enforces:
/// 1. The last-synced hash is persisted (settings.lastHash). Startup can
///    therefore tell "new local text" from "text I already synced" and
///    must never overwrite fresh local text with the server (B1).
/// 2. Pushing is only safe once the server state is known. After a
///    failed adopt with no persisted hash, pushes are refused until a
///    successful pull establishes it (B2).
class SyncService extends ChangeNotifier {
  SyncService(this.settings, {ClipApi? api, ClipboardListener? listener})
      : _apiOverride = api,
        _listener = listener ?? ClipboardListener() {
    _lastHash = settings.lastHash;
  }

  final SettingsStore settings;
  final ClipApi? _apiOverride;
  final ClipboardListener _listener;

  ClipApi get _api =>
      _apiOverride ??
      ClipApi(
        baseUrl: settings.serverUrl.replaceAll(RegExp(r'/+$'), ''),
        token: settings.token,
      );

  SyncStatus status = SyncStatus.idle;
  String statusMessage = '';
  Clip? currentClip;
  List<Clip> history = [];
  DateTime? lastSyncAt;

  String _lastHash = '';
  Timer? _localTimer;
  int _tick = 0;
  bool _busy = false;

  /// True once a pull has succeeded this session: the server state is
  /// known, so pushing cannot clobber unseen newer content.
  bool _serverKnown = false;

  /// Failure backoff (B8): after 3 consecutive failures the auto timers
  /// pause for a minute; a manual sync still works.
  int _consecutiveFailures = 0;
  DateTime? _pausedUntil;
  bool _authInvalid = false;
  bool _autoSyncWanted = false;

  String get lastHash => _lastHash;
  bool get serverKnown => _serverKnown;
  bool get authInvalid => _authInvalid;
  bool get isPaused =>
      _pausedUntil != null && DateTime.now().isBefore(_pausedUntil!);

  static String hashOf(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  /// Plain-language error for the status card. Never surfaces raw
  /// ApiException JSON to the user (B8).
  static String friendlyError(Object e) {
    if (e is ApiException) {
      switch (e.statusCode) {
        case 401:
          return 'token 无效，请检查设置';
        case 413:
          return '内容超 200KB，无法同步';
        case 429:
          return '请求太频繁，稍后再试';
        case 400:
          return '服务器拒绝了这次同步';
        default:
          return '同步失败，请稍后重试';
      }
    }
    if (e is TimeoutException) return '连接超时，请检查网络或服务器地址';
    final msg = e.toString();
    if (msg.contains('SocketException') ||
        msg.contains('ClientException') ||
        msg.contains('Connection')) {
      return '网络不通，请检查网络或服务器地址';
    }
    return '同步失败，请稍后重试';
  }

  void _setLastHash(String hash) {
    _lastHash = hash;
    settings.lastHash = hash;
    unawaited(settings.saveLastHash());
  }

  void _recordSuccess() {
    _consecutiveFailures = 0;
    _authInvalid = false;
    _pausedUntil = null;
  }

  void _recordFailure(Object e) {
    if (e is ApiException && e.statusCode == 401) {
      _authInvalid = true;
      _consecutiveFailures = 0;
      status = SyncStatus.error;
      statusMessage = 'token 无效，请检查设置';
      notifyListeners();
      return;
    }
    _consecutiveFailures++;
    status = SyncStatus.error;
    statusMessage = friendlyError(e);
    if (_consecutiveFailures >= 3) {
      _consecutiveFailures = 0;
      _pausedUntil = DateTime.now().add(const Duration(minutes: 1));
      statusMessage = '同步多次失败，已暂停自动同步 1 分钟，点“立即同步”可重试';
    }
    notifyListeners();
  }

  /// null = no usable text: clipboard empty, holds an image/file, or the
  /// read failed (e.g. Windows clipboard locked by another app).
  /// '' = genuinely empty text. Callers must skip writes/pushes on null —
  /// never treat a failed or non-text read as empty (B1).
  Future<String?> _readClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (data == null) return null;
      return data.text ?? '';
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeClipboard(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
  }

  /// First contact after start (or after a token change): reconcile local
  /// clipboard with the server. Pull-only for state — it never blindly
  /// overwrites the local clipboard:
  /// - local text newer than the persisted hash (or any text on first
  ///   run) is NEW content: push it (B1).
  /// - local synced/empty/unreadable: pull the server; write to the
  ///   clipboard only when we actually hold text, never over an image.
  /// Returns true when the server state is established.
  Future<bool> _adoptLocked() async {
    try {
      final local = await _readClipboard();
      final serverClip = await _api.latest();
      _serverKnown = true;
      _recordSuccess();
      var oversize = false;
      if (local != null &&
          local.isNotEmpty &&
          (_lastHash.isEmpty || hashOf(local) != _lastHash)) {
        if (local.length > maxTextChars) {
          // Can't sync it (server would 413); keep it in the clipboard
          // and fall through to adopt the server state below.
          oversize = true;
          statusMessage = '内容超 200KB，无法同步';
        } else {
          await _pushText(local);
          status = SyncStatus.ok;
          statusMessage = '';
          lastSyncAt = DateTime.now();
          return true;
        }
      }
      if (serverClip != null && serverClip.text.isNotEmpty) {
        // Write only when we actually hold text — never over an image,
        // and never over text too big to sync (B1/B4).
        if (serverClip.hash != _lastHash && local != null && !oversize) {
          await _writeClipboard(serverClip.text);
        }
        if (serverClip.hash != _lastHash) {
          _setLastHash(serverClip.hash);
        }
        currentClip = serverClip;
      }
      status = SyncStatus.ok;
      if (!oversize) statusMessage = '';
      lastSyncAt = DateTime.now();
      return true;
    } on ApiException catch (e) {
      _recordFailure(e);
      return false;
    } catch (e) {
      _recordFailure(e);
      return false;
    }
  }

  Future<void> adoptServerState() async {
    if (!settings.isConfigured) {
      status = SyncStatus.unconfigured;
      statusMessage = '请先在设置里填写服务器地址和 token';
      notifyListeners();
      return;
    }
    if (_busy) return;
    _busy = true;
    try {
      await _adoptLocked();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// One manual round-trip: push local changes, then pull server changes.
  /// The poll always runs even when the push is skipped or fails (B4).
  Future<void> syncNow() async {
    if (!settings.isConfigured) {
      status = SyncStatus.unconfigured;
      statusMessage = '请先在设置里填写服务器地址和 token';
      notifyListeners();
      return;
    }
    if (_busy) {
      // B9: don't silently swallow a tap while a round is running.
      statusMessage = '同步进行中，请稍等';
      notifyListeners();
      return;
    }
    _busy = true;
    status = SyncStatus.syncing;
    statusMessage = '同步中…';
    notifyListeners();
    try {
      if (!_serverKnown) {
        if (!await _adoptLocked()) return;
      }
      var failed = false;
      var oversize = false;
      try {
        oversize = await _pushIfChanged();
      } catch (e) {
        _recordFailure(e);
        failed = true;
      }
      try {
        await _poll();
      } catch (e) {
        _recordFailure(e);
        failed = true;
      }
      if (!failed) {
        _recordSuccess();
        status = SyncStatus.ok;
        if (!oversize) statusMessage = '';
        lastSyncAt = DateTime.now();
      }
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> _pushText(String text) async {
    final clip = await _api.push(text, settings.deviceName);
    _setLastHash(clip.hash);
    currentClip = clip;
  }

  /// Push local text when it changed since the last sync.
  /// Returns true when the push was skipped because the text is oversize
  /// (the caller must still run the poll — B4).
  Future<bool> _pushIfChanged() async {
    if (!_serverKnown && _lastHash.isEmpty) {
      // Server state unknown and nothing persisted (B2): pushing blind
      // could clobber a newer server clip with stale local text.
      return false;
    }
    final local = await _readClipboard();
    if (local == null || local.isEmpty || hashOf(local) == _lastHash) {
      return false;
    }
    if (local.length > maxTextChars) {
      statusMessage = '内容超 200KB，无法同步';
      notifyListeners();
      return true;
    }
    await _pushText(local);
    return false;
  }

  Future<void> _poll() async {
    if (!_serverKnown && _lastHash.isEmpty) return;
    final clip = await _api.latest(since: _lastHash);
    _serverKnown = true;
    if (clip == null || !clip.changed) return;
    if (clip.text.isEmpty || clip.hash == _lastHash) return;
    // Don't clobber a non-text clipboard (image/file) or text too big
    // to sync: record the server state but leave the clipboard alone.
    final local = await _readClipboard();
    if (local == null || local.length > maxTextChars) {
      _setLastHash(clip.hash);
      currentClip = clip;
      return;
    }
    await _writeClipboard(clip.text);
    _setLastHash(clip.hash);
    currentClip = clip;
  }

  Future<void> _tickOnce() async {
    if (!settings.isConfigured ||
        !settings.autoSync ||
        _busy ||
        _authInvalid ||
        isPaused) {
      return;
    }
    _busy = true;
    try {
      var oversize = false;
      try {
        oversize = await _pushIfChanged();
      } catch (e) {
        _recordFailure(e);
      }
      _tick++;
      if (_tick >= 4) {
        _tick = 0;
        try {
          await _poll();
          _recordSuccess();
          lastSyncAt = DateTime.now();
          if (!oversize) {
            status = SyncStatus.ok;
            statusMessage = '';
          }
        } catch (e) {
          _recordFailure(e);
        }
      }
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  void _onClipboardChanged() {
    unawaited(_tickOnce());
  }

  void _startPollTimer() {
    if (_localTimer != null || !_autoSyncWanted) return;
    _localTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      unawaited(_tickOnce());
    });
  }

  Timer? _inboundTimer;

  /// Inbound-only poll (used with native notifications): other devices'
  /// clips still arrive every 2s even when the local clipboard never
  /// changes, so the desktop never depends on copy events to pull.
  Future<void> _pollOnce() async {
    if (!settings.isConfigured || _busy || _authInvalid || isPaused) return;
    _busy = true;
    try {
      final before = currentClip?.hash;
      await _poll();
      _recordSuccess();
      if (currentClip?.hash != before) {
        lastSyncAt = DateTime.now();
        status = SyncStatus.ok;
        statusMessage = '';
        notifyListeners();
      }
    } catch (e) {
      _recordFailure(e);
    } finally {
      _busy = false;
    }
  }

  void _startInboundPollTimer() {
    if (_inboundTimer != null || !_autoSyncWanted) return;
    _inboundTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(_pollOnce());
    });
  }

  /// Desktop auto-sync: native change notifications when the runner
  /// supports them (I10), 500ms polling as fallback. No-op on mobile.
  void startAutoSync() {
    if (_localTimer != null ||
        _inboundTimer != null ||
        _listener.isListening ||
        _autoSyncWanted) {
      return;
    }
    _autoSyncWanted = true;
    _listener.start(_onClipboardChanged).then((ok) {
      if (!_autoSyncWanted) return;
      if (ok) {
        _startInboundPollTimer();
      } else {
        _startPollTimer();
      }
    });
  }

  void stopAutoSync() {
    _autoSyncWanted = false;
    _localTimer?.cancel();
    _localTimer = null;
    _inboundTimer?.cancel();
    _inboundTimer = null;
    unawaited(_listener.stop());
  }

  Timer? _serverTimer;

  /// Mobile foreground polling: ask the server for newer clips every 2s.
  /// Pull-only — it never reads the local clipboard, so Android 12+ does
  /// not show a clipboard-access toast for it.
  void startServerPoll() {
    if (_serverTimer != null) return;
    _serverTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (!settings.isConfigured || _busy || _authInvalid || isPaused) {
        return;
      }
      _busy = true;
      try {
        final before = currentClip?.hash;
        await _poll();
        _recordSuccess();
        if (currentClip?.hash != before) {
          lastSyncAt = DateTime.now();
          notifyListeners();
        }
      } catch (e) {
        _recordFailure(e);
      } finally {
        _busy = false;
      }
    });
  }

  void stopServerPoll() {
    _serverTimer?.cancel();
    _serverTimer = null;
  }

  Future<void> refreshHistory() async {
    if (!settings.isConfigured) return;
    try {
      history = await _api.history(limit: 20);
      if (statusMessage.startsWith('拉取历史失败')) statusMessage = '';
    } catch (e) {
      statusMessage = '拉取历史失败：${friendlyError(e)}';
    }
    notifyListeners();
  }

  /// Drop everything tied to the previous token/user (B5): the next
  /// adopt starts from a clean slate, so the old user's clips never
  /// show under the new token. Timers keep running — they no-op until
  /// adopt re-establishes the server state.
  Future<void> resetForTokenChange() async {
    // Wait briefly for an in-flight round to finish so it can't push
    // stale local text under the new token.
    var waited = 0;
    while (_busy && waited < 20) {
      await Future.delayed(const Duration(milliseconds: 50));
      waited++;
    }
    _lastHash = '';
    settings.lastHash = '';
    await settings.saveLastHash();
    currentClip = null;
    history = [];
    _serverKnown = false;
    _consecutiveFailures = 0;
    _authInvalid = false;
    _pausedUntil = null;
    _tick = 0;
    status = SyncStatus.idle;
    statusMessage = '';
    lastSyncAt = null;
    notifyListeners();
  }

  /// Put a history clip back on the clipboard and push it once (B7/I8).
  /// Returns null on success, or a plain-language message to show.
  Future<String?> restoreFromHistory(Clip clip) async {
    if (!settings.isConfigured) return '请先配置服务器地址和 token';
    try {
      await _writeClipboard(clip.text);
    } catch (_) {
      return '写入剪切板失败，剪切板可能被其他程序占用';
    }
    currentClip = clip;
    notifyListeners();
    if (clip.text.length > maxTextChars) {
      statusMessage = '内容超 200KB，无法同步';
      notifyListeners();
      return '已复制到剪切板，但内容超 200KB，无法同步';
    }
    if (!_serverKnown && _lastHash.isEmpty) {
      // State unknown; the next sync round retries the push.
      return null;
    }
    try {
      final pushed = await _api.push(clip.text, settings.deviceName);
      _setLastHash(pushed.hash);
      currentClip = pushed;
      status = SyncStatus.ok;
      statusMessage = '已恢复历史内容';
      lastSyncAt = DateTime.now();
    } catch (e) {
      // Clipboard already holds the text; the hash was deliberately NOT
      // updated, so the next tick retries the push.
      _recordFailure(e);
      return '已复制到剪切板，但同步到服务器失败';
    }
    notifyListeners();
    return null;
  }

  /// Text shared in from another app (Android share / process-text).
  /// It becomes the clipboard content, then syncs like a normal copy.
  Future<void> shareText(String text) async {
    if (!settings.isConfigured || text.isEmpty) return;
    try {
      await _writeClipboard(text);
    } catch (_) {
      statusMessage = '写入剪切板失败，剪切板可能被其他程序占用';
      notifyListeners();
      return;
    }
    if (text.length > maxTextChars) {
      statusMessage = '内容超 200KB，已放到剪切板但无法同步';
      notifyListeners();
      return;
    }
    if (!_serverKnown) {
      await adoptServerState();
    }
    try {
      await _pushIfChanged();
      status = SyncStatus.ok;
      statusMessage = '已同步分享的内容';
      lastSyncAt = DateTime.now();
    } catch (e) {
      _recordFailure(e);
    }
    notifyListeners();
  }

  /// Verify the stored token against GET /me and refresh the displayed
  /// identity (B6). Returns true when the token is valid. On 401 the
  /// stored identity is cleared; on 404 (server too old for /me) or
  /// network errors it is left alone.
  Future<bool> verifyIdentity() async {
    if (!settings.isConfigured) return false;
    try {
      final me = await _api.me();
      settings.userId = me.userId;
      settings.userName = me.name;
      await settings.save();
      return true;
    } on ApiException catch (e) {
      if (e.statusCode == 401) {
        settings.userId = '';
        settings.userName = '';
        await settings.save();
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Join from a scanned QR pairing code (Phase 1).
  ///
  /// Verify FIRST: GET /me against the scanned server + token. Nothing
  /// is written until the server confirms who the token belongs to, so
  /// a wrong, expired, or someone else's code can never leave partial
  /// state behind — the caller keeps whatever it had.
  /// Returns null on success, or a plain-language error message.
  Future<String?> joinViaQr(PairingPayload payload, {ClipApi? api}) async {
    final checkApi = api ??
        ClipApi(
          baseUrl: payload.server.replaceAll(RegExp(r'/+$'), ''),
          token: payload.token,
        );
    MeInfo me;
    try {
      me = await checkApi.me();
    } on ApiException catch (e) {
      if (e.statusCode == 401) {
        return '这个二维码的 token 无效，可能已过期或属于别人';
      }
      if (e.statusCode == 404) {
        return '服务器太旧，不支持扫码配对，请先升级服务端';
      }
      return '验证失败：${friendlyError(e)}';
    } catch (_) {
      return '连不上二维码里的服务器，请检查网络';
    }
    // Verified: adopt. Reset first (B5) so the previous user's state
    // never leaks into the new account.
    final oldToken = settings.token;
    final oldUrl = settings.serverUrl;
    settings.serverUrl = SettingsStore.normalizeServerUrl(payload.server);
    settings.token = payload.token;
    settings.userId = me.userId;
    settings.userName = me.name;
    await settings.save();
    if (payload.token != oldToken || settings.serverUrl != oldUrl) {
      await resetForTokenChange();
    }
    if (payload.name.isNotEmpty) {
      await settings.addPairedDevice(payload.name);
    }
    await adoptServerState();
    await refreshHistory();
    return null;
  }

  /// Ask the server for a fresh token and adopt it.
  /// Returns null on success, or a plain-language error message.
  Future<String?> requestToken(String name) async {
    try {
      final grant = await _api.requestToken(
        name: name,
        device: settings.deviceName,
      );
      if (grant.token.isEmpty) return '申请失败：服务器没有返回 token';
      settings.token = grant.token;
      settings.userId = grant.userId;
      settings.userName = grant.name;
      await settings.save();
      await resetForTokenChange();
      await adoptServerState();
      await refreshHistory();
      return null;
    } on ApiException catch (e) {
      if (e.statusCode == 429) {
        if (e.message.contains('server full')) {
          return '服务器名额已满，请联系管理员';
        }
        return '申请太频繁，稍后再试';
      }
      return '申请失败：服务器返回了 ${e.statusCode}';
    } catch (_) {
      return '网络不通，请检查网络或服务器地址';
    }
  }

  Future<bool> testConnection() async {
    if (!settings.isConfigured) return false;
    try {
      final ok = await _api.health();
      if (!ok) return false;
      await _api.latest();
      await verifyIdentity();
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {
    stopAutoSync();
    stopServerPoll();
    super.dispose();
  }
}
