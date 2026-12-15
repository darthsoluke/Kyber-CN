#include "flutter_window.h"

#include <optional>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <shellapi.h>

#include "resource.h"

namespace {
constexpr UINT kTrayEvent = WM_APP + 82;
const UINT kTaskbarCreated = RegisterWindowMessageW(L"TaskbarCreated");

bool ShowTrayIcon(HWND hwnd) {
  NOTIFYICONDATAW icon{};
  icon.cbSize = sizeof(icon);
  icon.hWnd = hwnd;
  icon.uID = IDI_APP_ICON;
  icon.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  icon.uCallbackMessage = kTrayEvent;
  icon.hIcon = LoadIconW(GetModuleHandle(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
  wcscpy_s(icon.szTip, L"KyberCN");
  return icon.hIcon && Shell_NotifyIconW(NIM_ADD, &icon);
}

void RemoveTrayIcon(HWND hwnd) {
  NOTIFYICONDATAW icon{};
  icon.cbSize = sizeof(icon);
  icon.hWnd = hwnd;
  icon.uID = IDI_APP_ICON;
  Shell_NotifyIconW(NIM_DELETE, &icon);
}
}  // namespace

#include "flutter/generated_plugin_registrant.h"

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
  flutter::MethodChannel<flutter::EncodableValue> tray(
      flutter_controller_->engine()->messenger(), "kybercn/tray",
      &flutter::StandardMethodCodec::GetInstance());
  tray.SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() != "minimize") {
      result->NotImplemented();
      return;
    }
    const HWND hwnd = GetHandle();
    if (!hwnd || !ShowTrayIcon(hwnd)) {
      result->Error("tray_unavailable");
      return;
    }
    in_tray_ = true;
    ShowWindow(hwnd, SW_HIDE);
    result->Success();
  });
  return true;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (in_tray_) {
    if (message == WM_DESTROY || (message == WM_SHOWWINDOW && wparam)) {
      in_tray_ = false;
      RemoveTrayIcon(hwnd);
    } else if (message == kTrayEvent &&
               (lparam == WM_LBUTTONUP || lparam == WM_RBUTTONUP)) {
      ShowWindow(hwnd, SW_SHOW);
      SetForegroundWindow(hwnd);
      return 0;
    } else if (message == kTaskbarCreated && !ShowTrayIcon(hwnd)) {
      ShowWindow(hwnd, SW_SHOW);
    }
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
