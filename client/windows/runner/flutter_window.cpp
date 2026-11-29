#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <optional>
#include <shellapi.h>
#include <string>

#include "flutter/generated_plugin_registrant.h"
#include "taskbar_badge.h"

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

  const flutter::MethodChannel badge_channel(
      flutter_controller_->engine()->messenger(), "bb/desktop_badge",
      &flutter::StandardMethodCodec::GetInstance());
  badge_channel.SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() != "setCount") {
      result->NotImplemented();
      return;
    }
    const auto* arguments = call.arguments();
    const auto* small = arguments ? std::get_if<int32_t>(arguments) : nullptr;
    const auto* large = arguments ? std::get_if<int64_t>(arguments) : nullptr;
    if ((!small && !large) || (small ? *small : *large) < 0) {
      result->Error("invalid_count", "Expected a non-negative integer.");
      return;
    }
    badge_count_ = small ? *small : *large;
    if (taskbar_button_ready_ &&
        FAILED(ApplyTaskbarBadge(GetHandle(), badge_count_))) {
      result->Error("badge_failed", "Could not update the taskbar overlay.");
      return;
    }
    result->Success();
  });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
    // Acknowledges that the new payload rendered before the updater commits.
    int argc = 0;
    LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (argv) {
      const std::wstring prefix = L"--bb-update-ready=Local\\BBUpdate-";
      for (int i = 1; i < argc; ++i) {
        const std::wstring arg(argv[i]);
        if (arg.rfind(prefix, 0) == 0 && arg.size() == prefix.size() + 32) {
          const auto name = arg.substr(std::wstring(L"--bb-update-ready=").size());
          HANDLE event = OpenEventW(EVENT_MODIFY_STATE, FALSE, name.c_str());
          if (event) { SetEvent(event); CloseHandle(event); }
        }
      }
      LocalFree(argv);
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  taskbar_button_ready_ = false;
  badge_count_ = 0;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Explorer sends this for the initial button and after a taskbar restart.
  if (taskbar_button_created_ && message == taskbar_button_created_) {
    taskbar_button_ready_ = true;
    if (badge_count_ > 0) {
      ApplyTaskbarBadge(hwnd, badge_count_);
    }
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
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
