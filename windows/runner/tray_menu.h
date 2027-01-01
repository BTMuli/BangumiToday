#ifndef RUNNER_TRAY_MENU_H_
#define RUNNER_TRAY_MENU_H_

#include <flutter/binary_messenger.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>

class TrayMenuRenderer;

// A lightweight native popup; opening the tray never starts another engine.
class TrayMenu {
 public:
  TrayMenu(HWND owner, flutter::BinaryMessenger* messenger);
  ~TrayMenu();
  bool HandleMessage(UINT message, WPARAM wparam, LPARAM lparam);

 private:
  static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wparam,
                                     LPARAM lparam);
  static LRESULT CALLBACK ButtonProc(HWND window, UINT message, WPARAM wparam,
                                     LPARAM lparam, UINT_PTR id,
                                     DWORD_PTR data);
  bool InstallIcon();
  void RemoveIcon();
  bool Show();
  void Hide();
  void Draw();

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  const HWND owner_;
  const UINT taskbar_created_ = RegisterWindowMessageW(L"TaskbarCreated");
  bool icon_enabled_ = false;
  HWND window_ = nullptr;
  HWND buttons_[4] = {};
  std::unique_ptr<TrayMenuRenderer> renderer_;
  bool hovered_[4] = {};
  bool pressed_[4] = {};
  bool positioning_ = false;
};

#endif  // RUNNER_TRAY_MENU_H_
