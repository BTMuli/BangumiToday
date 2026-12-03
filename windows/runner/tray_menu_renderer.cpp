// Rendering references Hasu's Composition/D2D surface and WIC icon conversion.
// The material, geometry and control states follow Fluent Design.
// Native child buttons supply hit testing and accessibility only.
#include "tray_menu_renderer.h"

#include <d2d1_1.h>
#include <d3d11.h>
#include <dispatcherqueue.h>
#include <dwmapi.h>
#include <dwrite.h>
#include <wincodec.h>
#include <windows.ui.composition.interop.h>


#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Graphics.DirectX.h>
#include <winrt/Windows.System.h>
#include <winrt/Windows.UI.Composition.Desktop.h>

#include "resource.h"

namespace {
using namespace TrayMenuLayout;
using namespace winrt::Windows::Foundation;
using namespace winrt::Windows::UI::Composition;
constexpr float kRadius = 8.0f;
constexpr wchar_t kGlyphs[] = {L'\uE728', L'\uE896', L'\uE80F', L'\uE7E8'};
constexpr const wchar_t* kLabels[] = {L"BMF", L"\u4e0b\u8f7d",
                                     L"\u4e3b\u7a97\u53e3",
                                     L"\u9000\u51fa\u5e94\u7528"};

D2D1_RECT_F ButtonRect(int index) {
  if (index < 2) {
    const float top = static_cast<float>(kHeader + index * kRow);
    return D2D1::RectF(0, top, kWidth, top + kRow);
  }
  constexpr float width = kWidth / 2.0f;
  const float left = (index - 2) * width;
  return D2D1::RectF(left, kHeader + 2 * kRow, left + width, kHeight);
}

}  // namespace

RECT TrayMenuLayout::ButtonBounds(int index, UINT dpi) {
  const auto bounds = ButtonRect(index);
  const auto px = [dpi](float dip) {
    return MulDiv(static_cast<int>(dip), dpi, 96);
  };
  return {px(bounds.left), px(bounds.top), px(bounds.right), px(bounds.bottom)};
}

const wchar_t* TrayMenuLayout::Label(int index) { return kLabels[index]; }

struct TrayMenuRenderer::Impl {
  HWND window = nullptr;
  UINT dpi = 0;
  bool apartment_initialized = false;
  winrt::Windows::System::DispatcherQueueController queue{nullptr};
  Compositor compositor{nullptr};
  Desktop::DesktopWindowTarget target{nullptr};
  bool mica_enabled = false;
  CompositionDrawingSurface surface{nullptr};
  winrt::com_ptr<IWICFormatConverter> icon_pixels;
  winrt::com_ptr<ID2D1Bitmap> icon_bitmap;
  winrt::com_ptr<IDWriteTextFormat> heading, label, footer_label, icon;

  ~Impl() {
    Reset();
    if (queue) {
      // As in Hasu, drain the owned dispatcher before leaving the apartment.
      // Preserve WM_QUIT if this runs while the main window is being destroyed.
      bool quit = false;
      int quit_code = 0;
      try {
        const auto shutdown = queue.ShutdownQueueAsync();
        const ULONGLONG deadline = GetTickCount64() + 2000;
        while (shutdown.Status() ==
                   winrt::Windows::Foundation::AsyncStatus::Started &&
               GetTickCount64() < deadline) {
          MsgWaitForMultipleObjectsEx(0, nullptr, 20, QS_ALLINPUT,
                                       MWMO_INPUTAVAILABLE);
          MSG message{};
          while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
            if (message.message == WM_QUIT) {
              quit = true;
              quit_code = static_cast<int>(message.wParam);
            } else {
              TranslateMessage(&message);
              DispatchMessageW(&message);
            }
          }
        }
      } catch (const winrt::hresult_error& error) {
        OutputDebugStringW(error.message().c_str());
      }
      queue = nullptr;
      if (quit) PostQuitMessage(quit_code);
    }
    if (apartment_initialized) winrt::uninit_apartment();
  }

  void Reset() noexcept {
    window = nullptr;
    mica_enabled = false;
    icon_bitmap = nullptr;
    icon_pixels = nullptr;
    surface = nullptr;
    if (target) {
      try { target.Close(); } catch (const winrt::hresult_error&) {}
    }
    target = nullptr;
    if (compositor) {
      try { compositor.Close(); } catch (const winrt::hresult_error&) {}
    }
    compositor = nullptr;
  }

  void UpdateMaterial(HWND hwnd) noexcept {
    const BOOL dark = TRUE;
    DwmSetWindowAttribute(hwnd, 20, &dark, sizeof(dark));
    // DWMSBT_MAINWINDOW is the native Mica backdrop (Windows 11 22H2+).
    constexpr DWORD kSystemBackdrop = 38;
    constexpr int kMica = 2;
    mica_enabled = SUCCEEDED(DwmSetWindowAttribute(
        hwnd, kSystemBackdrop, &kMica, sizeof(kMica)));
    if (!mica_enabled) {
      // Use the same original Windows 11 Mica attribute as flutter_acrylic.
      constexpr DWORD kLegacyMica = 1029;
      const BOOL enable = TRUE;
      mica_enabled = SUCCEEDED(DwmSetWindowAttribute(
          hwnd, kLegacyMica, &enable, sizeof(enable)));
    }
    constexpr DWORD kCornerPreference = 33;
    constexpr DWORD kRound = 2;
    DwmSetWindowAttribute(hwnd, kCornerPreference, &kRound, sizeof(kRound));
    const COLORREF border = RGB(66, 66, 66);
    DwmSetWindowAttribute(hwnd, 34, &border, sizeof(border));
    const MARGINS margins{-1, -1, -1, -1};
    DwmExtendFrameIntoClientArea(hwnd, &margins);
  }

  void Initialize(HWND hwnd, UINT new_dpi) {
    if (window == hwnd && dpi == new_dpi) {
      UpdateMaterial(hwnd);
      return;
    }
    Reset();
    UpdateMaterial(hwnd);
    if (!apartment_initialized) {
      winrt::init_apartment(winrt::apartment_type::single_threaded);
      apartment_initialized = true;
    }
    if (!winrt::Windows::System::DispatcherQueue::GetForCurrentThread()) {
      const DispatcherQueueOptions options{
          sizeof(options), DQTYPE_THREAD_CURRENT, DQTAT_COM_STA};
      winrt::check_hresult(CreateDispatcherQueueController(
          options, reinterpret_cast<ABI::Windows::System::IDispatcherQueueController**>(
                       winrt::put_abi(queue))));
    }
    dpi = new_dpi;
    compositor = Compositor();
    winrt::check_hresult(compositor.as<
        ABI::Windows::UI::Composition::Desktop::ICompositorDesktopInterop>()
        ->CreateDesktopWindowTarget(hwnd, TRUE, reinterpret_cast<
            ABI::Windows::UI::Composition::Desktop::IDesktopWindowTarget**>(
                winrt::put_abi(target))));
    const auto root = compositor.CreateContainerVisual();
    const float scale = dpi / 96.0f;
    root.Scale({scale, scale, 1});
    const winrt::Windows::Foundation::Numerics::float2 size{kWidth, kHeight};
    root.Size(size);
    target.Root(root);
    const auto geometry = compositor.CreateRoundedRectangleGeometry();
    geometry.Size(size);
    geometry.CornerRadius({kRadius, kRadius});

    winrt::com_ptr<ID3D11Device> d3d;
    auto result = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
        D3D11_CREATE_DEVICE_BGRA_SUPPORT, nullptr, 0, D3D11_SDK_VERSION,
        d3d.put(), nullptr, nullptr);
    if (FAILED(result)) {
      winrt::check_hresult(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_WARP,
          nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT, nullptr, 0,
          D3D11_SDK_VERSION, d3d.put(), nullptr, nullptr));
    }
    winrt::com_ptr<ID2D1Device> d2d;
    winrt::check_hresult(D2D1CreateDevice(d3d.as<IDXGIDevice>().get(), nullptr,
                                         d2d.put()));
    CompositionGraphicsDevice graphics{nullptr};
    winrt::check_hresult(compositor.as<
        ABI::Windows::UI::Composition::ICompositorInterop>()->CreateGraphicsDevice(
            d2d.get(), reinterpret_cast<
                ABI::Windows::UI::Composition::ICompositionGraphicsDevice**>(
                    winrt::put_abi(graphics))));
    surface = graphics.CreateDrawingSurface(
        {static_cast<float>(MulDiv(kWidth, dpi, 96)),
         static_cast<float>(MulDiv(kHeight, dpi, 96))},
        winrt::Windows::Graphics::DirectX::DirectXPixelFormat::B8G8R8A8UIntNormalized,
        winrt::Windows::Graphics::DirectX::DirectXAlphaMode::Premultiplied);
    const auto foreground = compositor.CreateSpriteVisual();
    foreground.Size(size);
    foreground.Brush(compositor.CreateSurfaceBrush(surface));
    foreground.Clip(compositor.CreateGeometricClip(geometry));
    root.Children().InsertAtTop(foreground);

    winrt::com_ptr<IDWriteFactory> fonts;
    winrt::check_hresult(DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED,
        __uuidof(IDWriteFactory), reinterpret_cast<::IUnknown**>(fonts.put())));
    const auto format = [&](const wchar_t* family, DWRITE_FONT_WEIGHT weight,
                             float font_size, bool centered) {
      winrt::com_ptr<IDWriteTextFormat> text;
      winrt::check_hresult(fonts->CreateTextFormat(family, nullptr, weight,
          DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, font_size,
          L"zh-CN", text.put()));
      text->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
      text->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
      if (centered) text->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_CENTER);
      return text;
    };
    heading = format(L"Segoe UI Variable Text", DWRITE_FONT_WEIGHT_SEMI_BOLD,
                       14, false);
    label = format(L"Segoe UI Variable Text", DWRITE_FONT_WEIGHT_NORMAL, 13, false);
    footer_label = format(L"Segoe UI Variable Text", DWRITE_FONT_WEIGHT_NORMAL,
                            12, true);
    icon = format(L"Segoe Fluent Icons", DWRITE_FONT_WEIGHT_NORMAL, 16, true);

    // The GDI+ HICON constructor loses 32-bit alpha. Use Hasu's WIC conversion
    // directly, and keep a premultiplied bitmap for the Composition surface.
    const int icon_size = MulDiv(24, dpi, 96);
    const auto app_icon = static_cast<HICON>(LoadImageW(GetModuleHandleW(nullptr),
        MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON, icon_size, icon_size, 0));
    if (app_icon) {
      try {
        winrt::com_ptr<IWICImagingFactory> factory;
        winrt::check_hresult(CoCreateInstance(CLSID_WICImagingFactory, nullptr,
            CLSCTX_INPROC_SERVER, IID_PPV_ARGS(factory.put())));
        winrt::com_ptr<IWICBitmap> bitmap;
        winrt::check_hresult(factory->CreateBitmapFromHICON(app_icon, bitmap.put()));
        winrt::check_hresult(factory->CreateFormatConverter(icon_pixels.put()));
        winrt::check_hresult(icon_pixels->Initialize(bitmap.get(),
            GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone, nullptr, 0,
            WICBitmapPaletteTypeCustom));
      } catch (...) {
        DestroyIcon(app_icon);
        throw;
      }
      DestroyIcon(app_icon);
    }
    window = hwnd;
  }

  void Draw(const bool (&hovered)[4], const bool (&pressed)[4]);
};

void TrayMenuRenderer::Impl::Draw(const bool (&hovered)[4],
                                  const bool (&pressed)[4]) {
  const auto painter = surface.as<
      ABI::Windows::UI::Composition::ICompositionDrawingSurfaceInterop>();
  winrt::com_ptr<ID2D1DeviceContext> dc;
  POINT offset{};
  winrt::check_hresult(painter->BeginDraw(nullptr, __uuidof(ID2D1DeviceContext),
                                         dc.put_void(), &offset));
  try {
    const float scale = dpi / 96.0f;
    dc->SetDpi(96, 96);
    dc->SetTransform(D2D1::Matrix3x2F::Scale(scale, scale) *
        D2D1::Matrix3x2F::Translation(static_cast<float>(offset.x),
                                     static_cast<float>(offset.y)));
    dc->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
    dc->Clear(D2D1::ColorF(0, 0.0f));
    winrt::com_ptr<ID2D1SolidColorBrush> brush;
    winrt::check_hresult(dc->CreateSolidColorBrush(
        D2D1::ColorF(0xffffff), brush.put()));
    const auto panel = D2D1::RoundedRect(
        D2D1::RectF(0, 0, kWidth, kHeight), kRadius, kRadius);
    if (!mica_enabled) {
      // Unsupported systems retain a solid Fluent surface.
      brush->SetColor(D2D1::ColorF(0x202020));
      dc->FillRoundedRectangle(panel, brush.get());
    }

    // Match the reference's three full-width bands: header/footer share one
    // tone, with a darker navigation section and no horizontal separators.
    // The translucent overlays preserve the system Mica underneath.
    brush->SetColor(D2D1::ColorF(0xffffff, 0.10f));
    dc->FillRectangle(D2D1::RectF(0, 0, kWidth, kHeader), brush.get());
    dc->FillRectangle(D2D1::RectF(0, kHeader + 2 * kRow, kWidth, kHeight),
                         brush.get());
    brush->SetColor(D2D1::ColorF(0xffffff, 0.075f));
    dc->FillRectangle(D2D1::RectF(0, kHeader, kWidth, kHeader + 2 * kRow),
                         brush.get());

    const auto text = [&](const wchar_t* value, UINT32 length,
                           IDWriteTextFormat* format, D2D1_RECT_F bounds) {
      brush->SetColor(D2D1::ColorF(0xf5f5f5));
      dc->DrawText(value, length, format, bounds, brush.get(),
                     D2D1_DRAW_TEXT_OPTIONS_CLIP);
    };
    if (icon_pixels && !icon_bitmap) {
      winrt::check_hresult(dc->CreateBitmapFromWicBitmap(
          icon_pixels.get(), nullptr, icon_bitmap.put()));
    }
    if (icon_bitmap) {
      dc->DrawBitmap(icon_bitmap.get(), D2D1::RectF(12, 12, 36, 36), 1.0f,
                       D2D1_BITMAP_INTERPOLATION_MODE_LINEAR);
    }
    text(L"BangumiToday", 12, heading.get(),
           D2D1::RectF(icon_bitmap ? 48.0f : 12.0f, 0, kWidth - 12, kHeader));
    for (int i = 0; i < 4; ++i) {
      const auto bounds = ButtonRect(i);
      const int state = pressed[i] ? 2 : hovered[i] ? 1 : 0;
      const bool footer = i >= 2;
      if (state) {
        brush->SetColor(D2D1::ColorF(0xffffff, state == 2 ? 0.035f : 0.065f));
        dc->FillRectangle(bounds, brush.get());
      }
      if (!footer) {
        text(&kGlyphs[i], 1, icon.get(),
               D2D1::RectF(12, bounds.top, 36, bounds.bottom));
        text(kLabels[i], static_cast<UINT32>(wcslen(kLabels[i])), label.get(),
               D2D1::RectF(40, bounds.top, bounds.right - 8, bounds.bottom));
      } else {
        text(&kGlyphs[i], 1, icon.get(), D2D1::RectF(bounds.left, bounds.top + 2,
               bounds.right, bounds.top + 26));
        text(kLabels[i], static_cast<UINT32>(wcslen(kLabels[i])), footer_label.get(),
               D2D1::RectF(bounds.left, bounds.top + 26, bounds.right,
                             bounds.bottom - 2));
      }
    }
    // Separate the footer actions with a subtle, inset one-pixel divider.
    brush->SetColor(D2D1::ColorF(0xffffff, 0.12f));
    const float divider_x = kWidth / 2.0f;
    dc->FillRectangle(D2D1::RectF(divider_x, kHeader + 2 * kRow + 8,
        divider_x + 1.0f / scale, kHeight - 8), brush.get());
  } catch (...) {
    painter->EndDraw();
    throw;
  }
  winrt::check_hresult(painter->EndDraw());
}

TrayMenuRenderer::TrayMenuRenderer() : impl_(std::make_unique<Impl>()) {}
TrayMenuRenderer::~TrayMenuRenderer() = default;

void TrayMenuRenderer::UpdateMaterial() {
  if (impl_->window) impl_->UpdateMaterial(impl_->window);
}

bool TrayMenuRenderer::Initialize(HWND window, UINT dpi) {
  try {
    impl_->Initialize(window, dpi);
    return true;
  } catch (const winrt::hresult_error& error) {
    OutputDebugStringW(error.message().c_str());
    impl_->Reset();
    return false;
  }
}

bool TrayMenuRenderer::Draw(const bool (&hovered)[4], const bool (&pressed)[4]) {
  try {
    if (!impl_->window) return false;
    impl_->Draw(hovered, pressed);
    return true;
  } catch (const winrt::hresult_error& error) {
    OutputDebugStringW(error.message().c_str());
    impl_->Reset();
    return false;
  }
}
