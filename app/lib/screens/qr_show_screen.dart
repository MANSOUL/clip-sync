import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../pairing.dart';
import '../settings_store.dart';
import '../sync_service.dart';

/// Shows this device's pairing QR code. The code is built live from
/// the current server + token + master key (Phase 2) and is only on
/// screen while this page is open — nothing about it is stored anywhere.
///
/// Without a key there is no code to show: a device joining without a
/// key could not read the encrypted history, so the screen explains
/// that instead of showing a keyless code. The text view is the
/// no-camera path (Windows): the same payload as text, copyable by hand.
class QrShowScreen extends StatefulWidget {
  const QrShowScreen({super.key, required this.settings, required this.sync});

  final SettingsStore settings;
  final SyncService sync;

  @override
  State<QrShowScreen> createState() => _QrShowScreenState();
}

class _QrShowScreenState extends State<QrShowScreen> {
  bool _showAsText = false;
  bool _refreshing = false;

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
        padding: const EdgeInsets.all(24),
        children: [
          const Text(
            '用新设备扫这个码，2 分钟就能加入同步。',
            style: TextStyle(fontSize: 16),
          ),
          const SizedBox(height: 8),
          const Text(
            '不要把这个二维码发给别人：任何人扫了它，都能同步你的剪贴板，'
            '还能解密你的历史。',
            style: TextStyle(color: Colors.red),
          ),
          const SizedBox(height: 24),
          if (!hasKey) ...[
            const Text(
              '这台设备还没有加密密钥，暂时不能配对新设备。\n'
              '请先回首页同步一次（同步时会自动生成密钥），'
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
          ] else if (_showAsText) ...[
            const Text('配对码（文字版，和二维码一样，同样不要发给别人）：'),
            const SizedBox(height: 12),
            SelectableText(payload.encode()),
            const SizedBox(height: 16),
            OutlinedButton(
              onPressed: () => setState(() => _showAsText = false),
              child: const Text('显示二维码'),
            ),
          ] else ...[
            Center(
              child: Container(
                padding: const EdgeInsets.all(16),
                color: Colors.white,
                child: QrImageView(
                  data: payload.encode(),
                  version: QrVersions.auto,
                  size: 240,
                ),
              ),
            ),
            const SizedBox(height: 16),
            Center(
              child: TextButton(
                onPressed: () => setState(() => _showAsText = true),
                child: const Text('没有摄像头？以文字显示配对码'),
              ),
            ),
          ],
          const SizedBox(height: 24),
          Text('服务器：${widget.settings.serverUrl}'),
          if (widget.settings.userName.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text('当前用户：${widget.settings.userName}'),
          ],
          const SizedBox(height: 4),
          Text('本设备：${widget.settings.deviceName}'),
          if (hasKey) ...[
            const SizedBox(height: 4),
            Text('加密：已开启（密钥指纹 ${widget.sync.kid}）'),
          ],
        ],
      ),
    );
  }
}
