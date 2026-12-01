import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'screens/home_screen.dart';
import 'settings_store.dart';
import 'sync_service.dart';

bool get isDesktop => Platform.isMacOS || Platform.isWindows;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = SettingsStore();
  await settings.load();
  final sync = SyncService(settings);
  await sync.adoptServerState();

  if (isDesktop) {
    await windowManager.ensureInitialized();
    windowManager.addListener(_WindowListener());
    await windowManager.waitUntilReadyToShow(
      const WindowOptions(
        size: Size(420, 680),
        minimumSize: Size(360, 540),
        center: true,
        title: 'Clip Sync',
      ),
      () async {
        await windowManager.show();
        await windowManager.focus();
      },
    );
    // Closing the window hides it to the tray instead of quitting.
    await windowManager.setPreventClose(true);
    await _initTray(sync);
    sync.startAutoSync();
  } else {
    // Mobile: sync once when the app opens, then keep polling the server
    // while the app is in the foreground. No background clipboard
    // reading — both Android and iOS forbid it.
    await sync.syncNow();
    sync.startServerPoll();
  }

  runApp(ClipSyncApp(settings: settings, sync: sync));
}

class _WindowListener extends WindowListener {
  @override
  void onWindowClose() {
    windowManager.hide();
  }
}

Future<void> _initTray(SyncService sync) async {
  await trayManager.setIcon('assets/tray_icon.png');
  final menu = Menu(items: [
    MenuItem(key: 'show', label: '显示窗口'),
    MenuItem(key: 'sync', label: '立即同步'),
    MenuItem.separator(),
    MenuItem(key: 'quit', label: '退出'),
  ]);
  await trayManager.setContextMenu(menu);
  trayManager.addListener(_TrayListener(sync));
}

class _TrayListener extends TrayListener {
  _TrayListener(this.sync);

  final SyncService sync;

  @override
  void onTrayIconMouseDown() {
    windowManager.show();
    windowManager.focus();
  }

  @override
  void onTrayIconRightMouseDown() {
    trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        windowManager.show();
        windowManager.focus();
      case 'sync':
        sync.syncNow();
      case 'quit':
        windowManager.destroy();
    }
  }
}

class ClipSyncApp extends StatefulWidget {
  const ClipSyncApp({super.key, required this.settings, required this.sync});

  final SettingsStore settings;
  final SyncService sync;

  @override
  State<ClipSyncApp> createState() => _ClipSyncAppState();
}

class _ClipSyncAppState extends State<ClipSyncApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Mobile: sync once each time the app comes to the foreground, and
    // keep polling the server while it stays there; stop when it goes
    // to the background.
    if (!isDesktop && state == AppLifecycleState.resumed) {
      widget.sync.syncNow();
      widget.sync.startServerPoll();
    } else if (!isDesktop &&
        (state == AppLifecycleState.paused ||
            state == AppLifecycleState.inactive ||
            state == AppLifecycleState.detached)) {
      widget.sync.stopServerPoll();
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Clip Sync',
      theme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.teal),
      home: HomeScreen(settings: widget.settings, sync: widget.sync),
    );
  }
}
