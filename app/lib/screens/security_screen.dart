import 'package:material_ui/material_ui.dart';

import '../puppy_ui.dart';
import '../settings_store.dart';
import '../sync_service.dart';
import 'privacy_screen.dart';

/// 安全与暗号（小狗邮差改版）。
///
/// “密钥”改叫“暗号”——信封上的火漆印章，只有你和小汪知道；
/// 十六进制指纹改成四个爪印图案（同一把暗号在所有设备上显示
/// 同一组图案，换了暗号图案就变）。隐私操作也在这里：查看隐私
/// 政策、清空历史、注销账号。破坏性操作一次确认说清后果；
/// 注销仍要输入昵称，但只在一个弹窗里完成，不再两轮确认。
class SecurityScreen extends StatefulWidget {
  const SecurityScreen({super.key, required this.settings, required this.sync});

  final SettingsStore settings;
  final SyncService sync;

  @override
  State<SecurityScreen> createState() => _SecurityScreenState();
}

class _SecurityScreenState extends State<SecurityScreen> {
  bool _rotating = false;
  bool _clearing = false;
  bool _deleting = false;

  /// 换个新暗号：一次确认说清后果。换完其他设备要重新扫码配对，
  /// 服务器上旧的加密历史将无法再打开。
  Future<void> _changeCode() async {
    final ok = await confirmOnce(
      context,
      title: '换个新暗号？',
      content: '换完之后，其他设备需要重新扫码配对，才能继续同步；'
          '服务器上旧的加密历史将永久无法再打开。',
      confirmLabel: '换个新暗号',
      isDestructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _rotating = true);
    final err = await widget.sync.rotateKey();
    if (!mounted) return;
    setState(() => _rotating = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(err ?? '暗号已换新，其他设备需要重新扫码配对')),
    );
    setState(() {});
  }

  /// 清空服务器历史：一次确认。本机剪贴板不受影响，清掉的内容
  /// 不会再被推上去。
  Future<void> _clearHistory() async {
    final ok = await confirmOnce(
      context,
      title: '清空服务器历史？',
      content: '服务器上的全部历史和当前内容都会被删除，本机剪贴板'
          '不受影响。这个操作不可恢复。',
      confirmLabel: '确认清空',
      isDestructive: true,
    );
    if (!ok || !mounted) return;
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

  /// 注销账号：一个弹窗里完成确认 + 输入昵称。会删除服务器上的
  /// 全部数据、所有设备的登录和这个账号本身，本地的登录和暗号
  /// 也一起清除，不可恢复。
  Future<void> _deleteAccount() async {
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
              title: const Text('注销账号？'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '会删除服务器上的全部数据：剪贴板历史、当前内容、'
                    '所有设备的登录，以及这个账号本身。本地的登录和'
                    '暗号也会一起清除。这个操作不可恢复。',
                  ),
                  const SizedBox(height: 16),
                  Text(expected.isNotEmpty
                      ? '输入「$expected」确认注销：'
                      : '输入你的昵称确认注销：'),
                  const SizedBox(height: 8),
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
                  style: FilledButton.styleFrom(
                    backgroundColor: PuppyColors.danger,
                  ),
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
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(err ?? '账号已注销，本地数据已清除'),
      ),
    );
  }

  Future<void> _showPrivacy() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const PrivacyScreen()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final configured = widget.settings.isConfigured;
    return Scaffold(
      appBar: AppBar(title: const Text('安全与暗号')),
      body: ListenableBuilder(
        listenable: widget.sync,
        builder: (context, _) {
          final sync = widget.sync;
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text('暗号',
                        style: Theme.of(context).textTheme.titleMedium),
                  ),
                  // 装饰位用火漆印章，不再摆一只完整的小狗。
                  const WaxSealBadge(size: 44),
                ],
              ),
              const SizedBox(height: 8),
              if (sync.needsKeyPairing) ...[
                const Text(
                  '这台设备还没有暗号，无法读写已加密的内容。'
                  '请用已配对的设备打开“显示配对二维码”，用本机扫码加入。',
                  style: TextStyle(color: PuppyColors.danger),
                ),
              ] else if (sync.encryptionOn) ...[
                const Text(
                  '已开启：剪贴板内容在发出前加密，服务器只能看到密文。',
                ),
                const SizedBox(height: 16),
                LetterCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('暗号图案'),
                      const SizedBox(height: 8),
                      PawHashRow(kid: sync.kid),
                      const SizedBox(height: 8),
                      const Text(
                        '信封上的火漆印章，只有你和小汪知道。同一把暗号'
                        '在所有设备上显示同一组爪印，换了暗号图案就变。',
                        style: TextStyle(color: PuppyColors.muted),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: _rotating ? null : _changeCode,
                  child: Text(_rotating ? '换新中…' : '换个新暗号'),
                ),
              ] else ...[
                const Text('还没暗号，下次同步时小汪会自动准备一个。'),
              ],
              const SizedBox(height: 8),
              const Text(
                '暗号只保存在各台设备上，不会上传到服务器。'
                '换手机前，先用旧设备扫码带新设备入伙；'
                '如果所有设备都丢了，历史就再也打不开了。',
                style: TextStyle(color: PuppyColors.muted),
              ),
              const SizedBox(height: 24),
              Text('隐私与数据',
                  style: Theme.of(context).textTheme.titleMedium),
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
            ],
          );
        },
      ),
    );
  }
}
