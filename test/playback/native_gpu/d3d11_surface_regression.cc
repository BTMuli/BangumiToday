#include "angle_test_support.h"
#include "d3d11_surface_manager.h"
#include "gpu_test_support.h"

#include <iostream>

namespace {
using namespace playback_gpu_test;

void Clear(ID3D11Texture2D* texture, const float (&color)[4]) {
  ComPtr<ID3D11Device> device;
  ComPtr<ID3D11DeviceContext> context;
  ComPtr<ID3D11RenderTargetView> target;
  texture->GetDevice(&device);
  device->GetImmediateContext(&context);
  Check(device->CreateRenderTargetView(texture, nullptr, &target));
  context->ClearRenderTargetView(target.Get(), color);
}

void CheckDirectTargets() {
  D3D11SurfaceManager surface(8, 4, nullptr, D3D_DRIVER_TYPE_WARP);
  Require(!surface.texture() && !surface.handle(), "Unfinished initial frame");
  Require(!surface.PrepareSnapshot(), "Duplicate prepared target");
  const float red[]{1, 0, 0, 1};
  PlaybackRenderSample sample{};
  surface.Draw([&](ID3D11Texture2D* target) { Clear(target, red); }, &sample);
  Require(sample.gpu_polls > 0, "Direct target skipped completion query");
  auto first = surface.texture();
  const auto first_handle = surface.handle();
  Require(first && first_handle, "Missing completed direct target");
  ComPtr<ID3D11DeviceContext> context;
  surface.device()->GetImmediateContext(&context);
  CheckPixels(surface.device(), context.Get(), first.Get(), 0xffff0000u);
  const float green[]{0, 1, 0, 1};
  Require(surface.PrepareSnapshot(), "Missing next target");
  surface.Draw([&](ID3D11Texture2D* target) { Clear(target, green); });
  Require(surface.texture().Get() != first.Get(), "Published target reused");
  Require(surface.handle() != first_handle, "Published shared handle reused");
  CheckPixels(surface.device(), context.Get(), first.Get(), 0xffff0000u);
  CheckPixels(surface.device(), context.Get(), surface.texture().Get(),
              0xff00ff00u);

  auto second = surface.texture();
  bool failed = false;
  try {
    surface.Draw([&](ID3D11Texture2D* target) {
      Clear(target, red);
      throw std::runtime_error("Expected render failure");
    });
  } catch (const std::runtime_error&) {
    failed = true;
  }
  Require(failed && surface.texture().Get() == second.Get(),
          "Failed render replaced completed frame");
  surface.SetSize(16, 8);
  surface.Draw([&](ID3D11Texture2D* target) { Clear(target, red); });
  D3D11_TEXTURE2D_DESC description{};
  surface.texture()->GetDesc(&description);
  Require(description.Width == 16 && description.Height == 8,
          "Direct target resize failed");
  CheckPixels(surface.device(), context.Get(), second.Get(), 0xff00ff00u);

  // Same adapter, separate device, as used by Flutter's shared-handle import.
  ComPtr<ID3D11Device> consumer;
  ComPtr<ID3D11DeviceContext> consumer_context;
  const D3D_FEATURE_LEVEL levels[]{D3D_FEATURE_LEVEL_11_0};
  Check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_WARP, nullptr,
                         D3D11_CREATE_DEVICE_BGRA_SUPPORT, levels, 1,
                         D3D11_SDK_VERSION, &consumer, nullptr,
                         &consumer_context));
  ComPtr<ID3D11Texture2D> imported;
  Check(consumer->OpenSharedResource(surface.handle(),
                                    IID_PPV_ARGS(&imported)));
  CheckPixels(consumer.Get(), consumer_context.Get(), imported.Get(),
              0xffff0000u);
}
}  // namespace

int main() {
  try {
    CheckDirectTargets();
    std::cout << "Native D3D11 immutable targets: PASS\n";
    return 0;
  } catch (const std::exception& error) {
    std::cerr << error.what() << "\n";
    return 1;
  }
}
