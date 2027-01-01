#include "tray_menu.h"

#include <commctrl.h>
#include <flutter/standard_method_codec.h>
#include <flutter_windows.h>
#include <shellapi.h>

#include <algorithm>

#include "resource.h"
#include "tray_menu_renderer.h"

namespace {
using namespace TrayMenuLayout;
constexpr wchar_t kWindowClass[] = L"BangumiToday.TrayMenu";
constexpr UINT kTrayCallback = WM_APP + 0x3B1;
constexpr UINT kTrayId = IDI_TRAY_ICON;
constexpr const char* kActions[] = {"open_bmf", "open_download", "show_main",
                                  "exit_app"};
}  // namespace

TrayMenu::TrayMenu(HWND owner, flutter::BinaryMessenger* messenger)
    : owner_(owner), renderer_(std::make_unique<TrayMenuRenderer>()) {
  channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "bangumi_today/tray_menu",
          &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() == "installIcon") {
      Hide();
      if (InstallIcon()) {
        icon_enabled_ = true;
        result->Success();
      } else {
        result->Error("tray_icon_failed", "Could not install the tray icon.");
      }
    } else if (call.method_name() == "removeIcon") {
      Hide();
      RemoveIcon();
      result->Success();
    } else if (call.method_name() == "show") {
      if (Show()) {
        result->Success();
      } else {
        result->Error("tray_menu_failed", "Could not open the tray menu.");
      }
    } else if (call.method_name() == "hide") {
      Hide();
      result->Success();
    } else {
      result->NotImplemented();
    }
  });
}

TrayMenu::~TrayMenu() {
  channel_->SetMethodCallHandler(nullptr);
  RemoveIcon();
  Hide();
  renderer_.reset();
  if (window_) DestroyWindow(window_);
}

// The runner already pumps messages on the platform thread, even when hidden.
// Keep the same owner/id across Dart hot restarts.
bool TrayMenu::InstallIcon() {
  NOTIFYICONDATAW icon{};
  icon.cbSize = sizeof(icon);
  icon.hWnd = owner_;
  icon.uID = kTrayId;
  icon.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  icon.uCallbackMessage = kTrayCallback;
  wcscpy_s(icon.szTip, L"BangumiToday");
  icon.hIcon = static_cast<HICON>(LoadImageW(
      GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_TRAY_ICON), IMAGE_ICON,
      GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), 0));
  if (!icon.hIcon) return false;
  const bool installed =
      (icon_enabled_ && Shell_NotifyIconW(NIM_MODIFY, &icon)) ||
      Shell_NotifyIconW(NIM_ADD, &icon);
  DestroyIcon(icon.hIcon);
  return installed;
}

void TrayMenu::RemoveIcon() {
  if (!icon_enabled_) return;
  icon_enabled_ = false;
  NOTIFYICONDATAW icon{};
  icon.cbSize = sizeof(icon);
  icon.hWnd = owner_;
  icon.uID = kTrayId;
  Shell_NotifyIconW(NIM_DELETE, &icon);
}

bool TrayMenu::HandleMessage(UINT message, WPARAM wparam, LPARAM lparam) {
  if (!icon_enabled_) return false;
  if (taskbar_created_ && message == taskbar_created_) {
    if (!InstallIcon()) {
      channel_->InvokeMethod("iconLost", nullptr);
    }
    return false;  // Other plugins also need this broadcast.
  }
  if (message != kTrayCallback || wparam != kTrayId) return false;
  switch (lparam) {
    case WM_LBUTTONUP:
      channel_->InvokeMethod("click", nullptr);
      break;
    case WM_LBUTTONDBLCLK:
      channel_->InvokeMethod("doubleClick", nullptr);
      break;
    case WM_RBUTTONUP:
      channel_->InvokeMethod("rightClick", nullptr);
      break;
  }
  return true;
}

bool TrayMenu::Show() {
  Hide();
  POINT cursor{};
  if (!GetCursorPos(&cursor)) return false;
  const HMONITOR monitor = MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST);
  MONITORINFO info{sizeof(info)};
  if (!GetMonitorInfoW(monitor, &info)) return false;
  const UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  const auto px = [dpi](int dip) { return MulDiv(dip, dpi, 96); };
  if (!window_) {
    INITCOMMONCONTROLSEX controls{sizeof(controls), ICC_WIN95_CLASSES};
    if (!InitCommonControlsEx(&controls)) return false;
    WNDCLASSW type{};
    type.lpfnWndProc = WindowProc;
    type.hInstance = GetModuleHandleW(nullptr);
    type.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    type.lpszClassName = kWindowClass;
    if (!RegisterClassW(&type) &&
        GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;
    // Keep the foreground on a single Composition surface, as in Hasu.
    // DWM supplies Mica Alt and the frame; Composition draws the controls.
    window_ = CreateWindowExW(
        WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOREDIRECTIONBITMAP,
        kWindowClass, L"BangumiToday", WS_POPUP | WS_THICKFRAME | WS_CLIPCHILDREN,
        cursor.x, cursor.y, 1, 1, nullptr, nullptr, GetModuleHandleW(nullptr), this);
    if (!window_) return false;
    for (int i = 0; i < 4; ++i) {
      buttons_[i] = CreateWindowW(
          L"BUTTON", Label(i), WS_CHILD | WS_VISIBLE | BS_OWNERDRAW,
          0, 0, 0, 0, window_,
          reinterpret_cast<HMENU>(static_cast<INT_PTR>(i + 1)),
          GetModuleHandleW(nullptr), nullptr);
      if (!buttons_[i] ||
          !SetWindowSubclass(buttons_[i], ButtonProc, static_cast<UINT_PTR>(i),
                               reinterpret_cast<DWORD_PTR>(this))) {
        DestroyWindow(window_);
        window_ = nullptr;
        return false;
      }
    }
  }
  const int width = px(kWidth);
  const int height = px(kHeight);
  // Leave a visible gap from the tray trigger, including its icon bounds.
  const int clearance = px(20);
  int x = cursor.x - width / 2;
  int y = cursor.y - height - clearance;
  if (y < info.rcWork.top) y = cursor.y + clearance;
  x = std::clamp(x, static_cast<int>(info.rcWork.left),
                 std::max(static_cast<int>(info.rcWork.left),
                            static_cast<int>(info.rcWork.right) - width));
  y = std::clamp(y, static_cast<int>(info.rcWork.top),
                 std::max(static_cast<int>(info.rcWork.top),
                            static_cast<int>(info.rcWork.bottom) - height));
  // Moving to another monitor can synchronously send WM_DPICHANGED.
  positioning_ = true;
  SetWindowPos(window_, HWND_TOPMOST, x, y, width, height, SWP_NOACTIVATE);
  positioning_ = false;
  for (int i = 0; i < 4; ++i) {
    const auto bounds = ButtonBounds(i, dpi);
    SetWindowPos(buttons_[i], nullptr, bounds.left, bounds.top,
                   bounds.right - bounds.left, bounds.bottom - bounds.top,
                   SWP_NOZORDER | SWP_NOACTIVATE);
  }
  if (!renderer_->Initialize(window_, dpi) ||
      !renderer_->Draw(hovered_, pressed_)) {
    Hide();
    return false;
  }
  ShowWindow(window_, SW_SHOWNOACTIVATE);
  if (!SetForegroundWindow(window_)) {
    Hide();
    return false;
  }
  return true;
}

void TrayMenu::Hide() {
  const HWND captured = GetCapture();
  for (int i = 0; i < 4; ++i) {
    if (captured && captured == buttons_[i]) ReleaseCapture();
    hovered_[i] = false;
    pressed_[i] = false;
  }
  if (window_) ShowWindow(window_, SW_HIDE);
}

void TrayMenu::Draw() {
  if (renderer_ && !renderer_->Draw(hovered_, pressed_)) Hide();
}

LRESULT CALLBACK TrayMenu::ButtonProc(HWND window, UINT message, WPARAM wparam,
                                      LPARAM lparam, UINT_PTR id,
                                      DWORD_PTR data) {
  auto* menu = reinterpret_cast<TrayMenu*>(data);
  const int action = static_cast<int>(id);
  switch (message) {
    case WM_ERASEBKGND:
      return 1;
    case WM_LBUTTONDOWN:
    case WM_LBUTTONDBLCLK:
      // Preserve mouse-only activation; native BUTTON would take focus here.
      SetCapture(window);
      menu->pressed_[action] = true;
      InvalidateRect(menu->window_, nullptr, FALSE);
      return 0;
    case WM_LBUTTONUP:
      if (GetCapture() == window) {
        POINT cursor{};
        GetCursorPos(&cursor);
        RECT bounds{};
        GetWindowRect(window, &bounds);
        const bool activate = PtInRect(&bounds, cursor) != FALSE;
        menu->pressed_[action] = false;
        InvalidateRect(menu->window_, nullptr, FALSE);
        ReleaseCapture();
        if (activate) {
          SendMessageW(GetParent(window), WM_COMMAND,
              MAKEWPARAM(GetDlgCtrlID(window), BN_CLICKED),
              reinterpret_cast<LPARAM>(window));
        }
      }
      return 0;
    case WM_CAPTURECHANGED:
      if (menu->pressed_[action]) {
        menu->pressed_[action] = false;
        InvalidateRect(menu->window_, nullptr, FALSE);
      }
      return 0;
    case WM_MOUSEMOVE: {
      POINT cursor{};
      GetCursorPos(&cursor);
      RECT bounds{};
      GetWindowRect(window, &bounds);
      const bool hovered = PtInRect(&bounds, cursor) != FALSE;
      bool changed = menu->hovered_[action] != hovered;
      if (changed) {
        menu->hovered_[action] = hovered;
        if (hovered) {
          TRACKMOUSEEVENT tracking{sizeof(tracking), TME_LEAVE, window, 0};
          TrackMouseEvent(&tracking);
        }
      }
      if (GetCapture() == window) {
        changed |= menu->pressed_[action] != hovered;
        menu->pressed_[action] = hovered;
      }
      if (changed) InvalidateRect(menu->window_, nullptr, FALSE);
      return 0;
    }
    case WM_MOUSELEAVE:
      if (menu->hovered_[action]) {
        menu->hovered_[action] = false;
        InvalidateRect(menu->window_, nullptr, FALSE);
      }
      return 0;
    case WM_KEYDOWN:
    case WM_KEYUP:
    case WM_CHAR:
      return 0;
    case WM_NCDESTROY:
      RemoveWindowSubclass(window, ButtonProc, id);
      break;
  }
  return DefSubclassProc(window, message, wparam, lparam);
}

LRESULT CALLBACK TrayMenu::WindowProc(HWND window, UINT message, WPARAM wparam,
                                      LPARAM lparam) {
  auto* menu = reinterpret_cast<TrayMenu*>(GetWindowLongPtrW(window, GWLP_USERDATA));
  if (message == WM_NCCREATE) {
    menu = static_cast<TrayMenu*>(
        reinterpret_cast<CREATESTRUCTW*>(lparam)->lpCreateParams);
    SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(menu));
  }
  if (!menu) return DefWindowProcW(window, message, wparam, lparam);
  switch (message) {
    case WM_NCCALCSIZE:
      // Keep the DWM backdrop/shadow, with no resize border in the UI.
      if (wparam) return 0;
      break;
    case WM_NCHITTEST:
      return HTCLIENT;
    case WM_ERASEBKGND:
      return 1;
    case WM_PAINT: {
      PAINTSTRUCT paint{};
      BeginPaint(window, &paint);
      EndPaint(window, &paint);
      menu->Draw();
      return 0;
    }
    case WM_DRAWITEM:
      // GDI never paints a child rectangle over the Composition surface.
      menu->Draw();
      return TRUE;
    case WM_ACTIVATE:
      if (LOWORD(wparam) == WA_INACTIVE) menu->Hide();
      return 0;
    case WM_KEYDOWN:
      // Native popup shortcut: Esc dismisses; controls remain mouse-only.
      if (wparam == VK_ESCAPE) menu->Hide();
      return 0;
    case WM_SETTINGCHANGE:
    case WM_THEMECHANGED:
    case WM_SYSCOLORCHANGE:
    case WM_DWMCOMPOSITIONCHANGED:
      if (menu->renderer_) menu->renderer_->UpdateMaterial();
      InvalidateRect(window, nullptr, FALSE);
      return 0;
    case WM_CLOSE:
    case WM_DISPLAYCHANGE:
      menu->Hide();
      return 0;
    case WM_DPICHANGED:
      if (!menu->positioning_) menu->Hide();
      return 0;
    case WM_COMMAND: {
      const int action = LOWORD(wparam) - 1;
      if (lparam && HIWORD(wparam) == BN_CLICKED && action >= 0 && action < 4) {
        menu->Hide();
        menu->channel_->InvokeMethod(
            "action", std::make_unique<flutter::EncodableValue>(kActions[action]));
      }
      return 0;
    }
  }
  return DefWindowProcW(window, message, wparam, lparam);
}
