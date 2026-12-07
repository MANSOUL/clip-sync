import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'clipboard_access.dart';
import 'clipboard_listener.dart';
import 'crypto_vault.dart';
import 'image_clip.dart';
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
  SyncService(this.settings,
      {ClipApi? api,
      ClipboardListener? listener,
      CryptoVault? vault,
      bool? clipboardAvailable})
      : _apiOverride = api,
        _listener = listener ?? ClipboardListener(),
        _vault = vault ?? CryptoVault(),
        _clipboardAvailableOverride = clipboardAvailable {
    _lastHash = settings.lastHash;
    // Seed per-type hashes from the single hash when they were
    // never persisted (upgrade from before per-type tracking; see
    // SettingsStore.load). Seeding the "wrong" type is harmless: a
    // text fingerprint never equals an image fingerprint.
    _lastTextHash =
        settings.lastTextHash.isEmpty ? _lastHash : settings.lastTextHash;
    _lastImageHash =
        settings.lastImageHash.isEmpty ? _lastHash : settings.lastImageHash;
    _masterKey = CryptoVault.keyFromBase64(settings.masterKeyBase64);
  }

  final SettingsStore settings;
  final ClipApi? _apiOverride;
  final ClipboardListener _listener;
  final CryptoVault _vault;
  final bool? _clipboardAvailableOverride;

  /// Web over plain HTTP: the browser blocks the Clipboard API
  /// (insecure context), so nothing may read or write the system
  /// clipboard automatically. Inbound clips still arrive by polling
  /// and show in the UI; outbound goes through [manualSendText].
  /// Flips off by itself once the server is on HTTPS — nothing here
  /// hardcodes the current HTTP deployment.
  bool get manualClipboardMode {
    final override = _clipboardAvailableOverride;
    if (override != null) return !override;
    return kIsWeb && !clipboardApiAvailable();
  }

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

  /// Per-type fingerprints of the last text / image this device
  /// pushed or adopted (persisted in settings). A clipboard can hold
  /// both at once (browser "copy image" adds URL text), so push
  /// decisions compare each type against its own hash — comparing
  /// both against the single [_lastHash] would ping-pong: push text,
  /// image looks changed, push image, text looks changed, forever.
  String _lastTextHash = '';
  String _lastImageHash = '';
  Timer? _localTimer;
  int _tick = 0;
  bool _busy = false;

  /// Phase 5: the clipboard-change notification sets this; the image
  /// check runs immediately on a change, and at most once per 5s on
  /// the timer path — reading full image bytes out of the clipboard
  /// every 500ms would churn CPU/battery while a screenshot sits
  /// there. Manual sync and adopt always check.
  bool _clipboardChanged = false;
  DateTime? _lastImageCheckAt;

  /// Why the clipboard image cannot sync right now (too big, format
  /// unsupported, no key), in plain Chinese for the status card.
  /// Cached between throttled image checks so the message does not
  /// flicker off on the next poll; cleared when the image syncs,
  /// leaves the clipboard, or text takes over. Null = no problem.
  String? _imageProblem;

  /// Changed text just won over a companion image (text-wins rule)
  /// but the image check was throttled, so the image has not been
  /// marked seen yet. The next image check records its fingerprint
  /// without pushing — otherwise it would sync one round later and
  /// "text wins" would only mean "text first". Only applies while
  /// that same text is still on the clipboard and no new copy has
  /// happened since (tracked by [_clipboardSeq]): copying a
  /// different image afterwards syncs normally.
  bool _suppressCompanionImage = false;
  int _clipboardSeq = 0;
  int _suppressImageSeq = -1;

  /// Phase 5: after a failed image fetch (network), wait 10s before
  /// retrying so a failing 5MB download is not retried every poll.
  DateTime? _imageFetchCooldownUntil;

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

  /// Phase 2 E2E master key, in memory only. The canonical copy lives
  /// in flutter_secure_storage (SettingsStore.masterKeyBase64); this
  /// cache is dropped whenever the token changes or the key rotates.
  Uint8List? _masterKey;

  /// True when the server already holds v2 ciphertext but this device
  /// has no key: it must scan a paired device's QR code before it can
  /// read or write anything. Never auto-generate a key in this state —
  /// two keys for one account would split history into mutually
  /// unreadable halves.
  bool _needsKeyPairing = false;
  bool get needsKeyPairing => _needsKeyPairing;

  /// True once this device holds the master key (encryption on).
  bool get encryptionOn => _masterKey != null;

  /// Key id of the current master key ('' when there is none).
  String get kid =>
      _masterKey == null ? '' : CryptoVault.kidOf(_masterKey!);

  /// Dedup fingerprint of local text: HMAC(key, text) when encryption
  /// is on, plain sha256 otherwise. This is what `_lastHash` holds, so
  /// the comparison must use the same function on both sides (B1/B2).
  String _fingerprintOf(String text) => _masterKey == null
      ? hashOf(text)
      : CryptoVault.fingerprint(_masterKey!, text);

  /// A pairing code must never be synced to the server: it carries a
  /// token (+ key) and may only travel by QR or manual paste. The
  /// showing device's own clipboard listener would otherwise push it
  /// up as a clip the moment the user copies the code text.
  static bool _looksLikePairingCode(String text) {
    try {
      PairingPayload.decode(text);
      return true;
    } on PairingError {
      return false;
    }
  }

  static String hashOf(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  /// Plain-language error for the status card. Never surfaces raw
  /// ApiException JSON to the user (B8).
  static String friendlyError(Object e) {
    if (e is ApiException) {
      switch (e.statusCode) {
        case 401:
          return 'token 无效，请检查设置';
        case 409:
          return '服务器已启用加密，请扫码配对获取密钥';
        case 413:
          return '内容太大，无法同步';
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

  void _persistHashes() {
    settings.lastHash = _lastHash;
    settings.lastTextHash = _lastTextHash;
    settings.lastImageHash = _lastImageHash;
    unawaited(settings.saveLastHash());
  }

  /// Record the server's latest hash without claiming the local
  /// clipboard holds it (unreadable clip, clobber protection, …).
  void _setLastHash(String hash) {
    _lastHash = hash;
    _persistHashes();
  }

  /// This device now holds / pushed this text: it is the synced
  /// state for both the server-latest and the text fingerprint.
  void _recordSyncedText(String hash) {
    _lastHash = hash;
    _lastTextHash = hash;
    _persistHashes();
  }

  /// Image twin of [_recordSyncedText].
  void _recordSyncedImage(String hash) {
    _lastHash = hash;
    _lastImageHash = hash;
    _persistHashes();
  }

  void _clearAllHashes() {
    _lastHash = '';
    _lastTextHash = '';
    _lastImageHash = '';
    _persistHashes();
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
      statusMessage = '连不上，稍后会自动再试';
    }
    notifyListeners();
  }

  void _loadKeyFromSettings() {
    if (_masterKey != null) return;
    _masterKey = CryptoVault.keyFromBase64(settings.masterKeyBase64);
  }

  Future<void> _storeKey(Uint8List key) async {
    _masterKey = key;
    settings.masterKeyBase64 = CryptoVault.keyToBase64(key);
    await settings.save();
  }

  Future<void> _dropKey() async {
    _masterKey = null;
    settings.masterKeyBase64 = '';
    await settings.save();
  }

  /// After a (new) key is adopted, the persisted `_lastHash` may be a
  /// fingerprint under the old scheme (plain sha256 from v1, or HMAC
  /// under a rotated-out key this device still holds). If the local
  /// clipboard — or the server's current v1 clip — still holds the last
  /// synced text, re-fingerprint it under the new key. Without this,
  /// adopt would mistake already-synced local text for new content
  /// and push it over the server's newer clip (a B1/B2-class bug).
  /// When neither matches, the local text (if any) is genuinely newer
  /// than the last sync, so pushing it is correct and no translation
  /// is needed.
  Future<void> _translateLastHash(Uint8List newKey,
      {Clip? serverLatest}) async {
    if (_lastHash.isEmpty && _lastTextHash.isEmpty) return;
    // Whichever of _lastHash / _lastTextHash held the old-scheme
    // fingerprint gets the new one. (_lastImageHash needs no
    // translation: images only ever sync under a key, so it is
    // already an HMAC fingerprint or empty.)
    void apply(String oldHash, String newHash) {
      if (_lastHash == oldHash) _lastHash = newHash;
      if (_lastTextHash == oldHash) _lastTextHash = newHash;
      _persistHashes();
    }

    if (serverLatest != null &&
        serverLatest.version != 2 &&
        serverLatest.text.isNotEmpty &&
        (serverLatest.hash == _lastHash ||
            serverLatest.hash == _lastTextHash)) {
      apply(serverLatest.hash,
          CryptoVault.fingerprint(newKey, serverLatest.text));
      return;
    }
    final local = await _readClipboard();
    if (local == null || local.isEmpty) return;
    for (final oldHash in {_lastHash, _lastTextHash}) {
      if (oldHash.isEmpty) continue;
      final matches = hashOf(local) == oldHash ||
          (_masterKey != null &&
              CryptoVault.fingerprint(_masterKey!, local) == oldHash);
      if (matches) {
        apply(oldHash, CryptoVault.fingerprint(newKey, local));
        return;
      }
    }
  }

  /// First-run encryption setup (Phase 2, plan §2.6). Runs before any
  /// push/pull decision in adopt. Returns true when the device may
  /// proceed, false when it must stop (needs pairing, or the server
  /// could not be reached — status already set either way).
  ///
  /// The generate-vs-pair rule is the whole point: a device with no
  /// key generates one ONLY when the server holds no v2 content yet.
  /// If any v2 clip exists, another device already turned encryption
  /// on and this device must scan its QR code instead.
  Future<bool> _ensureEncryption() async {
    _loadKeyFromSettings();
    if (_masterKey != null) return true;
    Clip? latest;
    List<Clip> hist = [];
    try {
      latest = await _api.latest();
      hist = await _api.history(limit: 100);
    } on ApiException catch (e) {
      _recordFailure(e);
      return false;
    } catch (e) {
      _recordFailure(e);
      return false;
    }
    _serverKnown = true;
    final hasV2 =
        (latest?.version == 2) || hist.any((c) => c.version == 2);
    if (hasV2) {
      _needsKeyPairing = true;
      status = SyncStatus.error;
      statusMessage = '这台设备还没有加密密钥，请用已配对的设备打开配对二维码扫码';
      notifyListeners();
      return false;
    }
    final key = await _vault.generateKey();
    await _storeKey(key);
    _needsKeyPairing = false;
    // The persisted hash is still v1 sha256: translate it before any
    // push/pull decision (see _translateLastHash).
    await _translateLastHash(key, serverLatest: latest);
    final v1 = hist
        .where((c) => c.version != 2 && c.text.isNotEmpty)
        .toList();
    if (v1.isNotEmpty) {
      final err = await _migrateHistory(v1);
      if (err != null) {
        // 409 already handled inside _migrateHistory (key dropped,
        // needs-pairing set). Any other failure retries on next launch;
        // new content still syncs as v2 in the mixed window.
        if (_masterKey == null) return false;
        statusMessage = err;
        notifyListeners();
      }
    }
    return true;
  }

  /// Client-side migration: encrypt this user's v1 history locally and
  /// replace it on the server with v2 envelopes (plan §2.6). The server
  /// never touches plaintext. Returns null on success, or a
  /// plain-language error. On 409 (another device migrated first with
  /// a different key) the local key is dropped and the device falls
  /// back to needs-pairing — no partial state is kept.
  Future<String?> _migrateHistory(List<Clip> v1items) async {
    final key = _masterKey;
    if (key == null) return '还没有加密密钥，无法迁移历史';
    final envelopes = <Map<String, dynamic>>[];
    final migrated = <Clip>[];
    for (final c in v1items) {
      if (c.text.length > maxTextChars) continue; // server-side cap
      final cipher = await _vault.encrypt(key, c.text);
      envelopes.add({
        'cipher': cipher,
        'hash': CryptoVault.fingerprint(key, c.text),
        'kid': kid,
        'device': c.device,
        'ts': c.ts,
      });
      migrated.add(c);
    }
    if (envelopes.isEmpty) return null;
    try {
      await _api.migrate(envelopes);
    } on ApiException catch (e) {
      if (e.statusCode == 409) {
        await _dropKey();
        _needsKeyPairing = true;
        status = SyncStatus.error;
        statusMessage = '另一台设备已开启加密，请用它扫码配对，不要自己生成密钥';
        notifyListeners();
        return statusMessage;
      }
      return '历史迁移失败：${friendlyError(e)}，下次启动会重试';
    } catch (_) {
      return '历史迁移失败：网络不通，下次启动会重试';
    }
    // Migrated: local state now tracks the new current (newest first).
    final newest = envelopes.first;
    _recordSyncedText(newest['hash'] as String);
    currentClip = Clip(
      id: '',
      hash: newest['hash'] as String,
      text: migrated.first.text,
      device: newest['device'] as String,
      ts: newest['ts'] as String,
      changed: true,
      cipher: newest['cipher'] as String,
      kid: newest['kid'] as String,
      version: 2,
    );
    return null;
  }

  /// Rotate the master key (plan §2.5). Other devices see an unknown
  /// kid on their next pull and are prompted to re-pair. Old ciphertext
  /// stays on the server but nobody can read it; it is deleted by
  /// Phase 3's clear-history endpoint. Returns null on success.
  Future<String?> rotateKey() async {
    if (!settings.isConfigured) return '请先配置服务器地址和 token';
    try {
      final key = await _vault.generateKey();
      await _storeKey(key);
      _needsKeyPairing = false;
      // Fingerprints under the old key are meaningless now.
      _clearAllHashes();
      _imageProblem = null;
      _suppressCompanionImage = false;
      currentClip = null;
      history = [];
      _serverKnown = false;
      status = SyncStatus.idle;
      statusMessage = '加密密钥已重置，其他设备需要重新扫码配对';
      notifyListeners();
      final ok = await adoptServerState();
      if (ok) {
        // Adopt may have overwritten the message while reading the
        // old-kid clip (this device holds the new key; it does not
        // need to re-pair). The rotation message is the right one here.
        status = SyncStatus.ok;
        statusMessage = '加密密钥已重置，其他设备需要重新扫码配对';
        notifyListeners();
      }
      return null;
    } catch (_) {
      return '重置密钥失败，请稍后重试';
    }
  }

  /// Phase 3: this account's devices (GET /devices). Returns null on
  /// failure (statusMessage carries the reason); never throws.
  Future<List<DeviceInfo>?> loadDevices() async {
    if (!settings.isConfigured) return null;
    try {
      return await _api.getDevices();
    } on ApiException catch (e) {
      if (e.statusCode == 404) {
        statusMessage = '服务器太旧，看不到设备列表，请先升级服务器';
      } else {
        statusMessage = friendlyError(e);
      }
      notifyListeners();
      return null;
    } catch (_) {
      statusMessage = '网络不通，请检查网络或服务器地址';
      notifyListeners();
      return null;
    }
  }

  /// Phase 3: revoke another device's token. Returns null on success,
  /// or a plain-language error. The current device cannot be revoked
  /// (server 400) — the UI filters it out, this is the backstop.
  Future<String?> revokeDevice(String deviceId) async {
    if (!settings.isConfigured) return '请先配置服务器地址和 token';
    try {
      await _api.revokeDevice(deviceId);
      return null;
    } on ApiException catch (e) {
      if (e.statusCode == 400) return '不能吊销本机，请在那台设备上注销';
      if (e.statusCode == 404) return '这台设备已经不在列表里了';
      return '吊销失败：${friendlyError(e)}';
    } catch (_) {
      return '网络不通，请检查网络或服务器地址';
    }
  }

  /// Phase 3: rotate this device's token. The new token is written to
  /// the keychain before anything else touches the network, so a crash
  /// mid-rotation cannot strand the device on the dead token. Other
  /// devices are unaffected. Returns null on success.
  Future<String?> rotateToken() async {
    if (!settings.isConfigured) return '请先配置服务器地址和 token';
    // Let an in-flight round finish first: it still carries the old
    // token, and its 401 would otherwise flag this token invalid.
    var waited = 0;
    while (_busy && waited < 20) {
      await Future.delayed(const Duration(milliseconds: 50));
      waited++;
    }
    try {
      final grant = await _api.rotateToken();
      if (grant.token.isEmpty) return '轮换失败：服务器没有返回新 token';
      settings.token = grant.token;
      // The device record survives a rotation (same device id).
      settings.deviceId = grant.deviceId;
      await settings.save();
      _authInvalid = false;
      _consecutiveFailures = 0;
      status = SyncStatus.ok;
      statusMessage = 'Token 已轮换';
      notifyListeners();
      return null;
    } on ApiException catch (e) {
      return '轮换失败：${friendlyError(e)}';
    } catch (_) {
      return '网络不通，请检查网络或服务器地址';
    }
  }

  /// Phase 3: clear the server history + current clip. Returns the
  /// deleted count, or null on failure (statusMessage carries the
  /// reason). Local state is only touched on success.
  ///
  /// No re-push hazard: the local clipboard content (if any) still
  /// matches the per-type hashes after the clear, so the next tick
  /// sees no change and stays quiet — the cleared content is not
  /// pushed back.
  Future<int?> clearHistory() async {
    if (!settings.isConfigured) return null;
    try {
      final deleted = await _api.clearHistory();
      currentClip = null;
      history = [];
      _serverKnown = true; // the server state is now known-empty
      status = SyncStatus.ok;
      statusMessage = '历史已清空（$deleted 条）';
      notifyListeners();
      return deleted;
    } on ApiException catch (e) {
      statusMessage = '清空失败：${friendlyError(e)}';
      notifyListeners();
      return null;
    } catch (_) {
      statusMessage = '网络不通，请检查网络或服务器地址';
      notifyListeners();
      return null;
    }
  }

  /// Phase 3: delete the whole account. [name] must be the registered
  /// nickname (or the user id when none was set). Returns null on
  /// success, or a plain-language error; on failure NOTHING local is
  /// touched (fail closed). On success every trace of this account is
  /// wiped locally too — token, key, identity, paired devices,
  /// history, clipboard fingerprint — and the app returns to the
  /// unconfigured state.
  Future<String?> deleteAccount(String name) async {
    if (!settings.isConfigured) return '请先配置服务器地址和 token';
    try {
      await _api.deleteAccount(name);
    } on ApiException catch (e) {
      if (e.statusCode == 400) return '昵称不对：请输入注册时用的昵称';
      return '注销失败：${friendlyError(e)}';
    } catch (_) {
      return '网络不通，请检查网络或服务器地址';
    }
    // Server confirmed the deletion: now wipe local state. The token
    // and key are dropped from the keychain by resetForTokenChange +
    // the saves below; identity and paired devices from prefs.
    await resetForTokenChange();
    settings.token = '';
    settings.deviceId = '';
    settings.userId = '';
    settings.userName = '';
    settings.masterKeyBase64 = '';
    settings.pairedDevices = [];
    await settings.save();
    await settings.savePairedDevices();
    status = SyncStatus.unconfigured;
    statusMessage = '账号已注销';
    notifyListeners();
    return null;
  }

  /// Decrypt a v2 server clip into a plaintext clip. Returns null when
  /// this device cannot read it (no key / rotated key / corrupt):
  /// the caller records the server hash and leaves the clipboard
  /// alone. Never throws, never returns partial plaintext.
  ///
  /// Image clips (Phase 5) go through [_readableImageClip]: only the
  /// thumbnail is decrypted here — the full image is fetched lazily
  /// with [_fetchImageBytes] when it actually needs to land on the
  /// clipboard or on screen.
  Future<Clip?> _readableClip(Clip clip) async {
    if (clip.isImage) return _readableImageClip(clip);
    if (clip.version != 2) return clip;
    final key = _masterKey;
    if (key == null) {
      _needsKeyPairing = true;
      statusMessage = '这台设备还没有加密密钥，请用已配对的设备打开配对二维码扫码';
      notifyListeners();
      return null;
    }
    if (clip.kid.isNotEmpty && clip.kid != kid) {
      statusMessage = '加密密钥已更换，请重新扫码配对';
      notifyListeners();
      return null;
    }
    try {
      final text = await _vault.decrypt(key, clip.cipher);
      return Clip(
        id: clip.id,
        hash: clip.hash,
        text: text,
        device: clip.device,
        ts: clip.ts,
        changed: clip.changed,
        cipher: clip.cipher,
        kid: clip.kid,
        version: 2,
      );
    } on CryptoError catch (e) {
      statusMessage = e.message;
      notifyListeners();
      return null;
    }
  }

  /// Decrypt an image clip's thumbnail for display (Phase 5). Returns
  /// null when this device cannot read it (no key / rotated key /
  /// corrupt thumb): the caller records the server hash and leaves
  /// the clipboard alone. A missing thumb ('') is not an error — the
  /// entry displays as a placeholder until the full image is fetched.
  Future<Clip?> _readableImageClip(Clip clip) async {
    final key = _masterKey;
    if (key == null) {
      _needsKeyPairing = true;
      statusMessage = '这台设备还没有加密密钥，请用已配对的设备打开配对二维码扫码';
      notifyListeners();
      return null;
    }
    if (clip.kid.isNotEmpty && clip.kid != kid) {
      statusMessage = '加密密钥已更换，请重新扫码配对';
      notifyListeners();
      return null;
    }
    if (clip.thumb.isEmpty) return clip;
    try {
      final thumbBytes = await _vault.decryptBytes(key, clip.thumb);
      return clip.copyWith(thumbnail: thumbBytes);
    } on CryptoError catch (e) {
      statusMessage = e.message;
      notifyListeners();
      return null;
    }
  }

  /// Fetch one image's full bytes (Phase 5, for the UI's full-size
  /// viewer). Null on any failure; the UI shows "取回图片失败".
  Future<Uint8List?> fetchImageBytes(Clip clip) => _fetchImageBytes(clip);

  /// Fetch one image's full bytes from the server and decrypt them
  /// (Phase 5). Returns null on any failure (no key / rotated key /
  /// corrupt / network / blob gone): the caller leaves the clipboard
  /// alone and retries on a later round. Never throws.
  Future<Uint8List?> _fetchImageBytes(Clip clip) async {
    final key = _masterKey;
    if (key == null) return null;
    if (clip.kid.isNotEmpty && clip.kid != kid) return null;
    try {
      final blob = await _api.getBlob(clip.hash);
      if (blob.kid.isNotEmpty && blob.kid != kid) return null;
      final bytes = await _vault.decryptBytes(key, blob.cipher);
      if (bytes.length != blob.size) return null;
      return bytes;
    } on CryptoError catch (e) {
      statusMessage = e.message;
      notifyListeners();
      return null;
    } on ApiException catch (e) {
      statusMessage = friendlyError(e);
      notifyListeners();
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Outcome of trying to put a server image on the local clipboard.
  /// `failed` means "try again later" — the caller must NOT record the
  /// server hash, or the image would be skipped forever.
  static const _imageAdoptWrote = 0;
  static const _imageAdoptAlreadyThere = 1;
  static const _imageAdoptFailed = 2;

  /// Write a server image to the local clipboard (Phase 5): fetch the
  /// full bytes, skip when the clipboard already holds this image,
  /// otherwise write it as PNG. Returns one of the _imageAdopt*
  /// codes above. Callers are responsible for clobber protection
  /// (unsynced local content) before calling this.
  Future<int> _adoptImage(Clip clip) async {
    final bytes = await _fetchImageBytes(clip);
    if (bytes == null) return _imageAdoptFailed;
    final local = await _readClipboardImage();
    if (local.image != null &&
        _fingerprintOfBytes(local.image!.bytes) == clip.hash) {
      return _imageAdoptAlreadyThere;
    }
    final png = ImageClip.toPng(bytes);
    if (png == null) return _imageAdoptFailed;
    final ok = await _listener.writeImage(png);
    if (!ok) return _imageAdoptFailed;
    // The clipboard now holds only this image: any companion text
    // is gone, so its fingerprint no longer describes local state.
    _lastTextHash = '';
    _imageProblem = null;
    _suppressCompanionImage = false;
    _persistHashes();
    return _imageAdoptWrote;
  }

  /// Dedup fingerprint of image bytes: HMAC(key, bytes) when
  /// encryption is on, plain sha256 otherwise — the same function
  /// both sides of the comparison must use (B1/B2).
  String _fingerprintOfBytes(Uint8List bytes) => _masterKey == null
      ? sha256.convert(bytes).toString()
      : CryptoVault.fingerprintBytes(_masterKey!, bytes);

  /// Raw clipboard bytes above this are refused without decoding —
  /// a sanity bound so a giant DIB cannot churn the isolate. Normal
  /// screenshots are far below it (a 4K DIB is ~33MB).
  static const int maxRawImageBytes = 64 * 1024 * 1024;

  /// Read an image from the local clipboard and normalize it for sync
  /// (Phase 5). Three outcomes, never conflated:
  /// - `image` non-null: usable, ready to push/compare.
  /// - `problem` non-null: an image IS on the clipboard but cannot
  ///   sync (too big / format unsupported) — the caller surfaces
  ///   this in the status card and must not clobber the clipboard.
  /// - both null: no image on the clipboard.
  /// The native side only hands over raw bytes + a format tag; DIB
  /// (Windows) is converted here, everything else decodes directly.
  Future<({PreparedImage? image, String? problem})>
      _readClipboardImage() async {
    final raw = await _listener.readImage();
    if (raw == null) return (image: null, problem: null);
    if (raw.bytes.length > maxRawImageBytes) {
      return (image: null, problem: '剪贴板里的图片太大了，同步不了');
    }
    Uint8List bytes = raw.bytes;
    if (raw.format == 'dib') {
      final bmp = ImageClip.dibToBmp(bytes);
      if (bmp == null) {
        return (image: null, problem: '剪贴板里的图片格式不支持，同步不了');
      }
      bytes = bmp;
    }
    return ImageClip.prepareDetailed(bytes);
  }

  /// True when the clipboard holds an image that has not synced yet
  /// (or cannot sync): writing server content over it would destroy
  /// unsynced local content (B1). [local] is a fresh
  /// [_readClipboardImage] result.
  bool _hasUnsyncedLocalImage(
      ({PreparedImage? image, String? problem}) local) {
    if (local.problem != null) return true;
    final image = local.image;
    if (image == null) return false;
    return _fingerprintOfBytes(image.bytes) != _lastImageHash;
  }

  /// Whether the clipboard image is due for a check (Phase 5): always
  /// right after a clipboard-change notification or a manual sync,
  /// otherwise at most once per 5s on the timer path.
  bool _imageCheckDue() {
    final now = DateTime.now();
    if (_clipboardChanged) {
      _clipboardChanged = false;
      _lastImageCheckAt = now;
      return true;
    }
    if (_lastImageCheckAt == null ||
        now.difference(_lastImageCheckAt!) >
            const Duration(seconds: 5)) {
      _lastImageCheckAt = now;
      return true;
    }
    return false;
  }

  /// Push a prepared image (Phase 5): encrypt the image bytes and the
  /// thumbnail under the master key and upload both envelopes. Images
  /// never sync without encryption — there is no plaintext image path.
  Future<void> _pushImage(PreparedImage image) async {
    final key = _masterKey;
    if (key == null) return;
    final cipher = await _vault.encryptBytes(key, image.bytes);
    String thumbCipher = '';
    Uint8List? thumbBytes;
    final thumb = ImageClip.thumbnail(image.bytes);
    if (thumb != null) {
      thumbCipher = await _vault.encryptBytes(key, thumb);
      thumbBytes = thumb;
    }
    final clip = await _api.pushImage(
      cipher: cipher,
      hash: CryptoVault.fingerprintBytes(key, image.bytes),
      kid: kid,
      device: settings.deviceName,
      format: image.format,
      width: image.width,
      height: image.height,
      size: image.bytes.length,
      thumb: thumbCipher,
    );
    _recordSyncedImage(clip.hash);
    _imageProblem = null;
    currentClip = clip.copyWith(thumbnail: thumbBytes);
  }

  /// null = no usable text: clipboard empty, holds an image/file, or the
  /// read failed (e.g. Windows clipboard locked by another app).
  /// '' = empty text — which is also what several platforms report
  /// when the clipboard holds ONLY an image, so '' must never be
  /// read as "nothing on the clipboard" (that assumption is why
  /// clipboard images never synced). Callers check for an image
  /// whenever text is null, empty, or unchanged.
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
    // Writing text replaces the whole clipboard: any companion
    // image is gone, so its fingerprint no longer describes local
    // state (re-copying that image later must sync it again).
    _lastImageHash = '';
    _imageProblem = null;
    _suppressCompanionImage = false;
    _persistHashes();
  }

  /// Text just won over a companion clipboard image (text-wins
  /// rule): record the image fingerprint as seen so it does not
  /// sync one round later when the text reads as "unchanged".
  Future<void> _markCompanionImageSeen() async {
    final local = await _readClipboardImage();
    final image = local.image;
    if (image != null) {
      _lastImageHash = _fingerprintOfBytes(image.bytes);
      _persistHashes();
    }
    _imageProblem = null;
    _suppressCompanionImage = false;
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
      // Encryption first: a keyless device either generates a key
      // (fresh account) or stops here for QR pairing (v2 exists).
      if (!await _ensureEncryption()) return false;
      final serverClip = await _api.latest();
      _serverKnown = true;
      _recordSuccess();
      if (manualClipboardMode) {
        // Web/HTTP: never touch the system clipboard. Adopt the
        // server state into the UI only.
        if (serverClip != null) {
          final readable = await _readableClip(serverClip);
          if (readable != null) {
            currentClip = readable;
            if (readable.isImage) {
              _recordSyncedImage(readable.hash);
            } else {
              _recordSyncedText(readable.hash);
            }
          } else {
            _setLastHash(serverClip.hash);
          }
        }
        status = SyncStatus.ok;
        statusMessage = '网页版暂时不能自动读剪贴板（需要 HTTPS），可以手动粘贴发送';
        lastSyncAt = DateTime.now();
        return true;
      }
      final local = await _readClipboard();
      var oversize = false;
      if (local != null &&
          local.isNotEmpty &&
          _fingerprintOf(local) != _lastTextHash) {
        if (local.length > maxTextChars) {
          // Can't sync it (server would 413); keep it in the clipboard
          // and fall through to adopt the server state below.
          oversize = true;
          statusMessage = '这条内容太大了，同步不了';
        } else {
          await _pushText(local);
          await _markCompanionImageSeen();
          status = SyncStatus.ok;
          statusMessage = '';
          lastSyncAt = DateTime.now();
          return true;
        }
      }
      // Text is absent, empty, or unchanged: maybe a screenshot is
      // sitting next to it (or alone — several platforms report an
      // image-only clipboard as empty text). Push a new image;
      // images never sync without encryption.
      ({PreparedImage? image, String? problem}) localImage =
          (image: null, problem: null);
      if (!oversize) {
        localImage = await _readClipboardImage();
        final image = localImage.image;
        if (image != null &&
            _fingerprintOfBytes(image.bytes) != _lastImageHash) {
          if (_masterKey != null) {
            await _pushImage(image);
            status = SyncStatus.ok;
            statusMessage = '';
            lastSyncAt = DateTime.now();
            return true;
          }
          localImage = (
            image: image,
            problem: '图片需要加密密钥才能同步，请先扫码配对'
          );
        }
        _imageProblem = localImage.problem;
      }
      // An unsynced (or unsyncable) local image must not be
      // overwritten by server content (B1).
      final protectLocalImage = _hasUnsyncedLocalImage(localImage);
      if (serverClip != null) {
        final readable = await _readableClip(serverClip);
        if (readable == null) {
          // Cannot read it (no key / rotated / corrupt): record the
          // server state so we don't loop, leave the clipboard alone.
          _setLastHash(serverClip.hash);
          status = SyncStatus.ok;
          lastSyncAt = DateTime.now();
          return true;
        }
        if (readable.isImage) {
          // Never clobber text that is too big to sync (B1/B4):
          // record the server state and leave the clipboard alone.
          // A failed fetch leaves _lastHash alone so the next round
          // retries instead of skipping the image forever.
          final canOverwrite = !oversize &&
              !protectLocalImage &&
              (local == null ||
                  local.isEmpty ||
                  _fingerprintOf(local) == _lastTextHash);
          if (readable.hash != _lastHash) {
            if (canOverwrite) {
              final result = await _adoptImage(readable);
              if (result != _imageAdoptFailed) {
                _recordSyncedImage(readable.hash);
              }
            } else {
              _setLastHash(readable.hash);
            }
          }
          currentClip = readable;
        } else if (readable.text.isNotEmpty) {
          // Write only when we actually hold text — never over an
          // unsynced image, and never over text too big to sync
          // (B1/B4). Empty text with no image is safe to replace.
          if (readable.hash != _lastHash) {
            // local == null with a synced image present is also safe
            // to replace; local == null with nothing identifiable
            // (file copy / failed read) is not.
            if ((local != null || localImage.image != null) &&
                !oversize &&
                !protectLocalImage) {
              await _writeClipboard(readable.text);
              _recordSyncedText(readable.hash);
            } else {
              _setLastHash(readable.hash);
            }
          }
          currentClip = readable;
        }
      }
      status = SyncStatus.ok;
      if (!oversize) statusMessage = _imageProblem ?? '';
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

  /// Returns true when the adopt round completed (including the
  /// needs-pairing stop: the server state was read, there is just
  /// nothing to sync until the user pairs).
  Future<bool> adoptServerState() async {
    if (!settings.isConfigured) {
      status = SyncStatus.unconfigured;
      statusMessage = '小汪还没安家，去设置里带它回家吧';
      notifyListeners();
      return false;
    }
    if (_busy) return false;
    _busy = true;
    try {
      return await _adoptLocked();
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
      statusMessage = '小汪还没安家，去设置里带它回家吧';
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
      _clipboardChanged = true; // manual sync always checks images
      if (!_serverKnown) {
        if (!await _adoptLocked()) return;
      }
      var failed = false;
      var blocked = false;
      try {
        blocked = await _pushIfChanged();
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
        // Blocked = local content cannot sync (oversize text, image
        // problem): keep the explanation instead of clearing it.
        if (!blocked) statusMessage = _imageProblem ?? '';
        lastSyncAt = DateTime.now();
      }
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> _pushText(String text) async {
    if (_looksLikePairingCode(text)) {
      // A pairing code carries a token (+ key): it must never be
      // synced to the server as a clip. Mark it seen so the gate
      // does not retry it every tick (and can still reach a
      // companion image check).
      _lastTextHash = _fingerprintOf(text);
      _persistHashes();
      return;
    }
    final key = _masterKey;
    if (key != null) {
      final cipher = await _vault.encrypt(key, text);
      final clip = await _api.pushV2(
        cipher: cipher,
        hash: CryptoVault.fingerprint(key, text),
        kid: kid,
        device: settings.deviceName,
      );
      _recordSyncedText(clip.hash);
      currentClip = Clip(
        id: clip.id,
        hash: clip.hash,
        text: text,
        device: clip.device,
        ts: clip.ts,
        changed: clip.changed,
        cipher: clip.cipher,
        kid: clip.kid,
        version: 2,
      );
      return;
    }
    try {
      final clip = await _api.push(text, settings.deviceName);
      _recordSyncedText(clip.hash);
      currentClip = clip;
    } on ApiException catch (e) {
      if (e.statusCode == 409) {
        // Server migrated while this device still had no key: stop
        // pushing plaintext and ask for a QR pairing.
        _needsKeyPairing = true;
      }
      rethrow;
    }
  }

  /// Push local content when it changed since the last sync.
  ///
  /// Gate logic (the image half of this is what was broken — images
  /// only synced when the text read returned null, but platforms
  /// commonly report an image-only clipboard as empty text, and a
  /// companion text that had not changed blocked the image check
  /// forever):
  /// - Changed text wins over a companion image; the image is
  ///   marked seen so it does not sync one round later.
  /// - Text absent, empty, or unchanged: check for an image
  ///   (throttled on the timer path, immediate on a clipboard-change
  ///   notification or manual sync).
  /// Returns true when local content cannot sync and [statusMessage]
  /// explains why (the caller must still run the poll — B4 — and
  /// must not clear the message).
  Future<bool> _pushIfChanged() async {
    // Web/HTTP: outbound is explicit (manualSendText), never an
    // automatic clipboard read the browser would block anyway.
    if (manualClipboardMode) return false;
    if (_needsKeyPairing) return false;
    if (!_serverKnown && _lastHash.isEmpty) {
      // Server state unknown and nothing persisted (B2): pushing blind
      // could clobber a newer server clip with stale local content.
      return false;
    }
    final local = await _readClipboard();
    final textPresent = local != null && local.isNotEmpty;
    if (textPresent && _fingerprintOf(local) != _lastTextHash) {
      if (local.length > maxTextChars) {
        statusMessage = '这条内容太大了，同步不了';
        notifyListeners();
        return true;
      }
      await _pushText(local);
      // Text won. Mark a companion image seen — now if the image
      // check is due, otherwise on the next due check.
      if (_imageCheckDue()) {
        await _markCompanionImageSeen();
      } else {
        _suppressCompanionImage = true;
        _suppressImageSeq = _clipboardSeq;
      }
      return false;
    }
    // Text absent, empty, or unchanged: maybe an image. Throttled
    // on the timer path (see _imageCheckDue) so a screenshot sitting
    // on the clipboard does not trigger a full native read every
    // 500ms; a clipboard-change notification always checks.
    if (!_imageCheckDue()) {
      // Keep a known image problem visible between checks.
      if (_imageProblem != null) {
        statusMessage = _imageProblem!;
        return true;
      }
      return false;
    }
    final localImage = await _readClipboardImage();
    final image = localImage.image;
    if (_suppressCompanionImage &&
        textPresent &&
        _suppressImageSeq == _clipboardSeq) {
      // Companion of the text that just won: seen, not synced.
      _suppressCompanionImage = false;
      if (image != null) {
        _lastImageHash = _fingerprintOfBytes(image.bytes);
        _persistHashes();
      }
      _imageProblem = null;
      return false;
    }
    _suppressCompanionImage = false;
    if (localImage.problem != null) {
      _imageProblem = localImage.problem;
      statusMessage = _imageProblem!;
      notifyListeners();
      return true;
    }
    if (image == null) {
      _imageProblem = null;
      return false;
    }
    if (_fingerprintOfBytes(image.bytes) == _lastImageHash) {
      _imageProblem = null;
      return false;
    }
    if (_masterKey == null) {
      _imageProblem = '图片需要加密密钥才能同步，请先扫码配对';
      statusMessage = _imageProblem!;
      notifyListeners();
      return true;
    }
    await _pushImage(image);
    return false;
  }

  Future<void> _poll() async {
    if (!_serverKnown && _lastHash.isEmpty) return;
    final clip = await _api.latest(since: _lastHash);
    _serverKnown = true;
    if (clip == null || !clip.changed) return;
    if (clip.hash == _lastHash) return;
    final readable = await _readableClip(clip);
    if (readable == null) {
      // Cannot read it (no key / rotated / corrupt): record the server
      // state so we don't loop, leave the clipboard alone.
      _setLastHash(clip.hash);
      return;
    }
    if (manualClipboardMode) {
      // Inbound still lands in the UI; only the system-clipboard
      // write is impossible until HTTPS.
      currentClip = readable;
      if (readable.isImage) {
        _recordSyncedImage(readable.hash);
      } else {
        _recordSyncedText(readable.hash);
      }
      statusMessage = '新信到了，点它就能复制';
      return;
    }
    if (readable.isImage) {
      await _pollImage(readable);
      return;
    }
    if (readable.text.isEmpty) return;
    // Never clobber unsynced local content (B1): changed text, text
    // too big to sync, or an unsynced/unsyncable image hiding behind
    // empty-or-unchanged text. Record the server state and leave
    // the clipboard alone; the local content pushes on its own
    // round and becomes the latest.
    final local = await _readClipboard();
    final localTextUnsynced = local != null &&
        local.isNotEmpty &&
        _fingerprintOf(local) != _lastTextHash;
    if (localTextUnsynced ||
        (local != null && local.length > maxTextChars)) {
      _setLastHash(readable.hash);
      currentClip = readable;
      return;
    }
    final localImage = await _readClipboardImage();
    if (_hasUnsyncedLocalImage(localImage)) {
      _imageProblem = localImage.problem;
      if (_imageProblem != null) statusMessage = _imageProblem!;
      _setLastHash(readable.hash);
      currentClip = readable;
      return;
    }
    if (local == null && localImage.image == null) {
      // No text and no image we can identify (a copied file, or a
      // failed read): do not guess, leave the clipboard alone.
      _setLastHash(readable.hash);
      currentClip = readable;
      return;
    }
    try {
      await _writeClipboard(readable.text);
    } catch (_) {
      // Browser refused (HTTPS web without focus/permission): keep
      // the clip in the UI instead of retrying every poll.
      statusMessage = '新信到了，点它就能复制';
    }
    _recordSyncedText(readable.hash);
    currentClip = readable;
  }

  /// Inbound image (Phase 5): the thumbnail is already on [clip]
  /// (decrypted by [_readableClip]); fetch the full bytes and put
  /// them on the clipboard. Never clobbers unsynced local text or
  /// an unsynced local image — in that case the server state is
  /// recorded and the image waits in history for a manual restore.
  /// A failed fetch leaves the hash alone (with a 10s cooldown) so
  /// the next poll retries.
  Future<void> _pollImage(Clip clip) async {
    currentClip = clip;
    if (kIsWeb) {
      // No native image-clipboard channel in the browser; the
      // thumbnail/full view in the UI is the delivery. Record the
      // state so polls don't refetch the blob forever.
      _recordSyncedImage(clip.hash);
      return;
    }
    final local = await _readClipboard();
    if (local != null &&
        local.isNotEmpty &&
        _fingerprintOf(local) != _lastTextHash) {
      _setLastHash(clip.hash);
      return;
    }
    final localImage = await _readClipboardImage();
    final localPrepared = localImage.image;
    final alreadyThere = localPrepared != null &&
        _fingerprintOfBytes(localPrepared.bytes) == clip.hash;
    if (!alreadyThere && _hasUnsyncedLocalImage(localImage)) {
      _imageProblem = localImage.problem;
      if (_imageProblem != null) statusMessage = _imageProblem!;
      _setLastHash(clip.hash);
      return;
    }
    if (_imageFetchCooldownUntil != null &&
        DateTime.now().isBefore(_imageFetchCooldownUntil!)) {
      return;
    }
    final result = await _adoptImage(clip);
    if (result == _imageAdoptWrote ||
        result == _imageAdoptAlreadyThere) {
      _recordSyncedImage(clip.hash);
      _imageFetchCooldownUntil = null;
    } else {
      _imageFetchCooldownUntil =
          DateTime.now().add(const Duration(seconds: 10));
    }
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
      var blocked = false;
      try {
        blocked = await _pushIfChanged();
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
          if (!blocked) {
            status = SyncStatus.ok;
            statusMessage = _imageProblem ?? '';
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
    _clipboardChanged = true;
    _clipboardSeq++;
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
      final raw = await _api.history(limit: 20);
      final items = <Clip>[];
      var skipped = 0;
      for (final c in raw) {
        if (c.version == 2) {
          final readable = await _readableClip(c);
          if (readable == null) {
            skipped++;
            continue;
          }
          items.add(readable);
        } else {
          items.add(c);
        }
      }
      history = items;
      if (skipped > 0) {
        statusMessage = '有 $skipped 条历史无法解密（密钥已更换或损坏），请重新扫码配对';
      } else if (statusMessage.startsWith('拉取历史失败')) {
        statusMessage = '';
      }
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
    _clearAllHashes();
    _imageProblem = null;
    _suppressCompanionImage = false;
    // The key belongs to the old account: drop it too, or the new
    // account's clips would be encrypted under the wrong key. The
    // device id belongs to the old token as well.
    settings.deviceId = '';
    await _dropKey();
    _needsKeyPairing = false;
    currentClip = null;
    history = [];
    _serverKnown = false;
    _consecutiveFailures = 0;
    _authInvalid = false;
    _pausedUntil = null;
    _clipboardChanged = false;
    _lastImageCheckAt = null;
    _imageFetchCooldownUntil = null;
    _tick = 0;
    status = SyncStatus.idle;
    statusMessage = '';
    lastSyncAt = null;
    notifyListeners();
  }

  /// Put a history clip back on the clipboard and push it once (B7/I8).
  /// Returns null on success, or a plain-language message to show.
  Future<String?> restoreFromHistory(Clip clip) async {
    if (clip.isImage) return restoreImageFromHistory(clip);
    if (!settings.isConfigured) return '请先配置服务器地址和 token';
    var writeHint = '';
    if (manualClipboardMode) {
      writeHint = '网页版暂时不能直接写剪贴板（需要 HTTPS），请手动复制这段文字';
    } else {
      try {
        await _writeClipboard(clip.text);
      } catch (_) {
        return '写入剪切板失败，剪切板可能被其他程序占用';
      }
    }
    currentClip = clip;
    notifyListeners();
    if (clip.text.length > maxTextChars) {
      statusMessage = '这条内容太大了，同步不了';
      notifyListeners();
      return '已复制到剪切板，但这条内容太大了，同步不了';
    }
    if (!_serverKnown && _lastHash.isEmpty) {
      // State unknown; the next sync round retries the push.
      return writeHint.isEmpty ? null : writeHint;
    }
    if (_looksLikePairingCode(clip.text)) {
      statusMessage = '配对码已复制到剪切板，不会同步到服务器';
      notifyListeners();
      return '已复制到剪切板，配对码不会同步';
    }
    try {
      await _pushText(clip.text);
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
    return writeHint.isEmpty ? null : writeHint;
  }

  /// Put a history image back on the clipboard and push it once
  /// (Phase 5, the image twin of [restoreFromHistory]). The bytes
  /// come from the server blob (already in prepared form), so no
  /// re-compression happens. Returns null on success.
  Future<String?> restoreImageFromHistory(Clip clip) async {
    if (!settings.isConfigured) return '请先配置服务器地址和 token';
    final bytes = await _fetchImageBytes(clip);
    if (bytes == null) return '取回图片失败，请稍后重试';
    final png = ImageClip.toPng(bytes);
    if (png == null) return '图片损坏，无法恢复';
    var writeHint = '';
    if (kIsWeb) {
      // No image-clipboard channel in the browser yet.
      writeHint = '网页版暂时不能把图片写进剪贴板，已同步到其他设备';
    } else {
      final ok = await _listener.writeImage(png);
      if (!ok) return '写入剪切板失败，剪切板可能被其他程序占用';
    }
    // Clipboard now holds only this image (see _adoptImage).
    _lastTextHash = '';
    _suppressCompanionImage = false;
    _persistHashes();
    currentClip = clip;
    notifyListeners();
    if (!_serverKnown && _lastHash.isEmpty) {
      // State unknown; the next sync round retries the push.
      return writeHint.isEmpty ? null : writeHint;
    }
    try {
      await _pushImage(PreparedImage(
        bytes: bytes,
        format: clip.format,
        width: clip.width,
        height: clip.height,
      ));
      status = SyncStatus.ok;
      statusMessage = '已恢复历史图片';
      lastSyncAt = DateTime.now();
    } catch (e) {
      // Clipboard already holds the image; the hash was deliberately
      // NOT updated, so the next tick retries the push.
      _recordFailure(e);
      return '已复制到剪切板，但同步到服务器失败';
    }
    notifyListeners();
    return writeHint.isEmpty ? null : writeHint;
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
      statusMessage = '这条内容太大了，已放到剪切板但同步不了';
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

  /// Manual send (web): the user pasted/typed text into the page
  /// because the browser clipboard is blocked on plain HTTP. Goes
  /// through the normal encrypted push path; never touches the
  /// system clipboard. Returns null on success, else a plain message.
  Future<String?> manualSendText(String text) async {
    if (!settings.isConfigured) return '请先配对或申请加入';
    if (text.trim().isEmpty) return '先粘贴或输入要发送的文字';
    if (text.length > maxTextChars) return '这条内容太大了，同步不了';
    if (_looksLikePairingCode(text)) {
      return '这是配对码，去设置里粘贴加入，不要当普通文字发送';
    }
    try {
      if (!_serverKnown) {
        if (!await adoptServerState()) {
          return statusMessage.isEmpty ? '还没连上服务器，稍后再试' : statusMessage;
        }
      }
      if (_needsKeyPairing) {
        return '这台设备还没有加密密钥，请先用配对码加入';
      }
      await _pushText(text);
      status = SyncStatus.ok;
      statusMessage = '已发送，小汪叼走啦';
      lastSyncAt = DateTime.now();
      notifyListeners();
      return null;
    } catch (e) {
      _recordFailure(e);
      notifyListeners();
      return '发送失败：${friendlyError(e)}';
    }
  }

  /// Image shared in from another app (Android share menu, Phase 5).
  /// It becomes the clipboard content, then syncs like a normal copy.
  Future<void> shareImage(Uint8List bytes) async {
    if (!settings.isConfigured) return;
    final result = ImageClip.prepareDetailed(bytes);
    final prepared = result.image;
    if (prepared == null) {
      statusMessage = result.problem ?? '这张图片无法同步';
      notifyListeners();
      return;
    }
    if (!_serverKnown) {
      await adoptServerState();
    }
    if (_masterKey == null) {
      statusMessage = '还没有加密密钥，请先扫码配对';
      notifyListeners();
      return;
    }
    final png = ImageClip.toPng(prepared.bytes);
    if (png != null) {
      final ok = await _listener.writeImage(png);
      if (!ok) {
        statusMessage = '写入剪切板失败，剪切板可能被其他程序占用';
        notifyListeners();
        return;
      }
      // Clipboard now holds only this image (see _adoptImage).
      _lastTextHash = '';
      _suppressCompanionImage = false;
      _persistHashes();
    }
    try {
      await _pushImage(prepared);
      status = SyncStatus.ok;
      statusMessage = '已同步分享的图片';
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
        return '服务器太旧，不支持扫码配对，请先升级服务器';
      }
      return '验证失败：${friendlyError(e)}';
    } catch (_) {
      return '连不上二维码里的服务器，请检查网络';
    }
    // Phase 3: same account (the normal "another device of mine"
    // flow) — exchange the scanned shared token for this device's own
    // token, so revoking one device later cannot kill the others.
    // Old servers (404) keep the scanned token. A different account
    // keeps the old behaviour: reset first, adopt the scanned token.
    final isSameUser =
        me.userId.isNotEmpty && me.userId == settings.userId;
    var adoptedToken = payload.token;
    var adoptedDeviceId = '';
    // This device already has its own token for this account and it
    // still works (re-scan): keep it — re-issuing would litter the
    // device list with a duplicate row for the same physical device.
    // The check goes through the current token, so a revoked token
    // falls through to the exchange below and rejoins cleanly.
    var keepCurrent = false;
    if (isSameUser &&
        settings.deviceId.isNotEmpty &&
        settings.token.isNotEmpty) {
      try {
        final currentMe = await _api.me();
        keepCurrent = currentMe.userId == me.userId;
      } catch (_) {
        keepCurrent = false;
      }
    }
    if (keepCurrent) {
      adoptedToken = settings.token;
      adoptedDeviceId = settings.deviceId;
    } else {
      // Exchange the scanned shared token for this device's own
      // token (Phase 3) — including a fresh device joining for the
      // first time, so revoking one device later cannot kill the
      // device that showed the code. Old servers (404) keep the
      // scanned token.
      try {
        final grant = await checkApi.issueDeviceToken(
          device: settings.deviceName,
        );
        if (grant.token.isNotEmpty) {
          adoptedToken = grant.token;
          adoptedDeviceId = grant.deviceId;
        }
      } on ApiException catch (e) {
        if (e.statusCode != 404) {
          return '加入失败：${friendlyError(e)}';
        }
        // Old server: fall through with the scanned token.
      } catch (_) {
        return '加入失败：网络不通';
      }
    }
    // Verified: adopt. Reset first (B5) so the previous user's state
    // never leaks into the new account — unless it IS the same
    // account, where the key and the last-synced state stay.
    final oldToken = settings.token;
    final oldUrl = settings.serverUrl;
    final newUrl = SettingsStore.normalizeServerUrl(payload.server);
    // Reset BEFORE adopting the new identity: reset clears the
    // device id and key of the old account, and must not wipe the
    // per-device token just exchanged for this one.
    if (!isSameUser && (payload.token != oldToken || newUrl != oldUrl)) {
      await resetForTokenChange();
    }
    settings.serverUrl = newUrl;
    settings.token = adoptedToken;
    settings.deviceId = adoptedDeviceId;
    settings.userId = me.userId;
    settings.userName = me.name;
    await settings.save();
    // Phase 2 key adoption: the QR may carry the master key. Adopt it
    // only after /me verified — a wrong code must never leave a key
    // behind. A null key means a Phase 1 code (or a device with no key
    // yet); the generate-or-pair rule in adopt then applies.
    // Translate the persisted hash BEFORE storing the new key, while
    // _masterKey is still the previous key (needed for the HMAC_old
    // check). Do NOT clear _lastHash: after translation it still
    // describes the last synced text (for a token change, the reset
    // above already cleared it).
    final newKey = CryptoVault.keyFromBase64(payload.key);
    if (newKey != null) {
      Clip? serverLatest;
      try {
        serverLatest = await checkApi.latest();
      } catch (_) {
        serverLatest = null;
      }
      await _translateLastHash(newKey, serverLatest: serverLatest);
      await _storeKey(newKey);
      _needsKeyPairing = false;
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
      // The reset cleared the device id (it belongs to the old token);
      // this grant's device id is the new one.
      settings.deviceId = grant.deviceId;
      await settings.save();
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
