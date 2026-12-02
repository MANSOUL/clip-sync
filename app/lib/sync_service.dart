import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'settings_store.dart';

enum SyncStatus { idle, syncing, ok, error, unconfigured }

/// Sync engine. Same hash loop-prevention as the script clients
/// (see ../clients/clip-sync.py): push only when the local clipboard hash
/// differs from the last-synced hash; write to the local clipboard only
/// when the server hash differs.
class SyncService extends ChangeNotifier {
  SyncService(this.settings);

  final SettingsStore settings;

  ClipApi get _api => ClipApi(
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

  String get lastHash => _lastHash;

  static String hashOf(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  Future<String> _readClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      return data?.text ?? '';
    } catch (_) {
      return '';
    }
  }

  Future<void> _writeClipboard(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
  }

  /// First contact after start: adopt the server state instead of pushing
  /// a possibly stale local clipboard over it.
  Future<void> adoptServerState() async {
    if (!settings.isConfigured) {
      status = SyncStatus.unconfigured;
      statusMessage = '请先在设置里填写服务器地址和 token';
      notifyListeners();
      return;
    }
    try {
      final clip = await _api.latest();
      if (clip != null && clip.text.isNotEmpty) {
        _lastHash = clip.hash;
        currentClip = clip;
        final local = await _readClipboard();
        if (hashOf(local) != clip.hash) {
          await _writeClipboard(clip.text);
        }
      }
      status = SyncStatus.ok;
      statusMessage = '已连接服务器';
      lastSyncAt = DateTime.now();
    } catch (e) {
      status = SyncStatus.error;
      statusMessage = '连接失败：$e';
    }
    notifyListeners();
  }

  /// One manual round-trip: push local changes, then pull server changes.
  Future<void> syncNow() async {
    if (!settings.isConfigured) {
      status = SyncStatus.unconfigured;
      statusMessage = '请先在设置里填写服务器地址和 token';
      notifyListeners();
      return;
    }
    if (_busy) return;
    _busy = true;
    status = SyncStatus.syncing;
    statusMessage = '同步中…';
    notifyListeners();
    try {
      await _pushIfChanged();
      await _poll();
      status = SyncStatus.ok;
      statusMessage = '已同步';
      lastSyncAt = DateTime.now();
    } catch (e) {
      status = SyncStatus.error;
      statusMessage = '同步失败：$e';
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> _pushIfChanged() async {
    final local = await _readClipboard();
    if (local.isEmpty || hashOf(local) == _lastHash) return;
    final clip = await _api.push(local, settings.deviceName);
    _lastHash = clip.hash;
    currentClip = clip;
  }

  Future<void> _poll() async {
    final clip = await _api.latest(since: _lastHash);
    if (clip == null || !clip.changed) return;
    if (clip.text.isEmpty || clip.hash == _lastHash) return;
    await _writeClipboard(clip.text);
    _lastHash = clip.hash;
    currentClip = clip;
  }

  /// Desktop auto-sync: local check every 0.5s, server poll every ~2s.
  void startAutoSync() {
    if (_localTimer != null) return;
    _localTimer = Timer.periodic(const Duration(milliseconds: 500), (_) async {
      if (!settings.isConfigured || !settings.autoSync || _busy) return;
      _busy = true;
      try {
        await _pushIfChanged();
        _tick++;
        if (_tick >= 4) {
          _tick = 0;
          await _poll();
          lastSyncAt = DateTime.now();
          if (status != SyncStatus.ok) {
            status = SyncStatus.ok;
            statusMessage = '已同步';
          }
          notifyListeners();
        }
      } catch (e) {
        status = SyncStatus.error;
        statusMessage = '同步失败：$e';
        notifyListeners();
      } finally {
        _busy = false;
      }
    });
  }

  void stopAutoSync() {
    _localTimer?.cancel();
    _localTimer = null;
  }

  Timer? _serverTimer;

  /// Mobile foreground polling: ask the server for newer clips every 2s.
  /// Pull-only — it never reads the local clipboard, so Android 12+ does
  /// not show a clipboard-access toast for it.
  void startServerPoll() {
    if (_serverTimer != null) return;
    _serverTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (!settings.isConfigured || _busy) return;
      _busy = true;
      try {
        final before = currentClip?.hash;
        await _poll();
        if (currentClip?.hash != before) {
          lastSyncAt = DateTime.now();
          notifyListeners();
        }
      } catch (e) {
        status = SyncStatus.error;
        statusMessage = '同步失败：$e';
        notifyListeners();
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
    } catch (e) {
      statusMessage = '拉取历史失败：$e';
    }
    notifyListeners();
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
      await adoptServerState();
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
