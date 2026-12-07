import 'package:material_ui/material_ui.dart';

import 'package:flutter/foundation.dart';

import '../pairing.dart';
import '../platform_info.dart';
import '../puppy_ui.dart';
import '../settings_store.dart';
import '../sync_service.dart';
import 'devices_screen.dart';
import 'diagnostics_screen.dart';
import 'qr_scan_screen.dart';
import 'qr_show_screen.dart';
import 'security_screen.dart';

/// 设置总页（小狗邮差改版）。
///
/// 这里只留两件事：给新设备安个家（扫码 / 粘贴配对码 / 申请加入），
/// 和三个子页入口——我的设备、安全与暗号、诊断。服务器地址、
/// token、密钥指纹这些工程师概念只在“诊断”里出现。
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.settings, required this.sync});

  final SettingsStore settings;
  final SyncService sync;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _pasteCtrl;
  bool _applying = false;
  String? _applyResult;
  bool _joining = false;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.settings.userName);
    _pasteCtrl = TextEditingController();
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _pasteCtrl.dispose();
    super.dispose();
  }

  /// 首次配对成功后，请用户给这台设备起个名字（而不是一直用
  /// android / mac 这种平台代号）。只问一次。
  Future<void> _askDeviceName() async {
    if (widget.settings.deviceNamed ||
        !SettingsStore.isDefaultDeviceName(widget.settings.deviceName)) {
      return;
    }
    final ctrl = TextEditingController(
      text: SettingsStore.defaultDeviceName(),
    );
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('给这台设备起个名字'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('以后在历史里看到它，就知道是哪台设备发来的。'),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                hintText: '比如：家里的 Mac',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(null),
            child: const Text('以后再说'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(ctrl.text.trim()),
            child: const Text('就叫这个'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (name != null && name.isNotEmpty && mounted) {
      widget.settings.deviceName = name;
      widget.settings.deviceNamed = true;
      await widget.settings.save();
      setState(() {});
    }
  }

  Future<void> _apply() async {
    setState(() {
      _applying = true;
      _applyResult = null;
    });
    final err = await widget.sync.requestToken(_nameCtrl.text.trim());
    if (!mounted) return;
    setState(() {
      _applying = false;
      if (err == null) {
        _applyResult = '小汪到家啦，开始同步吧';
        _nameCtrl.text = widget.settings.userName;
      } else {
        _applyResult = err;
      }
    });
    if (err == null) {
      await _joinSucceeded('小汪到家啦，认得这个地址了，开始送信');
    }
  }

  /// 加入/配对成功：先起名（只问一次），然后直接回首页并明确
  /// 告诉用户成功了。以前只在设置页底部闪一条 SnackBar，很容易
  /// 没看见，人还留在设置页不知道到底成没成。
  Future<void> _joinSucceeded(String message) async {
    await _askDeviceName();
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    Navigator.of(context).popUntil((route) => route.isFirst);
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  Future<void> _showQr() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) =>
            QrShowScreen(settings: widget.settings, sync: widget.sync),
      ),
    );
  }

  Future<void> _scanQr() async {
    final joined = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => QrScanScreen(sync: widget.sync),
      ),
    );
    if (joined == true && mounted) {
      await _joinSucceeded('扫码加入成功，小汪认得新地址了，开始送信');
    }
  }

  /// 从粘贴的配对码加入（没有摄像头的设备，比如 Windows）。
  /// 配对码带 token（+ 暗号），先验证再写，失败什么都不写。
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
      _pasteCtrl.clear();
      await _joinSucceeded('配对成功，小汪认得新地址了，开始送信');
    } else {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(err)));
    }
  }

  Future<void> _open(Widget page) async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => page),
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final configured = widget.settings.isConfigured;
    // mobile_scanner 支持 Android / iOS / macOS；Windows 和网页
    // 走粘贴配对码。
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      configured ? '给新设备安个家' : '开始使用',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Text(kIsWeb
                        ? '在已配对的设备上打开配对二维码，复制配对码文字，'
                            '粘贴到下面，小汪就认得这个浏览器了。'
                        : '新设备扫个码，小汪就认得新地址了，'
                            '不用手打一长串暗号。'),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Image.asset(
                'assets/pup/spot-parcel.webp',
                width: 110,
                errorBuilder: (_, _, _) => const SizedBox(width: 110),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  onPressed: configured ? _showQr : null,
                  child: const Text('显示配对二维码'),
                ),
              ),
              if (canScanQr) ...[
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
            const Text('先申请或扫码加入，才能显示配对二维码。'),
          ],
          const SizedBox(height: 12),
          TextField(
            controller: _pasteCtrl,
            decoration: InputDecoration(
              labelText: '粘贴配对码',
              hintText: kIsWeb
                  ? '把另一台设备配对二维码下面的配对码文字粘贴到这里'
                  : '没有摄像头时，把另一台设备显示的配对码文字粘贴到这里',
              border: const OutlineInputBorder(),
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
          if (!configured) ...[
            const SizedBox(height: 24),
            Text('还没有账号？', style: Theme.of(context).textTheme.titleMedium),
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
                child: Text(_applying ? '申请中…' : '申请加入'),
              ),
            ),
            if (_applyResult != null) ...[
              const SizedBox(height: 8),
              Text(_applyResult!),
            ],
          ],
          const SizedBox(height: 24),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const _SettingsBadge(icon: Icons.markunread_mailbox_outlined),
                  title: const Text('我的设备'),
                  subtitle: const Text('小汪认识的地址'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _open(DevicesScreen(
                    settings: widget.settings,
                    sync: widget.sync,
                  )),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const _SettingsBadge(icon: Icons.lock_outline),
                  title: const Text('安全与暗号'),
                  subtitle: const Text('暗号、隐私、清空历史、注销账号'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _open(SecurityScreen(
                    settings: widget.settings,
                    sync: widget.sync,
                  )),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const _SettingsBadge(icon: Icons.bug_report_outlined),
                  title: const Text('诊断'),
                  subtitle: const Text('服务器地址、连接测试'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _open(DiagnosticsScreen(
                    settings: widget.settings,
                    sync: widget.sync,
                  )),
                ),
              ],
            ),
          ),
          if (isDesktopPlatform) ...[
            const SizedBox(height: 16),
            Card(
              child: SwitchListTile(
                title: const Text('桌面自动同步'),
                subtitle: const Text('关闭后只在点“同步一下”时同步'),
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
            ),
          ],
          const SizedBox(height: 24),
          Text(
            kIsWeb
                ? '网页版在标签页打开时自动接收新信；浏览器在 HTTP 下'
                    '不让读剪贴板，发送请用首页的手动寄信框。'
                    '接上 HTTPS 后就能自动同步。'
                : '手机端（安卓 / iPhone）每次打开 app 会自动同步一次，'
                    '也可以点“同步一下”。系统不允许 app 在后台读剪切板，'
                    '所以手机上没有全自动同步。',
            style: const TextStyle(color: PuppyColors.muted),
          ),
        ],
      ),
    );
  }
}

/// 设置入口的邮票式小徽标：浅青绿底 + 青绿图标。
class _SettingsBadge extends StatelessWidget {
  const _SettingsBadge({required this.icon});

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 44,
      height: 44,
      decoration: BoxDecoration(
        color: PuppyColors.tealSoft,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Icon(icon, color: PuppyColors.teal, size: 22),
    );
  }
}
