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

// Read the clipboard image as CF_DIB bytes (a BMP without the file
// header). Returns a null EncodableValue when there is no image.
flutter::EncodableValue GetClipboardImage(HWND hwnd) {
  flutter::EncodableValue result;
  if (!OpenClipboard(hwnd)) return result;
  HANDLE handle = GetClipboardData(CF_DIB);
  if (handle) {
    SIZE_T size = GlobalSize(handle);
    const void* locked = GlobalLock(handle);
    if (locked && size > 0) {
      flutter::EncodableMap map;
      map[flutter::EncodableValue("format")] =
          flutter::EncodableValue("dib");
      map[flutter::EncodableValue("data")] = flutter::EncodableValue(
          Base64Encode(static_cast<const uint8_t*>(locked), size));
      result = flutter::EncodableValue(map);
    }
    if (locked) GlobalUnlock(handle);
  }
  CloseClipboard();
  return result;
}

// Write DIB bytes to the clipboard (built by Dart from PNG, see
// image_clip.dart pngToDib). On success the system owns the handle.
bool SetClipboardDib(HWND hwnd, const std::vector<uint8_t>& dib) {
  if (dib.empty() || !OpenClipboard(hwnd)) return false;
  EmptyClipboard();
  HGLOBAL handle = GlobalAlloc(GMEM_MOVEABLE, dib.size());
  if (!handle) {
    CloseClipboard();
    return false;
  }
  void* locked = GlobalLock(handle);
  if (!locked) {
    GlobalFree(handle);
    CloseClipboard();
    return false;
  }
  memcpy(locked, dib.data(), dib.size());
  GlobalUnlock(handle);
  bool ok = SetClipboardData(CF_DIB, handle) != nullptr;
  if (!ok) GlobalFree(handle);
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
          // Phase 5: raw CF_DIB bytes (base64); Dart converts DIB to
          // BMP and decodes it (image_clip.dart).
          result->Success(GetClipboardImage(GetHandle()));
        } else if (call.method_name() == "setClipboardImage") {
          // Phase 5: Dart hands over DIB bytes (base64, converted from
          // PNG in image_clip.dart); write them as CF_DIB.
          bool ok = false;
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args) {
            auto data_it = args->find(flutter::EncodableValue("data"));
            auto fmt_it = args->find(flutter::EncodableValue("format"));
            if (data_it != args->end() && fmt_it != args->end()) {
              const auto* data =
                  std::get_if<std::string>(&data_it->second);
              const auto* format =
                  std::get_if<std::string>(&fmt_it->second);
              if (data && format && *format == "dib") {
                std::vector<uint8_t> dib;
                if (Base64Decode(*data, &dib)) {
                  ok = SetClipboardDib(GetHandle(), dib);
                }
              }
            }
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
