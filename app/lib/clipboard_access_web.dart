import 'dart:js_interop';

@JS('window.isSecureContext')
external bool get _isSecureContext;

/// Web: navigator.clipboard is only exposed in secure contexts
/// (HTTPS or localhost). On plain HTTP this is false and the app
/// uses manual paste/send instead of touching the clipboard.
bool clipboardApiAvailable() {
  try {
    return _isSecureContext;
  } catch (_) {
    return false;
  }
}
