import 'package:material_ui/material_ui.dart';

import '../api.dart';
import '../puppy_ui.dart';
import '../settings_store.dart';
import '../sync_service.dart';

/// 我的设备（小狗邮差改版）：“小汪认识的地址”。
///
/// 设备用友好名字显示，每台是一个信箱地址；“吊销 token”改叫
/// “让小汪忘掉它”，“轮换 Token”改叫“换个新登录”。破坏性操作
/// 一次确认说清后果，不再双重确认。同步引擎、API 一律不动。
class DevicesScreen extends StatefulWidget {
  const DevicesScreen({super.key, required this.settings, required this.sync});

  final SettingsStore settings;
  final SyncService sync;

  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> {
  List<DeviceInfo>? _devices;
  bool _loading = false;
  String? _error;
  String? _busyId;
  bool _rotatingLogin = false;

  @override
  void initState() {
    super.initState();
    if (widget.settings.isConfigured) _loadDevices();
  }

  Future<void> _loadDevices() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final devices = await widget.sync.loadDevices();
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (devices == null) {
        _error = widget.sync.statusMessage.isNotEmpty
            ? widget.sync.statusMessage
            : '加载设备列表失败';
      } else {
        _devices = devices;
      }
    });
  }

  String _deviceTitle(DeviceInfo device) {
    final name = displayDeviceName(device.device, widget.settings.deviceName);
    return device.isCurrent ? '$name · 本机' : name;
  }

  IconData _deviceIcon(DeviceInfo device) {
    final raw = device.device.toLowerCase();
    if (raw.contains('iphone') || raw.contains('android') || raw.contains('手机')) {
      return Icons.smartphone;
    }
    return Icons.computer;
  }

  /// 让小汪忘掉这台设备：一次确认。被忘掉的设备立即无法再同步，
  /// 之前的内容不受影响；之后重新扫码就能再回来。
  Future<void> _forgetDevice(DeviceInfo device) async {
    final ok = await confirmOnce(
      context,
      title: '让小汪忘掉「${_deviceTitle(device)}」？',
      content: '这台设备将立即无法再同步，之前的内容不受影响。'
          '如果只是暂时不用，之后重新扫码配对即可。',
      confirmLabel: '忘掉它',
      isDestructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _busyId = device.deviceId);
    final err = await widget.sync.revokeDevice(device.deviceId);
    if (!mounted) return;
    setState(() => _busyId = null);
    if (err == null) {
      await _loadDevices();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('小汪已经忘掉了「${_deviceTitle(device)}」')),
      );
    } else {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(err)));
    }
  }

  /// 设备丢了：先忘掉它，再换个新暗号。两步都要做——忘掉是断开
  /// 连接，换暗号是让旧的加密历史打不开。一次确认说清两步。
  /// 如果忘掉成功但换暗号失败，如实告诉用户：危险的部分已做完，
  /// 暗号还得去“安全与暗号”里手动换。
  Future<void> _lostDevice(DeviceInfo device) async {
    final ok = await confirmOnce(
      context,
      title: '「${_deviceTitle(device)}」丢了？',
      content: '会做两件事：\n'
          '1. 让小汪忘掉这台设备，它立即无法再同步；\n'
          '2. 换个新暗号，旧的加密历史将无法再打开，'
          '其他设备需要重新扫码配对。',
      confirmLabel: '按这两步处理',
      isDestructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _busyId = device.deviceId);
    final err = await widget.sync.revokeDevice(device.deviceId);
    if (!mounted) return;
    if (err != null) {
      setState(() => _busyId = null);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(err)));
      return;
    }
    final keyErr = await widget.sync.rotateKey();
    if (!mounted) return;
    setState(() => _busyId = null);
    await _loadDevices();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          keyErr == null
              ? '已忘掉「${_deviceTitle(device)}」，暗号已换新'
              : '已忘掉「${_deviceTitle(device)}」，但暗号没换成：$keyErr，'
                  '请稍后在“安全与暗号”里手动换',
        ),
      ),
    );
    setState(() {});
  }

  /// 换个新登录：旧的登录立即失效，本机自动用新的继续同步，
  /// 其他设备不受影响。一次确认。
  Future<void> _rotateLogin() async {
    final ok = await confirmOnce(
      context,
      title: '换个新登录？',
      content: '会换一个新的登录，旧的立即失效。本机自动用新的继续'
          '同步，其他设备不受影响。',
      confirmLabel: '换个新登录',
    );
    if (!ok || !mounted) return;
    setState(() => _rotatingLogin = true);
    final err = await widget.sync.rotateToken();
    if (!mounted) return;
    setState(() => _rotatingLogin = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(err ?? '登录已换新')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final configured = widget.settings.isConfigured;
    return Scaffold(
      appBar: AppBar(title: const Text('我的设备')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('小汪认识的地址都在这里。同一个账号可以在多台设备上用，'
              '每台设备有自己的登录。'),
          const SizedBox(height: 16),
          if (!configured) ...[
            const Text('先申请或扫码加入，才能看到设备列表。'),
          ] else if (_loading) ...[
            const Center(child: CircularProgressIndicator()),
          ] else if (_error != null) ...[
            Text(_error!, style: const TextStyle(color: PuppyColors.danger)),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: _loadDevices,
              child: const Text('重试'),
            ),
          ] else if (_devices != null) ...[
            Card(
              child: Column(
                children: [
                  for (final device in _devices!) ...[
                    ListTile(
                      leading: Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: device.isCurrent
                              ? PuppyColors.teal
                              : PuppyColors.tealSoft,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Icon(
                          _deviceIcon(device),
                          color: device.isCurrent
                              ? Colors.white
                              : PuppyColors.teal,
                          size: 22,
                        ),
                      ),
                      title: Text(_deviceTitle(device)),
                      subtitle: Text(
                        device.isCurrent
                            ? '小汪正在这个地址'
                            : device.lastActive.isNotEmpty
                                ? '最近活跃：${formatClipTs(device.lastActive)}'
                                : '从未活跃',
                      ),
                      trailing: device.isCurrent
                          ? const Icon(Icons.pets,
                              color: PuppyColors.honey, size: 20)
                          : PopupMenuButton<String>(
                              enabled: _busyId != device.deviceId,
                              onSelected: (value) {
                                if (value == 'forget') {
                                  _forgetDevice(device);
                                } else if (value == 'lost') {
                                  _lostDevice(device);
                                }
                              },
                              itemBuilder: (context) => const [
                                PopupMenuItem(
                                  value: 'forget',
                                  child: Text('让小汪忘掉它'),
                                ),
                                PopupMenuItem(
                                  value: 'lost',
                                  child: Text('设备丢了…'),
                                ),
                              ],
                            ),
                    ),
                    if (device != _devices!.last) const Divider(height: 1),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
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
                    onPressed: _rotatingLogin ? null : _rotateLogin,
                    child: Text(_rotatingLogin ? '换新中…' : '换个新登录'),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
