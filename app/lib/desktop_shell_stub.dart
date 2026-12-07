import 'sync_service.dart';

/// Desktop window + tray setup. Stub for web/mobile: there is no
/// window to manage and no tray to hide into. The real implementation
/// lives in desktop_shell_io.dart behind a conditional import —
/// tray_manager/window_manager import dart:io unconditionally, so
/// merely importing them would break the web build.
Future<void> initDesktopShell(SyncService sync) async {}

/// No window to hide on web/mobile; see desktop_shell_io.dart.
void setDesktopAutoHideSuspended(bool suspended) {}
