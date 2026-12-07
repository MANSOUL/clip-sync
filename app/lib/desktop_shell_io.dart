import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'sync_service.dart';

/// Desktop (macOS/Windows) window + tray: fixed small window, closing
/// hides to the tray instead of quitting, tray menu to show/sync/quit.
/// Only compiled where dart:io exists (see desktop_shell.dart).
///
/// The window also auto-hides when it loses focus — this is a tray
/// utility, so clicking elsewhere should tuck it away, not leave it
/// floating over the user's work. Two exceptions, both deliberate:
/// - a short grace period after showing, so the tray click that
///   summoned the window can't immediately blur-hide it again;
/// - while [setDesktopAutoHideSuspended] is on (the QR pairing page:
///   the user is pointing a phone at the screen and may click away
///   mid-scan — hiding the code then would break the flow).
/// In-window dialogs (e.g. naming the device) don't suspend hiding:
/// clicking another app hides window+dialog together, and the tray
/// click restores both intact. There are no file pickers in the app.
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
      await _showWindow();
    },
  );
  // Closing the window hides it to the tray instead of quitting.
  await windowManager.setPreventClose(true);
  await _initTray(sync);
}

bool _autoHideSuspended = false;
DateTime? _shownAt;
Timer? _pendingHide;

/// Suspend/resume blur auto-hide (QR pairing page while visible).
void setDesktopAutoHideSuspended(bool suspended) {
  _autoHideSuspended = suspended;
  if (suspended) _pendingHide?.cancel();
}

/// Pure decision for blur auto-hide, split out for unit tests.
bool shouldHideOnBlur({
  required DateTime now,
  required DateTime? shownAt,
  required bool suspended,
}) {
  if (suspended) return false;
  // Grace period: the click that summoned the window (tray icon,
  // taskbar) can deliver a blur right after the show; hiding then
  // would make the window impossible to open.
  if (shownAt != null &&
      now.difference(shownAt) < const Duration(milliseconds: 600)) {
    return false;
  }
  return true;
}

Future<void> _showWindow() async {
  _pendingHide?.cancel();
  _shownAt = DateTime.now();
  await windowManager.show();
  await windowManager.focus();
}

class _WindowListener extends WindowListener {
  @override
  void onWindowClose() {
    _pendingHide?.cancel();
    windowManager.hide();
  }

  @override
  void onWindowFocus() {
    _pendingHide?.cancel();
  }

  @override
  void onWindowBlur() {
    if (!shouldHideOnBlur(
      now: DateTime.now(),
      shownAt: _shownAt,
      suspended: _autoHideSuspended,
    )) {
      return;
    }
    // Brief delay: a tray-icon click blurs the window before the
    // click handler runs; if that handler shows/focuses us, the
    // pending hide is cancelled instead of fighting the user.
    _pendingHide?.cancel();
    _pendingHide = Timer(const Duration(milliseconds: 200), () {
      if (!_autoHideSuspended) windowManager.hide();
    });
  }
}

Future<void> _initTray(SyncService sync) async {
  // Windows tray_manager loads the icon with LoadImage(IMAGE_ICON),
  // which only accepts .ico — handing it a PNG silently produces a
  // blank tray slot (menu works, icon invisible). macOS takes PNG.
  await trayManager.setIcon(
    Platform.isWindows ? 'assets/tray_icon.ico' : 'assets/tray_icon.png',
  );
  await trayManager.setToolTip('ClipPup 剪贴汪');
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
    _showWindow();
  }

  @override
  void onTrayIconRightMouseDown() {
    trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        _showWindow();
      case 'sync':
        sync.syncNow();
      case 'quit':
        windowManager.destroy();
    }
  }
}
