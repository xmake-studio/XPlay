#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <optional>

#include "flutter/generated_plugin_registrant.h"

namespace {

// Channel the app uses to tell the native frame what its theme resolved to.
constexpr const char kWindowChannel[] = "xplay/window";

// Channel the system's accent colour is read over. See SystemAccent in Dart.
constexpr const char kAccentChannel[] = "xplay/accent";

// The accent picked in Settings - Personalisation - Colours, as 0xAARRGGBB, or
// null when Windows has not stored one.
//
// From the registry rather than DwmGetColorizationColor, which answers with the
// colour blended for window frames and not the one the user chose.
flutter::EncodableValue ReadAccent() {
  DWORD abgr = 0;
  DWORD size = sizeof(abgr);
  if (RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\DWM",
                   L"AccentColor", RRF_RT_REG_DWORD, nullptr, &abgr,
                   &size) != ERROR_SUCCESS) {
    return flutter::EncodableValue();
  }
  const int64_t red = abgr & 0xFF;
  const int64_t green = (abgr >> 8) & 0xFF;
  const int64_t blue = (abgr >> 16) & 0xFF;
  return flutter::EncodableValue(int64_t{0xFF000000} | (red << 16) |
                                 (green << 8) | blue);
}

// The Flutter view's own window procedure, replaced by the one below.
WNDPROC g_view_proc = nullptr;

// Declines UI Automation on the Flutter view.
//
// WM_GETOBJECT is a UI Automation client asking a window for its accessibility
// tree, and answering it is what makes the engine build one. The Windows
// embedder's bridge then crashes:
//
//   flutter::AccessibilityBridge::CreateRemoveReparentedNodesUpdate + 0xBA
//   ACCESS_VIOLATION reading 0x48
//
// That is a null dereference in the code that handles semantics nodes being
// removed or moved to a new parent, which is precisely what a list emptied by
// a search, a closed dialog, a dismissed full player and a rebuilt theme all
// do. Twelve crash dumps from two sessions fault on that one instruction, in
// both the debug and the release engine, each right after the console prints
// `Failed to update ui::AXTree`.
//
// This has to sit on the *view*, not on the top-level window: the engine puts
// its content in a child HWND with a window procedure of its own, and that is
// the window a UI Automation client talks to. An earlier attempt at the parent
// did nothing at all for exactly that reason.
//
// The cost is worth stating plainly: XPlay is invisible to screen readers
// while this is here. It is a workaround for an engine bug rather than a
// decision about accessibility — delete it and rebuild once the upstream fix
// lands, and nothing else in the app depends on it.
LRESULT CALLBACK ViewProcWithoutUia(HWND window, UINT message, WPARAM wparam,
                                    LPARAM lparam) {
  if (message == WM_GETOBJECT) {
    return 0;
  }
  return CallWindowProc(g_view_proc, window, message, wparam, lparam);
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

  HWND view_window = flutter_controller_->view()->GetNativeWindow();
  // See ViewProcWithoutUia: keeps the engine's accessibility bridge dormant,
  // because it crashes whenever the semantics tree changes shape.
  g_view_proc = reinterpret_cast<WNDPROC>(SetWindowLongPtr(
      view_window, GWLP_WNDPROC,
      reinterpret_cast<LONG_PTR>(ViewProcWithoutUia)));

  SetChildContent(view_window);

  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kWindowChannel,
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        if (call.method_name() != "setTitleBarDark") {
          result->NotImplemented();
          return;
        }
        const auto* dark = std::get_if<bool>(call.arguments());
        if (dark == nullptr) {
          result->Error("bad_arguments", "setTitleBarDark expects a bool");
          return;
        }
        SetTitleBarDark(*dark);
        result->Success();
      });

  accent_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kAccentChannel,
          &flutter::StandardMethodCodec::GetInstance());
  accent_channel_->SetMethodCallHandler([](const auto& call, auto result) {
    if (call.method_name() == "read") {
      result->Success(ReadAccent());
    } else {
      result->NotImplemented();
    }
  });

  update_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "xplay/update",
          &flutter::StandardMethodCodec::GetInstance());
  update_channel_->SetMethodCallHandler([](const auto& call, auto result) {
    if (call.method_name() == "version") {
      result->Success(flutter::EncodableValue(std::string(FLUTTER_VERSION)));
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
  // Before the engine: the channel holds its messenger.
  window_channel_ = nullptr;
  accent_channel_ = nullptr;
  update_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Before the plugins, which may claim the message. Windows sends it for a new
  // accent and again while it fades in; the app ignores a colour it has.
  if (message == WM_DWMCOLORIZATIONCOLORCHANGED && accent_channel_) {
    accent_channel_->InvokeMethod(
        "changed", std::make_unique<flutter::EncodableValue>(ReadAccent()));
  }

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
    case WM_FONTCHANGE:
      // Guarded: the controller is gone between OnDestroy and the last
      // messages this window receives, and a font change arriving in that
      // window dereferenced null.
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
