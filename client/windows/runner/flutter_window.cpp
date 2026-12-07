#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <optional>
#include <shellapi.h>
#include <string>
#include <utility>

#include "flutter/generated_plugin_registrant.h"
#include "taskbar_badge.h"
#include "notification_probe.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project, std::string activation)
    : project_(project), notification_activation_(std::move(activation)) {}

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
    const auto count = arguments ? arguments->TryGetLongValue() : std::nullopt;
    if (!count || *count < 0) {
      result->Error("invalid_count", "Expected a non-negative integer.");
      return;
    }
    badge_count_ = *count;
    if (taskbar_button_ready_ &&
        FAILED(ApplyTaskbarBadge(GetHandle(), badge_count_))) {
      result->Error("badge_failed", "Could not update the taskbar overlay.");
      return;
    }
    result->Success();
  });

  using flutter::EncodableValue;
  notification_channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      flutter_controller_->engine()->messenger(), "bb/os_notifications",
      &flutter::StandardMethodCodec::GetInstance());
  notification_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    HRESULT status = S_OK;
    const auto* args = call.arguments();
    const auto& method = call.method_name();
    if (method == "activatePending") {
      receives_activations_ = true;
      if (notification_activation_.empty()) result->Success();
      else result->Success(EncodableValue(std::exchange(notification_activation_, std::string())));
      return;
    }
    if (method == "reveal") {
      ShowWindow(GetHandle(), IsIconic(GetHandle()) ? SW_RESTORE : SW_SHOW);
      SetForegroundWindow(GetHandle());
    } else if (method == "attention" && args && std::holds_alternative<bool>(*args)) {
      const DWORD mode = std::get<bool>(*args) ? FLASHW_TRAY | FLASHW_TIMER : FLASHW_STOP;
      FLASHWINFO flags{sizeof(FLASHWINFO), GetHandle(), mode, 0, 0};
      FlashWindowEx(&flags);
    } else if (method == "cancel" && args && std::holds_alternative<std::string>(*args)) {
      status = CancelBbToast(std::get<std::string>(*args));
    } else if (method == "show" && args && std::holds_alternative<flutter::EncodableMap>(*args)) {
      const auto& map = std::get<flutter::EncodableMap>(*args);
      auto get = [&map](const char* key) -> const EncodableValue* {
        const auto value = map.find(EncodableValue(key));
        return value == map.end() ? nullptr : &value->second;
      };
      const auto* id = get("id");
      const auto* body = get("body");
      const auto* urgent = get("urgent");
      const auto* silent = get("silent");
      if (id && body && urgent && std::holds_alternative<std::string>(*id) &&
          std::holds_alternative<std::string>(*body) && std::holds_alternative<bool>(*urgent)) {
        status = ShowBbToast(std::get<std::string>(*id), std::get<std::string>(*body),
            std::get<bool>(*urgent), silent && std::holds_alternative<bool>(*silent) && std::get<bool>(*silent));
      } else status = E_INVALIDARG;
    } else {
      result->NotImplemented();
      return;
    }
    if (SUCCEEDED(status)) result->Success();
    else result->Error("notification_unavailable");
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
  notification_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_COPYDATA) {
    const auto* copy = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
    if (copy && copy->dwData == kBbNotificationCopyData && copy->lpData && copy->cbData < 96) {
      const std::string id(static_cast<const char*>(copy->lpData), copy->cbData);
      if (IsBbNotificationId(id)) {
        if (notification_channel_ && receives_activations_) {
          notification_channel_->InvokeMethod("activate", std::make_unique<flutter::EncodableValue>(id));
        } else {
          notification_activation_ = id;
        }
        return TRUE;
      }
    }
  }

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
