import 'package:material_ui/material_ui.dart';

import '../puppy_ui.dart';
import '../settings_store.dart';
import '../sync_service.dart';

/// 诊断（UI 改版，方向 1）。
///
/// 服务器地址、token、设备名、连接测试都收在这里——平时用不到，
/// 出问题才来。用户本人经常要调自己的服务器，所以入口放在设置
/// 总页底部，常驻可达。同步引擎、API 一律不动。
class DiagnosticsScreen extends StatefulWidget {
  const DiagnosticsScreen({
    super.key,
    required this.settings,
    required this.sync,
  });

  final SettingsStore settings;
  final SyncService sync;

  @override
  State<DiagnosticsScreen> createState() => _DiagnosticsScreenState();
}

class _DiagnosticsScreenState extends State<DiagnosticsScreen> {
  late final TextEditingController _serverCtrl;
  late final TextEditingController _tokenCtrl;
  late final TextEditingController _deviceCtrl;
  bool _testing = false;
  String? _testResult;

  @override
  void initState() {
    super.initState();
    _serverCtrl = TextEditingController(text: widget.settings.serverUrl);
    _tokenCtrl = TextEditingController(text: widget.settings.token);
    _deviceCtrl = TextEditingController(text: widget.settings.deviceName);
  }

  @override
  void dispose() {
    _serverCtrl.dispose();
    _tokenCtrl.dispose();
    _deviceCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final oldToken = widget.settings.token;
    final oldUrl = widget.settings.serverUrl;
    widget.settings.serverUrl = _serverCtrl.text.trim();
    widget.settings.token = _tokenCtrl.text.trim();
    widget.settings.deviceName = _deviceCtrl.text.trim();
    await widget.settings.save();
    // 显示归一化后的地址（裸 host:port 会补上 http://）。
    _serverCtrl.text = widget.settings.serverUrl;
    if (widget.settings.token != oldToken ||
        widget.settings.serverUrl != oldUrl) {
      // 登录或服务器换了：先丢掉旧账号的状态再同步，
      // 旧内容不会跑到新账号下面。
      await widget.sync.resetForTokenChange();
    }
    await widget.sync.adoptServerState();
    // 校验手填的登录：/me 会告诉我们它属于谁，登录无效就清空名字。
    await widget.sync.verifyIdentity();
    await widget.sync.refreshHistory();
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已保存')));
      setState(() {}); // 刷新“当前用户”那行
    }
  }

  Future<void> _test() async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    await _save();
    final ok = await widget.sync.testConnection();
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = ok ? '连接成功' : '连接失败：请检查地址和登录';
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('诊断')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            '这里是排障用的。平时用不到，出问题才来。',
            style: TextStyle(color: PuppyColors.muted),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _serverCtrl,
            decoration: const InputDecoration(
              labelText: '服务器地址',
              border: OutlineInputBorder(),
            ),
            keyboardType: TextInputType.url,
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _tokenCtrl,
            decoration: const InputDecoration(
              labelText: '登录',
              hintText: '已有登录可直接填写',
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
              hintText: '比如：家里的 Mac',
              border: OutlineInputBorder(),
            ),
          ),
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
          if (widget.settings.pairedDevices.isNotEmpty) ...[
            const SizedBox(height: 24),
            Text('从这些设备加入过',
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              '本机：${friendlyDeviceName(widget.settings.deviceName)}',
            ),
            ...widget.settings.pairedDevices.map(
              (d) => Text(
                '通过扫码加入：${friendlyDeviceName(d.name)} · ${formatClipTs(d.pairedAt.toIso8601String())}',
              ),
            ),
          ],
        ],
      ),
    );
  }
}
