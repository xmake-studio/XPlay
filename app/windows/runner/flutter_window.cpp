#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <optional>

#include "flutter/generated_plugin_registrant.h"

namespace {

// Channel the app uses to tell the native frame what its theme resolved to.
constexpr const char kWindowChannel[] = "xplay/window";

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
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Keep the engine's accessibility bridge switched off.
  //
  // WM_GETOBJECT is how a UI Automation client — Narrator, Voice Access, some
  // input and overlay tools, and Windows itself in places — asks a window for
  // its accessibility tree. Answering it is what makes the engine start
  // building one, and the Windows embedder's bridge then crashes on a null
  // dereference (`this + 0x48`) whenever the tree changes shape: a list
  // emptied by a search, a dialog closed, the full player dismissed, a theme
  // swapped. Ten crash dumps from one session all fault on the identical
  // instruction inside flutter_windows.dll, in both the debug and the release
  // engine, each one immediately after
  // `Failed to update ui::AXTree` appears on the console.
  //
  // Declining the message keeps the bridge dormant, which is the difference
  // between an app that closes itself several times an hour and one that does
  // not. The cost is real and worth stating plainly: XPlay is invisible to
  // screen readers while this is here. It is a workaround for an engine bug,
  // not a decision about accessibility — delete it and rebuild once the
  // upstream fix lands, and the tests will not notice either way.
  if (message == WM_GETOBJECT) {
    return 0;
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
