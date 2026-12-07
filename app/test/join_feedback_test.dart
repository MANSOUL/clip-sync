import 'dart:convert';

import 'package:clip_sync/api.dart';
import 'package:clip_sync/pairing.dart';
import 'package:clip_sync/screens/settings_screen.dart';
import 'package:clip_sync/settings_store.dart';
import 'package:clip_sync/sync_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

/// Join paths stubbed: success or failure without a server.
class FakeSync extends SyncService {
  FakeSync(super.settings, {this.joinError, this.applyError});

  final String? joinError;
  final String? applyError;

  @override
  Future<String?> joinViaQr(PairingPayload payload, {ClipApi? api}) async {
    if (joinError == null) {
      settings.token = 'joined-token';
      settings.serverUrl = payload.server;
    }
    return joinError;
  }

  @override
  Future<String?> requestToken(String name) async {
    if (applyError == null) {
      settings.token = 'applied-token';
      settings.serverUrl = 'http://test';
      settings.userName = name;
    }
    return applyError;
  }
}

String pairingCode() => jsonEncode({
      'v': 2,
      'server': 'http://test',
      'token': 'shared-token',
      'key': base64.encode(List<int>.filled(32, 7)),
      'name': 'Mac',
    });

SettingsStore loadSettings() {
  // No settings.load(): secure-storage platform channel would hang
  // in the fake-async test zone. Field defaults are enough here.
  final settings = SettingsStore();
  settings.deviceNamed = true; // skip the name dialog in these tests
  settings.deviceName = '测试设备';
  return settings;
}

/// Manual pumps instead of pumpAndSettle: text-field cursor blink
/// (and the SnackBar timer) schedule frames forever.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

Widget app(SettingsStore settings, SyncService sync) {
  return MaterialApp(
    home: Builder(
      builder: (context) => Scaffold(
        body: Center(
          child: FilledButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) =>
                    SettingsScreen(settings: settings, sync: sync),
              ),
            ),
            child: const Text('打开设置'),
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('paste-code join success returns home with feedback',
      (tester) async {
    final settings = loadSettings();
    await tester.pumpWidget(app(settings, FakeSync(settings)));
    await tester.tap(find.text('打开设置'));
    await settle(tester);

    await tester.enterText(
        find.widgetWithText(TextField, '粘贴配对码'), pairingCode());
    await tester.tap(find.text('用配对码加入'));
    await settle(tester);

    // Back on the home placeholder, success message visible.
    expect(find.text('打开设置'), findsOneWidget);
    expect(find.textContaining('配对成功'), findsOneWidget);
  });

  testWidgets('paste-code join failure stays in settings with error',
      (tester) async {
    final settings = loadSettings();
    await tester.pumpWidget(
        app(settings, FakeSync(settings, joinError: '配对码不对，再检查一下')));
    await tester.tap(find.text('打开设置'));
    await settle(tester);

    await tester.enterText(
        find.widgetWithText(TextField, '粘贴配对码'), pairingCode());
    await tester.tap(find.text('用配对码加入'));
    await settle(tester);

    expect(find.text('设置'), findsOneWidget);
    expect(find.textContaining('配对码不对'), findsOneWidget);
    expect(find.text('打开设置'), findsNothing);
  });

  testWidgets('apply-for-token success returns home with feedback',
      (tester) async {
    final settings = loadSettings();
    await tester.pumpWidget(app(settings, FakeSync(settings)));
    await tester.tap(find.text('打开设置'));
    await settle(tester);

    await tester.ensureVisible(find.text('申请加入'));
    await tester.tap(find.text('申请加入'));
    await settle(tester);

    expect(find.text('打开设置'), findsOneWidget);
    expect(find.textContaining('小汪到家啦'), findsOneWidget);
  });
}
