#include "flutter_window.h"

#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"

namespace {

// Phase 5: the clipboard image path hands raw bytes over the method
// channel as base64. Decoding (DIB -> BMP) and encoding (PNG -> DIB)
// happen in Dart (image_clip.dart) so they are unit-testable; the
// native side only gets/sets clipboard bytes.
const char kBase64Chars[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

std::string Base64Encode(const uint8_t* data, size_t len) {
  std::string out;
  out.reserve(((len + 2) / 3) * 4);
  for (size_t i = 0; i < len; i += 3) {
    uint32_t n = static_cast<uint32_t>(data[i]) << 16;
    if (i + 1 < len) n |= static_cast<uint32_t>(data[i + 1]) << 8;
    if (i + 2 < len) n |= data[i + 2];
    out.push_back(kBase64Chars[(n >> 18) & 63]);
    out.push_back(kBase64Chars[(n >> 12) & 63]);
    out.push_back(i + 1 < len ? kBase64Chars[(n >> 6) & 63] : '=');
    out.push_back(i + 2 < len ? kBase64Chars[n & 63] : '=');
  }
  return out;
}

bool Base64Decode(const std::string& in, std::vector<uint8_t>* out) {
  auto value = [](char c) -> int {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
  };
  if (in.size() % 4 != 0) return false;
  out->clear();
  out->reserve(in.size() / 4 * 3);
  for (size_t i = 0; i < in.size(); i += 4) {
    int v[4];
    int pad = 0;
    for (int j = 0; j < 4; ++j) {
      char c = in[i + j];
      if (c == '=') {
        v[j] = 0;
        ++pad;
      } else {
        v[j] = value(c);
        if (v[j] < 0) return false;
      }
    }
    if (pad > 2) return false;
    uint32_t n = (static_cast<uint32_t>(v[0]) << 18) |
                 (static_cast<uint32_t>(v[1]) << 12) |
                 (static_cast<uint32_t>(v[2]) << 6) |
                 static_cast<uint32_t>(v[3]);
    out->push_back(static_cast<uint8_t>((n >> 16) & 0xFF));
    if (pad < 2) out->push_back(static_cast<uint8_t>((n >> 8) & 0xFF));
    if (pad < 1) out->push_back(static_cast<uint8_t>(n & 0xFF));
  }
  return true;
}

// The registered "PNG" clipboard format: what browsers and modern
// apps put on the clipboard for copied images (lossless, alpha
// intact). Some apps set ONLY this — no CF_DIB is synthesized from
// it — so reading CF_DIB alone misses those images entirely.
UINT PngClipboardFormat() {
  static UINT format = RegisterClipboardFormatW(L"PNG");
  return format;
}

// Copy one clipboard format's bytes out. Clipboard must be open.
// Returns false when the format is absent or unreadable.
bool ReadClipboardFormatBytes(UINT format, std::vector<uint8_t>* out) {
  HANDLE handle = GetClipboardData(format);
  if (!handle) return false;
  SIZE_T size = GlobalSize(handle);
  const void* locked = GlobalLock(handle);
  if (!locked || size == 0) {
    if (locked) GlobalUnlock(handle);
    return false;
  }
  const uint8_t* begin = static_cast<const uint8_t*>(locked);
  out->assign(begin, begin + size);
  GlobalUnlock(handle);
  return true;
}

// Read the clipboard image, preferring the registered "PNG" format
// (lossless) and falling back to CF_DIB (a BMP without the file
// header; Dart converts it). Returns a null EncodableValue when
// there is no image.
flutter::EncodableValue GetClipboardImage(HWND hwnd) {
  flutter::EncodableValue result;
  if (!OpenClipboard(hwnd)) return result;
  std::vector<uint8_t> bytes;
  const char* format = nullptr;
  if (ReadClipboardFormatBytes(PngClipboardFormat(), &bytes)) {
    format = "png";
  } else if (ReadClipboardFormatBytes(CF_DIB, &bytes)) {
    format = "dib";
  }
  if (format) {
    flutter::EncodableMap map;
    map[flutter::EncodableValue("format")] =
        flutter::EncodableValue(format);
    map[flutter::EncodableValue("data")] = flutter::EncodableValue(
        Base64Encode(bytes.data(), bytes.size()));
    result = flutter::EncodableValue(map);
  }
  CloseClipboard();
  return result;
}

// Set one clipboard format from bytes. Clipboard must be open and
// already emptied. On success the system owns the handle.
bool SetClipboardFormatBytes(UINT format,
                             const std::vector<uint8_t>& bytes) {
  if (bytes.empty()) return false;
  HGLOBAL handle = GlobalAlloc(GMEM_MOVEABLE, bytes.size());
  if (!handle) return false;
  void* locked = GlobalLock(handle);
  if (!locked) {
    GlobalFree(handle);
    return false;
  }
  memcpy(locked, bytes.data(), bytes.size());
  GlobalUnlock(handle);
  if (!SetClipboardData(format, handle)) {
    GlobalFree(handle);
    return false;
  }
  return true;
}

// Write an image to the clipboard as both "PNG" (modern apps,
// lossless) and CF_DIB (older apps) in one session, so pasting
// works everywhere. Either may be empty; success means at least
// one format landed.
bool SetClipboardImage(HWND hwnd, const std::vector<uint8_t>& png,
                       const std::vector<uint8_t>& dib) {
  if (png.empty() && dib.empty()) return false;
  if (!OpenClipboard(hwnd)) return false;
  EmptyClipboard();
  bool ok = false;
  if (!png.empty()) {
    ok = SetClipboardFormatBytes(PngClipboardFormat(), png) || ok;
  }
  if (!dib.empty()) {
    ok = SetClipboardFormatBytes(CF_DIB, dib) || ok;
  }
  CloseClipboard();
  return ok;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // Native clipboard-change notifications (I10): a real OS event
  // (WM_CLIPBOARDUPDATE) instead of Dart polling every 500ms.
  clipboard_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "clip_sync/clipboard",
          &flutter::StandardMethodCodec::GetInstance());
  clipboard_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "startListening") {
          if (!clipboard_listening_) {
            clipboard_listening_ =
                AddClipboardFormatListener(GetHandle()) != 0;
          }
          result->Success(flutter::EncodableValue(clipboard_listening_));
        } else if (call.method_name() == "stopListening") {
          if (clipboard_listening_) {
            RemoveClipboardFormatListener(GetHandle());
            clipboard_listening_ = false;
          }
          result->Success();
        } else if (call.method_name() == "getClipboardImage") {
          // Phase 5: "PNG" format bytes preferred, CF_DIB fallback
          // (base64); Dart decodes/normalizes (image_clip.dart).
          result->Success(GetClipboardImage(GetHandle()));
        } else if (call.method_name() == "setClipboardImage") {
          // Phase 5: Dart hands over PNG bytes in "data" and,
          // on Windows, DIB bytes (converted from the PNG in
          // image_clip.dart) in "dib". Write both formats so any
          // app can paste. format "dib" with DIB in "data" is the
          // pre-PNG contract, still accepted.
          bool ok = false;
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args) {
            auto get_string = [&args](const char* key)
                -> const std::string* {
              auto it = args->find(flutter::EncodableValue(key));
              if (it == args->end()) return nullptr;
              return std::get_if<std::string>(&it->second);
            };
            const std::string* format = get_string("format");
            const std::string* data = get_string("data");
            const std::string* dib_data = get_string("dib");
            std::vector<uint8_t> png;
            std::vector<uint8_t> dib;
            if (format && data) {
              if (*format == "png" || *format == "both") {
                Base64Decode(*data, &png);
              } else if (*format == "dib") {
                Base64Decode(*data, &dib);
              }
            }
            if (dib_data) Base64Decode(*dib_data, &dib);
            ok = SetClipboardImage(GetHandle(), png, dib);
          }
          result->Success(flutter::EncodableValue(ok));
        } else {
          result->NotImplemented();
        }
      });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (clipboard_listening_) {
    RemoveClipboardFormatListener(GetHandle());
    clipboard_listening_ = false;
  }
  clipboard_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_CLIPBOARDUPDATE:
      // Native clipboard change (I10): tell Dart to run a sync tick.
      if (clipboard_channel_) {
        clipboard_channel_->InvokeMethod(
            "onClipboardChanged",
            std::make_unique<flutter::EncodableValue>());
      }
      break;
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
