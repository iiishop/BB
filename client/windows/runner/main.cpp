#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <filesystem>

#include "flutter_window.h"
#include "notification_probe.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  if (FAILED(::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) {
    return EXIT_FAILURE;
  }

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  if (!command_line_arguments.empty()) {
    HRESULT probe_result = E_INVALIDARG;
    const std::string& command = command_line_arguments.front();
    if (command == "--bb-toast-probe-register") {
      probe_result = EnsureToastProbeRegistration();
    } else if (command == "--bb-toast-probe-verify") {
      probe_result = VerifyToastProbeRegistration();
    } else if (command == "--bb-toast-probe-show") {
      probe_result = EnsureToastProbeRegistration();
      if (SUCCEEDED(probe_result)) probe_result = ShowToastProbe();
    } else if (command == "--bb-toast-probe-decode") {
      command_line_arguments.erase(command_line_arguments.begin());
      probe_result = IsToastProbeActivation(command_line_arguments) ? S_OK : E_FAIL;
    } else if (command != "--bb-toast-probe-activated") {
      probe_result = S_FALSE;
    } else if (IsToastProbeActivation(command_line_arguments)) {
      probe_result = S_FALSE;
    }
    if (probe_result != S_FALSE) {
      if (FAILED(probe_result)) {
        fwprintf(stderr, L"BB Toast probe failed: 0x%08lX\n",
                 static_cast<unsigned long>(probe_result));
      }
      ::CoUninitialize();
      return SUCCEEDED(probe_result) ? EXIT_SUCCESS : EXIT_FAILURE;
    }
  }
  if (FAILED(EnsureToastProbeRegistration())) {
    ::OutputDebugStringW(L"BB Toast probe registration unavailable\n");
  }
  const bool toast_activation = IsToastProbeActivation(command_line_arguments);
  wchar_t module_path[32768];
  const DWORD path_length = GetModuleFileNameW(nullptr, module_path, ARRAYSIZE(module_path));
  if (path_length == 0 || path_length >= ARRAYSIZE(module_path)) {
    ::CoUninitialize();
    return EXIT_FAILURE;
  }
  const auto data_path = std::filesystem::path(module_path).parent_path() / L"data";
  flutter::DartProject project(data_path.wstring());
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1180, 780);
  if (!window.Create(toast_activation ? L"BB Notification Probe" : L"BB", origin, size)) {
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
