#ifndef RUNNER_TRAY_MENU_RENDERER_H_
#define RUNNER_TRAY_MENU_RENDERER_H_

#include <windows.h>

#include <memory>

// Compact Fluent flyout: full-width heading/navigation/footer surface bands.
// DWM supplies Mica Alt, outside shadow and a theme-aware window border.
namespace TrayMenuLayout {
constexpr int kWidth = 216;
constexpr int kHeader = 56;
constexpr int kRow = 36;
constexpr int kFooter = 56;
constexpr int kHeight = kHeader + 2 * kRow + kFooter;
RECT ButtonBounds(int index, UINT dpi);
const wchar_t* Label(int index);
}  // namespace TrayMenuLayout

class TrayMenuRenderer {
 public:
  TrayMenuRenderer();
  ~TrayMenuRenderer();
  bool Initialize(HWND window, UINT dpi);
  void UpdateMaterial();
  bool Draw(const bool (&hovered)[4], const bool (&pressed)[4]);

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_TRAY_MENU_RENDERER_H_
