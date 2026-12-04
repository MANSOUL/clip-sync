import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../settings_store.dart';
import '../sync_service.dart';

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
  bool _testing = false;
  String? _testResult;
  bool _applying = false;
  String? _applyResult;

  @override
  void initState() {
    super.initState();
    _serverCtrl = TextEditingController(text: widget.settings.serverUrl);
    _tokenCtrl = TextEditingController(text: widget.settings.token);
    _deviceCtrl = TextEditingController(text: widget.settings.deviceName);
    _nameCtrl = TextEditingController(text: widget.settings.userName);
  }

  @override
  void dispose() {
    _serverCtrl.dispose();
    _tokenCtrl.dispose();
    _deviceCtrl.dispose();
    _nameCtrl.dispose();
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
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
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
