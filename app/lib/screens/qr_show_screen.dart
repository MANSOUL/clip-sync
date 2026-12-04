import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../pairing.dart';
import '../settings_store.dart';

/// Shows this device's pairing QR code (Phase 1). The code is built
/// live from the current server + token and is only on screen while
/// this page is open — nothing about it is stored anywhere.
/// Phase 2 fills the `key` field of the same payload; the format does
/// not change.
class QrShowScreen extends StatelessWidget {
  const QrShowScreen({super.key, required this.settings});

  final SettingsStore settings;

  @override
  Widget build(BuildContext context) {
    final payload = PairingPayload(
      server: settings.serverUrl,
      token: settings.token,
      name: settings.deviceName,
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
            '不要把这个二维码发给别人：任何人扫了它，都能同步你的剪贴板。',
            style: TextStyle(color: Colors.red),
          ),
          const SizedBox(height: 24),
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
          const SizedBox(height: 24),
          Text('服务器：${settings.serverUrl}'),
          if (settings.userName.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text('当前用户：${settings.userName}'),
          ],
          const SizedBox(height: 4),
          Text('本设备：${settings.deviceName}'),
        ],
      ),
    );
  }
}
