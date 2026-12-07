/// Whether the system clipboard can be read/written programmatically.
///
/// Native platforms: always true. Web: the Clipboard API only exists
/// in secure contexts (HTTPS or localhost) — on plain HTTP the
/// browser blocks it, and the app falls back to manual paste/send
/// (see SyncService.webManualMode). Nothing here hardcodes HTTP:
/// once the server gets HTTPS this flips to true on its own.
bool clipboardApiAvailable() => true;
