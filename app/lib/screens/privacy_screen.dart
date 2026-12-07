import 'package:material_ui/material_ui.dart';

import '../privacy_policy.dart';
import '../puppy_ui.dart';

/// 隐私政策页：按节排版，不再是一整段文本墙。
/// 文字与仓库根目录的 PRIVACY.md 是同一份，见 privacy_policy.dart。
class PrivacyScreen extends StatelessWidget {
  const PrivacyScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('隐私政策')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Center(
            child: PuppyImage(mood: PuppyMood.happy, height: 96, shadow: true),
          ),
          const SizedBox(height: 12),
          const Text(
            'ClipPup 只做一件事：把你的剪贴板内容在你自己的设备之间同步。',
            style: TextStyle(fontSize: 16),
          ),
          const SizedBox(height: 4),
          const Text(
            '最后更新：2026-12-04',
            style: TextStyle(color: PuppyColors.muted),
          ),
          for (final section in privacyPolicySections) ...[
            const SizedBox(height: 24),
            Text(
              section.$1,
              style: Theme.of(context)
                  .textTheme
                  .titleMedium
                  ?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            SelectableText(
              section.$2,
              style: const TextStyle(height: 1.6),
            ),
          ],
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}
