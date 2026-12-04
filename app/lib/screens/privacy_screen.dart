import 'package:material_ui/material_ui.dart';

import '../privacy_policy.dart';

/// Privacy policy screen (Phase 3). The text is the same as
/// PRIVACY.md at the repo root — see privacy_policy.dart.
class PrivacyScreen extends StatelessWidget {
  const PrivacyScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('隐私政策')),
      body: const SingleChildScrollView(
        padding: EdgeInsets.all(16),
        child: SelectableText(privacyPolicyText),
      ),
    );
  }
}
