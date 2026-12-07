import 'package:material_ui/material_ui.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'sync_service.dart';

/// Desktop (macOS/Windows) window + tray: fixed small window, closing
/// hides to the tray instead of quitting, tray menu to show/sync/quit.
/// Only compiled where dart:io exists (see desktop_shell.dart).
Future<void> initDesktopShell(SyncService sync) async {
  await windowManager.ensureInitialized();
  windowManager.addListener(_WindowListener());
  await windowManager.waitUntilReadyToShow(
    const WindowOptions(
      size: Size(480, 760),
      minimumSize: Size(420, 620),
      center: true,
      title: 'ClipPup',
    ),
    () async {
      await windowManager.show();
      await windowManager.focus();
    },
  );
  // Closing the window hides it to the tray instead of quitting.
  await windowManager.setPreventClose(true);
  await _initTray(sync);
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
