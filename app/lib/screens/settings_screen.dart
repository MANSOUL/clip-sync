import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../api.dart';
import '../pairing.dart';
import '../settings_store.dart';
import '../sync_service.dart';
import 'privacy_screen.dart';
import 'qr_scan_screen.dart';
import 'qr_show_screen.dart';

/// Server timestamps are ISO strings; show them short, in local time.
String _shortTs(String ts) {
  if (ts.isEmpty) return '';
  final parsed = DateTime.tryParse(ts);
  if (parsed == null) return ts;
  final local = parsed.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.settings, required this.sync});

  final SettingsStore settings;
  final SyncService sync;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _serverCtrl;
  late final TextEditingController _tokenCtrl;
  late final TextEditingController _deviceCtrl;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _pasteCtrl;
  bool _testing = false;
  String? _testResult;
  bool _applying = false;
  String? _applyResult;
  bool _joining = false;
  bool _rotating = false;

  // Phase 3 device management.
  List<DeviceInfo>? _devices;
  bool _loadingDevices = false;
  String? _devicesError;
  String? _revokingId;
  bool _rotatingToken = false;
  bool _clearing = false;
  bool _deleting = false;

  @override
  void initState() {
    super.initState();
    _serverCtrl = TextEditingController(text: widget.settings.serverUrl);
    _tokenCtrl = TextEditingController(text: widget.settings.token);
    _deviceCtrl = TextEditingController(text: widget.settings.deviceName);
    _nameCtrl = TextEditingController(text: widget.settings.userName);
    _pasteCtrl = TextEditingController();
    if (widget.settings.isConfigured) _loadDevices();
  }

  @override
  void dispose() {
    _serverCtrl.dispose();
    _tokenCtrl.dispose();
    _deviceCtrl.dispose();
    _nameCtrl.dispose();
    _pasteCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final oldToken = widget.settings.token;
    final oldUrl = widget.settings.serverUrl;
    widget.settings.serverUrl = _serverCtrl.text.trim();
    widget.settings.token = _tokenCtrl.text.trim();
    widget.settings.deviceName = _deviceCtrl.text.trim();
    await widget.settings.save();
    // Show the normalized URL (I13: a bare host:port gets http://).
    _serverCtrl.text = widget.settings.serverUrl;
    if (widget.settings.token != oldToken ||
        widget.settings.serverUrl != oldUrl) {
      // Token or server changed (B5): drop the previous user's state
      // before adopting, so old clips never show under the new token.
      await widget.sync.resetForTokenChange();
    }
    await widget.sync.adoptServerState();
    // Verify a manually pasted token (B6): /me tells us who it belongs
    // to; a bad token clears the displayed name.
    await widget.sync.verifyIdentity();
    await widget.sync.refreshHistory();
    await _loadDevices();
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已保存')));
      setState(() {}); // refresh the "当前用户" line
    }
  }

  Future<void> _test() async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    await _save();
    final ok = await widget.sync.testConnection();
    setState(() {
      _testing = false;
      _testResult = ok ? '连接成功' : '连接失败：请检查地址和 token';
    });
  }

  Future<void> _apply() async {
    setState(() {
      _applying = true;
      _applyResult = null;
    });
    // 先把服务器地址存下来，申请要发到这个地址。
    widget.settings.serverUrl = _serverCtrl.text.trim();
    widget.settings.deviceName = _deviceCtrl.text.trim();
    await widget.settings.save();
    _serverCtrl.text = widget.settings.serverUrl;
    final err = await widget.sync.requestToken(_nameCtrl.text.trim());
    if (!mounted) return;
    setState(() {
      _applying = false;
      if (err == null) {
        _applyResult = '申请成功，token 已自动填好，开始同步吧';
        _tokenCtrl.text = widget.settings.token;
        _nameCtrl.text = widget.settings.userName;
      } else {
        _applyResult = err;
      }
    });
    if (err == null) await _loadDevices();
  }

  Future<void> _showQr() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) =>
            QrShowScreen(settings: widget.settings, sync: widget.sync),
      ),
    );
  }

  /// Join from a pasted pairing code (no-camera path, e.g. Windows).
  /// The code carries the token (+ key); it is verified before
  /// anything is written, same as the QR scan path.
  Future<void> _pasteJoin() async {
    final raw = _pasteCtrl.text.trim();
    if (raw.isEmpty) return;
    PairingPayload payload;
    try {
      payload = PairingPayload.decode(raw);
    } on PairingError catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(e.message)));
      return;
    }
    setState(() => _joining = true);
    final err = await widget.sync.joinViaQr(payload);
    if (!mounted) return;
    setState(() => _joining = false);
    if (err == null) {
      _tokenCtrl.text = widget.settings.token;
      _serverCtrl.text = widget.settings.serverUrl;
      _nameCtrl.text = widget.settings.userName;
      _pasteCtrl.clear();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('配对码加入成功，开始同步')),
      );
      await _loadDevices();
      setState(() {});
    } else {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(err)));
    }
  }

  /// Rotate the master key, with two confirmations: other devices must
  /// re-pair, and the old encrypted history becomes unreadable.
  Future<void> _rotateKey() async {
    final first = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('重置加密密钥？'),
        content: const Text(
          '重置后会生成一把新密钥。其他设备需要重新扫码配对，'
          '才能继续同步；服务器上旧的加密历史将无法再解密。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('继续'),
          ),
        ],
      ),
    );
    if (first != true || !mounted) return;
    final second = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('最后确认'),
        content: const Text('旧的历史将永久无法解密，确定要重置吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('确认重置'),
          ),
        ],
      ),
    );
    if (second != true || !mounted) return;
    setState(() => _rotating = true);
    final err = await widget.sync.rotateKey();
    if (!mounted) return;
    setState(() => _rotating = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(err ?? '加密密钥已重置，其他设备需要重新扫码配对')),
    );
    setState(() {});
  }

  Future<void> _scanQr() async {
    final joined = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => QrScanScreen(sync: widget.sync),
      ),
    );
    if (joined == true && mounted) {
      _tokenCtrl.text = widget.settings.token;
      _serverCtrl.text = widget.settings.serverUrl;
      _nameCtrl.text = widget.settings.userName;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('扫码加入成功，开始同步')),
      );
      await _loadDevices();
      setState(() {}); // refresh the paired-devices list
    }
  }

  // ---- Phase 3: device management, privacy ----

  Future<void> _loadDevices() async {
    if (!widget.settings.isConfigured) return;
    setState(() {
      _loadingDevices = true;
      _devicesError = null;
    });
    final devices = await widget.sync.loadDevices();
    if (!mounted) return;
    setState(() {
      _loadingDevices = false;
      if (devices == null) {
        _devicesError = widget.sync.statusMessage.isNotEmpty
            ? widget.sync.statusMessage
            : '加载设备列表失败';
      } else {
        _devices = devices;
      }
    });
  }

  Widget _deviceRow(DeviceInfo device) {
    final revoking = _revokingId == device.deviceId;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(device.device + (device.isCurrent ? ' · 本机' : '')),
      subtitle: Text(
        device.lastActive.isNotEmpty
            ? '最近活跃：${_shortTs(device.lastActive)}'
            : '从未活跃',
      ),
      trailing: device.isCurrent
          ? null
          : PopupMenuButton<String>(
              enabled: !revoking,
              onSelected: (value) {
                if (value == 'revoke') {
                  _revokeDevice(device);
                } else if (value == 'lost') {
                  _lostDevice(device);
                }
              },
              itemBuilder: (context) => const [
                PopupMenuItem(value: 'revoke', child: Text('吊销')),
                PopupMenuItem(value: 'lost', child: Text('设备丢失…')),
              ],
            ),
    );
  }

  /// Revoke one device, with two confirmations. The current device
  /// has no menu — the server would 400 it anyway.
  Future<void> _revokeDevice(DeviceInfo device) async {
    final first = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('吊销「${device.device}」？'),
        content: const Text(
          '这台设备将立即无法再同步，之前的内容不受影响。'
          '如果只是暂时不用，之后重新扫码配对即可。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('继续'),
          ),
        ],
      ),
    );
    if (first != true || !mounted) return;
    final second = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('最后确认'),
        content: Text('确定吊销「${device.device}」吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('确认吊销'),
          ),
        ],
      ),
    );
    if (second != true || !mounted) return;
    setState(() => _revokingId = device.deviceId);
    final err = await widget.sync.revokeDevice(device.deviceId);
    if (!mounted) return;
    setState(() => _revokingId = null);
    if (err == null) {
      await _loadDevices();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已吊销「${device.device}」')),
      );
    } else {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(err)));
    }
  }

  /// Lost-device wizard (plan §2.5): revoke the device's token first,
  /// then rotate the master key. Both steps are required — the revoke
  /// cuts the server connection, the rotation makes old ciphertext
  /// unreadable. If the revoke succeeds but the rotation fails, say so
  /// plainly: the dangerous part is done, the key still needs rotating.
  Future<void> _lostDevice(DeviceInfo device) async {
    final first = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('「${device.device}」丢了？'),
        content: const Text(
          '会做两件事：\n'
          '1. 吊销这台设备的登录，它立即无法再同步；\n'
          '2. 轮换加密密钥，旧的加密历史将无法再解密，'
          '其他设备需要重新扫码配对。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('继续'),
          ),
        ],
      ),
    );
    if (first != true || !mounted) return;
    final second = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('最后确认'),
        content: Text('确定按上面两步处理「${device.device}」吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('确认处理'),
          ),
        ],
      ),
    );
    if (second != true || !mounted) return;
    setState(() => _revokingId = device.deviceId);
    final err = await widget.sync.revokeDevice(device.deviceId);
    if (!mounted) return;
    if (err != null) {
      setState(() => _revokingId = null);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(err)));
      return;
    }
    final keyErr = await widget.sync.rotateKey();
    if (!mounted) return;
    setState(() => _revokingId = null);
    await _loadDevices();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          keyErr == null
              ? '已吊销「${device.device}」，加密密钥已轮换'
              : '已吊销「${device.device}」，但密钥轮换失败：$keyErr，'
                  '请稍后在“端到端加密”里手动重置',
        ),
      ),
    );
    setState(() {});
  }

  /// Rotate this device's token (one confirmation: the old token dies
  /// at once, but the renewal is transparent to this device and
  /// other devices are unaffected).
  Future<void> _rotateToken() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('轮换本机 Token？'),
        content: const Text(
          '会生成一个新的 token，旧的立即失效。'
          '本机自动用新 token 继续同步，其他设备不受影响。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('确认轮换'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _rotatingToken = true);
    final err = await widget.sync.rotateToken();
    if (!mounted) return;
    setState(() => _rotatingToken = false);
    if (err == null) {
      _tokenCtrl.text = widget.settings.token;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Token 已轮换')));
    } else {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(err)));
    }
  }

  /// Clear the server history, with two confirmations. The local
  /// clipboard is untouched, and the cleared content is not re-pushed.
  Future<void> _clearHistory() async {
    final first = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空服务器历史？'),
        content: const Text(
          '服务器上的全部历史和当前内容都会被删除，本机剪贴板不受影响。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('继续'),
          ),
        ],
      ),
    );
    if (first != true || !mounted) return;
    final second = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('最后确认'),
        content: const Text('确定清空吗？这个操作不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('确认清空'),
          ),
        ],
      ),
    );
    if (second != true || !mounted) return;
    setState(() => _clearing = true);
    final deleted = await widget.sync.clearHistory();
    if (!mounted) return;
    setState(() => _clearing = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(deleted == null
            ? widget.sync.statusMessage
            : '服务器历史已清空（$deleted 条）'),
      ),
    );
    setState(() {});
  }

  /// Delete the whole account: two confirmations, the second one
  /// requires typing the nickname (or user id when no nickname was
  /// set). The server enforces the match; a mismatch fails closed
  /// and nothing is deleted anywhere.
  Future<void> _deleteAccount() async {
    final first = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('注销账号？'),
        content: const Text(
          '会删除服务器上的全部数据：剪贴板历史、当前内容、所有设备'
          '的登录，以及这个账号本身。本地的 token 和加密密钥也会'
          '一起清除。这个操作不可恢复。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('继续'),
          ),
        ],
      ),
    );
    if (first != true || !mounted) return;
    final expected = widget.settings.userName.isNotEmpty
        ? widget.settings.userName
        : widget.settings.userId;
    final typedCtrl = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              title: const Text('输入昵称确认注销'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(expected.isNotEmpty
                      ? '输入「$expected」确认注销账号：'
                      : '输入你的昵称确认注销账号：'),
                  const SizedBox(height: 12),
                  TextField(
                    controller: typedCtrl,
                    autofocus: true,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (_) => setDialogState(() {}),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: typedCtrl.text.trim().isEmpty
                      ? null
                      : () => Navigator.of(context).pop(true),
                  child: const Text('确认注销'),
                ),
              ],
            );
          },
        );
      },
    );
    final typed = typedCtrl.text.trim();
    typedCtrl.dispose();
    if (confirmed != true || !mounted) return;
    setState(() => _deleting = true);
    final err = await widget.sync.deleteAccount(typed);
    if (!mounted) return;
    setState(() => _deleting = false);
    if (err == null) {
      _tokenCtrl.text = '';
      _nameCtrl.text = '';
      setState(() => _devices = []);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('账号已注销，本地数据已清除')),
      );
    } else {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(err)));
    }
  }

  Future<void> _showPrivacy() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const PrivacyScreen()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final configured = widget.settings.isConfigured;
    // mobile_scanner supports Android / iOS / macOS; Windows keeps the
    // manual pairing path (no camera scenario).
    final canScan = Platform.isAndroid || Platform.isIOS || Platform.isMacOS;
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('扫码配对', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          const Text('新设备扫码加入，不用手打地址和 token。'),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  onPressed: configured ? _showQr : null,
                  child: const Text('显示配对二维码'),
                ),
              ),
              if (canScan) ...[
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton(
                    onPressed: _scanQr,
                    child: const Text('扫码加入'),
                  ),
                ),
              ],
            ],
          ),
          if (!configured) ...[
            const SizedBox(height: 8),
            const Text('先申请或填写 token，才能显示配对二维码。'),
          ],
          const SizedBox(height: 12),
          TextField(
            controller: _pasteCtrl,
            decoration: const InputDecoration(
              labelText: '粘贴配对码',
              hintText: '没有摄像头时，把另一台设备显示的配对码文字粘贴到这里',
              border: OutlineInputBorder(),
            ),
            maxLines: 3,
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton(
              onPressed: _joining ? null : _pasteJoin,
              child: Text(_joining ? '加入中…' : '用配对码加入'),
            ),
          ),
          if (widget.settings.pairedDevices.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text('已配对的设备',
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text('本机：${widget.settings.deviceName}'),
            ...widget.settings.pairedDevices.map(
              (d) => Text('通过扫码加入：${d.name}'),
            ),
          ],
          const SizedBox(height: 24),
          ListenableBuilder(
            listenable: widget.sync,
            builder: (context, _) {
              final sync = widget.sync;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('端到端加密',
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  if (sync.needsKeyPairing) ...[
                    const Text(
                      '这台设备还没有加密密钥，无法读写已加密的内容。'
                      '请用已配对的设备打开“显示配对二维码”，用本机扫码加入。',
                      style: TextStyle(color: Colors.red),
                    ),
                  ] else if (sync.encryptionOn) ...[
                    const Text(
                        '已开启：剪贴板内容在发出前加密，服务器只能看到密文。'),
                    const SizedBox(height: 4),
                    Text('密钥指纹：${sync.kid}'),
                  ] else ...[
                    const Text('尚未开启：下次同步时会自动生成密钥并加密历史。'),
                  ],
                  const SizedBox(height: 8),
                  const Text(
                    '密钥只保存在各台设备上，不会上传到服务器。'
                    '换手机前，先用旧设备扫码带新设备入伙；'
                    '如果所有设备都丢了，历史就再也打不开了。',
                  ),
                  if (sync.encryptionOn) ...[
                    const SizedBox(height: 12),
                    OutlinedButton(
                      onPressed: _rotating ? null : _rotateKey,
                      child: Text(_rotating ? '重置中…' : '重置加密密钥'),
                    ),
                  ],
                ],
              );
            },
          ),
          const SizedBox(height: 24),
          Text('我的设备', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          const Text(
            '同一个账号可以在多台设备上用，每台设备有自己的 token。'
            '丢了设备就先吊销它的 token，再轮换加密密钥。',
          ),
          const SizedBox(height: 8),
          if (!configured) ...[
            const Text('先申请或填写 token，才能看到设备列表。'),
          ] else if (_loadingDevices) ...[
            const Center(child: CircularProgressIndicator()),
          ] else if (_devicesError != null) ...[
            Text(_devicesError!, style: const TextStyle(color: Colors.red)),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: _loadDevices,
              child: const Text('重试'),
            ),
          ] else if (_devices != null) ...[
            ..._devices!.map(_deviceRow),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: _loadDevices,
                    child: const Text('刷新设备列表'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton(
                    onPressed: _rotatingToken ? null : _rotateToken,
                    child: Text(_rotatingToken ? '轮换中…' : '轮换本机 Token'),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 24),
          Text('手动填写（高级设置）',
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          TextField(
            controller: _serverCtrl,
            decoration: const InputDecoration(
              labelText: '服务器地址',
              hintText: 'http://8.148.235.80:8899',
              border: OutlineInputBorder(),
            ),
            keyboardType: TextInputType.url,
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _tokenCtrl,
            decoration: const InputDecoration(
              labelText: 'Token',
              hintText: '已有 token 可直接填写，没有就点下面申请',
              border: OutlineInputBorder(),
            ),
            obscureText: true,
          ),
          if (widget.settings.userName.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('当前用户：${widget.settings.userName}'),
          ],
          const SizedBox(height: 16),
          TextField(
            controller: _deviceCtrl,
            decoration: const InputDecoration(
              labelText: '设备名',
              hintText: 'mac / windows / android / iphone',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 24),
          if (Platform.isMacOS || Platform.isWindows) ...[
            SwitchListTile(
              title: const Text('桌面自动同步'),
              subtitle: const Text('关闭后只在点“立即同步”时同步'),
              value: widget.settings.autoSync,
              onChanged: (v) async {
                widget.settings.autoSync = v;
                await widget.settings.save();
                if (v) {
                  widget.sync.startAutoSync();
                } else {
                  widget.sync.stopAutoSync();
                }
                setState(() {});
              },
            ),
            const SizedBox(height: 8),
          ],
          Text('还没有 token？', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          TextField(
            controller: _nameCtrl,
            decoration: const InputDecoration(
              labelText: '昵称（可选）',
              hintText: '比如：小明',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton(
              onPressed: _applying ? null : _apply,
              child: Text(_applying ? '申请中…' : '申请 token'),
            ),
          ),
          if (_applyResult != null) ...[
            const SizedBox(height: 8),
            Text(_applyResult!),
          ],
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  onPressed: _save,
                  child: const Text('保存'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton(
                  onPressed: _testing ? null : _test,
                  child: Text(_testing ? '测试中…' : '测试连接'),
                ),
              ),
            ],
          ),
          if (_testResult != null) ...[
            const SizedBox(height: 12),
            Text(_testResult!),
          ],
          const SizedBox(height: 24),
          Text('隐私与数据', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          const Text(
            '服务器只存密文，每人最多保留最近 100 条、最长 30 天，'
            '过期自动删除。审计日志只记动作，不记内容。',
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton(
              onPressed: _showPrivacy,
              child: const Text('查看隐私政策'),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton(
              onPressed: configured && !_clearing ? _clearHistory : null,
              child: Text(_clearing ? '清空中…' : '清空服务器历史'),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton(
              onPressed: configured && !_deleting ? _deleteAccount : null,
              child: Text(_deleting ? '注销中…' : '注销账号'),
            ),
          ),
          const SizedBox(height: 24),
          const Text(
            '手机端（安卓 / iPhone）每次打开 app 会自动同步一次，'
            '也可以点“立即同步”。系统不允许 app 在后台读剪切板，'
            '所以手机上没有全自动同步。',
          ),
        ],
      ),
    );
  }
}
