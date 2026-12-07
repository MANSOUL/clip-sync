import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../pairing.dart';
import '../puppy_ui.dart';
import '../sync_service.dart';

/// Full-screen QR scanner: scan another device's pairing code to join
/// its server + account (Phase 1).
///
/// Flow: detect code -> decode payload -> verify via GET /me
/// (SyncService.joinViaQr) -> save only on success. A bad code shows a
/// plain-language error and scanning resumes; nothing is ever written
/// for a failed join.
class QrScanScreen extends StatefulWidget {
  const QrScanScreen({super.key, required this.sync});

  final SyncService sync;

  @override
  State<QrScanScreen> createState() => _QrScanScreenState();
}

class _QrScanScreenState extends State<QrScanScreen> {
  final _controller = MobileScannerController();
  bool _handling = false;
  String? _error;
  bool _done = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_handling || _done) return;
    final raw = capture.barcodes
        .map((b) => b.rawValue)
        .firstWhere((v) => v != null && v.isNotEmpty, orElse: () => null);
    if (raw == null) return;
    _handling = true;
    await _controller.stop();
    PairingPayload payload;
    try {
      payload = PairingPayload.decode(raw);
    } on PairingError catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _handling = false;
      });
      await _controller.start();
      return;
    }
    final err = await widget.sync.joinViaQr(payload);
    if (!mounted) return;
    if (err != null) {
      setState(() {
        _error = err;
        _handling = false;
      });
      await _controller.start();
      return;
    }
    setState(() {
      _done = true;
      _error = null;
    });
    // Back to Settings with success; it shows the confirmation.
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('扫码加入')),
      body: Column(
        children: [
          Expanded(
            child: Stack(
              children: [
                MobileScanner(
                  controller: _controller,
                  onDetect: _onDetect,
                  errorBuilder: (context, error) {
                    final denied = error.errorCode ==
                        MobileScannerErrorCode.permissionDenied;
                    return Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          denied
                              ? '相机权限被拒绝了，请在系统设置里允许 ClipPup 使用相机，再回来扫码'
                              : '相机打不开：${error.errorCode}',
                          textAlign: TextAlign.center,
                        ),
                      ),
                    );
                  },
                ),
                if (_handling && !_done)
                  const Center(child: CircularProgressIndicator()),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                if (_error != null) ...[
                  Text(
                    _error!,
                    style: const TextStyle(color: Colors.red),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 8),
                ],
                const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    AnimatedPuppy(mood: PuppyMood.running, height: 44),
                    SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        '对准另一台设备上的配对二维码，小汪马上过去。',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  child: const Text('没有摄像头？返回粘贴配对码'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
