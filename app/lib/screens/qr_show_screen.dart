import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../desktop_shell.dart';
import '../pairing.dart';
import '../puppy_ui.dart';
import '../settings_store.dart';
import '../sync_service.dart';

/// 显示本机配对二维码（小狗邮差改版）：小汪去新地址送信。
///
/// 二维码是实时生成的，只在页面打开时存在，不存任何地方。
/// 没有暗号时不显示二维码：没暗号的新设备读不了加密历史。
/// 文字版配对码不再直接贴出原始 JSON——点“复制配对码”才进剪贴板。
/// 页脚不印服务器地址和密钥指纹，只显示暗号图案（用来和另一台
/// 设备核对是不是同一把暗号）。
class QrShowScreen extends StatefulWidget {
  const QrShowScreen({super.key, required this.settings, required this.sync});

  final SettingsStore settings;
  final SyncService sync;

  @override
  State<QrShowScreen> createState() => _QrShowScreenState();
}

class _QrShowScreenState extends State<QrShowScreen> {
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    // 桌面端失焦自动隐藏会把二维码藏起来，扫码中途点别处就断了；
    // 这个页面在前台时先暂停自动隐藏。
    setDesktopAutoHideSuspended(true);
  }

  @override
  void dispose() {
    setDesktopAutoHideSuspended(false);
    super.dispose();
  }

  Future<void> _copyCode(String code) async {
    await Clipboard.setData(ClipboardData(text: code));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('配对码已复制，去另一台设备粘贴')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hasKey = widget.sync.encryptionOn &&
        widget.settings.masterKeyBase64.isNotEmpty;
    final payload = PairingPayload(
      server: widget.settings.serverUrl,
      token: widget.settings.token,
      key: hasKey ? widget.settings.masterKeyBase64 : null,
      name: widget.settings.deviceName,
    );
    return Scaffold(
      appBar: AppBar(title: const Text('添加设备')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const SceneBanner(
            asset: 'assets/pup/scene-deliver.webp',
            aspectRatio: 2.2,
          ),
          const SizedBox(height: 16),
          const Text(
            '小汪去新地址送信啦——用新设备扫这个码，'
            '2 分钟就能加入同步。',
            style: TextStyle(fontSize: 16),
          ),
          const SizedBox(height: 8),
          const Text(
            '别把这个二维码发给别人：扫到的人能同步你的剪贴板，'
            '还能打开你的历史。',
            style: TextStyle(color: PuppyColors.danger),
          ),
          const SizedBox(height: 24),
          if (!hasKey) ...[
            const Text(
              '这台设备还没有暗号，暂时不能配对新设备。\n'
              '请先回首页同步一次（同步时会自动准备暗号），'
              '或者用已配对的设备扫码加入本机。',
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: _refreshing
                  ? null
                  : () async {
                      setState(() => _refreshing = true);
                      await widget.sync.adoptServerState();
                      if (mounted) setState(() => _refreshing = false);
                    },
              child: Text(_refreshing ? '同步中…' : '已同步过，重新显示'),
            ),
          ] else ...[
            LetterCard(
              padding: const EdgeInsets.all(20),
              child: Column(
                children: [
                  Center(
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      color: Colors.white,
                      child: QrImageView(
                        data: payload.encode(),
                        version: QrVersions.auto,
                        size: 240,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.pets, size: 16, color: PuppyColors.honey),
                      SizedBox(width: 6),
                      Text(
                        '小汪的邀请信 · 扫码即到家',
                        style: TextStyle(color: PuppyColors.muted),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            Center(
              child: OutlinedButton.icon(
                onPressed: () => _copyCode(payload.encode()),
                icon: const Icon(Icons.copy),
                label: const Text('没有摄像头？复制配对码文字'),
              ),
            ),
          ],
          const SizedBox(height: 24),
          Text(
            '本设备：${friendlyDeviceName(widget.settings.deviceName)}',
          ),
          if (hasKey) ...[
            const SizedBox(height: 16),
            const Text('暗号图案（和另一台设备核对是不是同一把暗号）：'),
            const SizedBox(height: 8),
            PawHashRow(kid: widget.sync.kid),
          ],
        ],
      ),
    );
  }
}
