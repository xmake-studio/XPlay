#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <shobjidl.h>
#include <windows.h>

#include <cstdlib>

#include "flutter_window.h"
#include "updater.h"
#include "utils.h"

namespace {

// Brings the window of an XPlay that is already running to the front.
//
// Matched on the runner's window class and the title together: the class
// alone is shared by every Flutter app built from the stock runner.
void ActivateRunningInstance() {
  HWND existing = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"XPlay");
  if (existing == nullptr) return;
  if (::IsIconic(existing)) {
    ::ShowWindow(existing, SW_RESTORE);
  } else {
    ::ShowWindow(existing, SW_SHOW);
  }
  ::SetForegroundWindow(existing);
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // A newer copy of XPlay, started by the installed one to replace it.
  int argument_count = 0;
  wchar_t** arguments =
      ::CommandLineToArgvW(::GetCommandLineW(), &argument_count);
  if (arguments != nullptr) {
    if (argument_count == 4 &&
        ::wcscmp(arguments[1], L"--apply-update") == 0) {
      const int result =
          ApplyUpdate(arguments[2], ::wcstoul(arguments[3], nullptr, 10));
      ::LocalFree(arguments);
      return result;
    }
    ::LocalFree(arguments);
  }

  // One XPlay at a time. Two of them share one library database and one
  // download folder, fight over the media keys, and both play; and a second
  // launch is nearly always a click on a shortcut by someone who did not see
  // the first window. So a second launch hands over to the first and leaves.
  //
  // The mutex is released by Windows when the process exits, however it
  // exits, so a crash never leaves the app unable to start. On the normal path
  // it is never closed: it has to be held for as long as the process runs.
  HANDLE single_instance =
      ::CreateMutexW(nullptr, FALSE, L"Local\\XPlay.Player.SingleInstance");
  if (single_instance != nullptr &&
      ::GetLastError() == ERROR_ALREADY_EXISTS) {
    ActivateRunningInstance();
    ::CloseHandle(single_instance);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  // Gives the process an identity of its own. Without one, Windows groups the
  // window under the generic host identity and the media session in the volume
  // flyout is labelled "unknown app". Must be set before any UI is created.
  ::SetCurrentProcessExplicitAppUserModelID(L"XPlay.Player");

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"XPlay", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
