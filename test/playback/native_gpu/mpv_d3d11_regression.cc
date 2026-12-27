#include "angle_test_support.h"
#include "d3d11_surface_manager.h"
#include "gpu_test_support.h"
#include "render_d3d11.h"

#include <client.h>
#include <iostream>

namespace {
using namespace playback_gpu_test;
#define MPV_API(name) decltype(&name) name##_ptr = nullptr
struct Api {
  MPV_API(mpv_create);
  MPV_API(mpv_initialize);
  MPV_API(mpv_set_option_string);
  MPV_API(mpv_command);
  MPV_API(mpv_wait_event);
  MPV_API(mpv_terminate_destroy);
  MPV_API(mpv_render_context_create);
  MPV_API(mpv_render_context_free);
  MPV_API(mpv_render_context_update);
  MPV_API(mpv_render_context_render);
  MPV_API(mpv_error_string);
  MPV_API(mpv_request_log_messages);
  MPV_API(mpv_render_context_set_update_callback);
  explicit Api(HMODULE module) {
#define LOAD(name) name##_ptr = reinterpret_cast<decltype(&name)>(     GetProcAddress(module, #name)); Require(name##_ptr != nullptr, #name)
    LOAD(mpv_create);
    LOAD(mpv_initialize);
    LOAD(mpv_set_option_string);
    LOAD(mpv_command);
    LOAD(mpv_wait_event);
    LOAD(mpv_terminate_destroy);
    LOAD(mpv_render_context_create);
    LOAD(mpv_render_context_free);
    LOAD(mpv_render_context_update);
    LOAD(mpv_render_context_render);
    LOAD(mpv_error_string);
    LOAD(mpv_request_log_messages);
    LOAD(mpv_render_context_set_update_callback);
#undef LOAD
  }
  void CheckStatus(int result) {
    if (result < 0) throw std::runtime_error(mpv_error_string_ptr(result));
  }
};
#undef MPV_API

void CheckGreen(ID3D11Device* device, ID3D11DeviceContext* context,
                ID3D11Texture2D* texture) {
  D3D11_TEXTURE2D_DESC desc{};
  texture->GetDesc(&desc);
  desc.Usage = D3D11_USAGE_STAGING;
  desc.BindFlags = desc.MiscFlags = 0;
  desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
  ComPtr<ID3D11Texture2D> staging;
  Check(device->CreateTexture2D(&desc, nullptr, &staging));
  context->CopyResource(staging.Get(), texture);
  D3D11_MAPPED_SUBRESOURCE mapped{};
  Check(context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped));
  const auto row = reinterpret_cast<const uint32_t*>(
      static_cast<const uint8_t*>(mapped.pData) + (desc.Height / 2) * mapped.RowPitch);
  const uint32_t pixel = row[desc.Width / 2];
  context->Unmap(staging.Get(), 0);
  std::cout << "center BGRA=0x" << std::hex << pixel << std::dec << "\n";
  Require(((pixel >> 8) & 255) >= 240 && ((pixel >> 16) & 255) <= 10 &&
              (pixel & 255) <= 10,
          "Synthetic green output was not rendered");
}

void Run(Api& api) {
  D3D11SurfaceManager surface(1920, 1080);
  mpv_handle* player = api.mpv_create_ptr();
  Require(player != nullptr, "mpv_create");
  mpv_render_context* render = nullptr;
  try {
    api.CheckStatus(api.mpv_set_option_string_ptr(player, "config", "no"));
    api.CheckStatus(api.mpv_set_option_string_ptr(player, "terminal", "no"));
    api.CheckStatus(api.mpv_set_option_string_ptr(player, "audio", "no"));
    api.CheckStatus(api.mpv_set_option_string_ptr(player, "hwdec", "no"));
    api.CheckStatus(api.mpv_set_option_string_ptr(player, "vo", "libmpv"));
    api.CheckStatus(api.mpv_initialize_ptr(player));
    api.CheckStatus(api.mpv_request_log_messages_ptr(player, "info"));
    mpv_d3d11_init_params init{surface.device()};
    int advanced = 1;
    mpv_render_param params[]{
        {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_D3D11},
        {MPV_RENDER_PARAM_D3D11_INIT_PARAMS, &init},
        {MPV_RENDER_PARAM_ADVANCED_CONTROL, &advanced},
        {MPV_RENDER_PARAM_INVALID, nullptr}};
    api.CheckStatus(api.mpv_render_context_create_ptr(&render, player, params));
    api.mpv_render_context_set_update_callback_ptr(render, [](void*) {}, nullptr);
    const char* command[]{"loadfile",
                          "av://lavfi:color=c=0x00FF00:s=1920x1080:r=24:d=5",
                          nullptr};
    api.CheckStatus(api.mpv_command_ptr(player, command));
    int rendered = 0;
    int consecutive_slow_waits = 0;
    const auto end = std::chrono::steady_clock::now() + std::chrono::seconds(10);
    while (std::chrono::steady_clock::now() < end && rendered < 8) {
      const auto* event = api.mpv_wait_event_ptr(player, 0.01);
      if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
        const auto* log = static_cast<const mpv_event_log_message*>(event->data);
        std::cerr << log->prefix << ": " << log->text;
      }
      if (event->event_id == MPV_EVENT_END_FILE) {
        const auto* end_file = static_cast<const mpv_event_end_file*>(event->data);
        if (end_file->error < 0) api.CheckStatus(end_file->error);
      }
      uint64_t updates = 0;
      surface.WithContext([&] {
        updates = api.mpv_render_context_update_ptr(render);
      });
      if (!(updates & MPV_RENDER_UPDATE_FRAME)) continue;
      int block = 0;
      PlaybackRenderSample sample{};
      surface.Draw([&](ID3D11Texture2D* target) {
        mpv_d3d11_fbo fbo{target};
        mpv_render_param frame[]{
            {MPV_RENDER_PARAM_D3D11_FBO, &fbo},
            {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block},
            {MPV_RENDER_PARAM_INVALID, nullptr}};
        api.CheckStatus(api.mpv_render_context_render_ptr(render, frame));
      }, &sample);
      ++rendered;
      const auto wait_ms =
          sample.stages[static_cast<size_t>(PlaybackRenderStage::copy_wait)];
      std::cout << "frame=" << rendered << " polls=" << sample.gpu_polls
                << " completion_wait_ms=" << wait_ms << "\n";
      Require(sample.gpu_polls > 0, "Missing producer completion check");
      // This opt-in hardware smoke test is not a benchmark. Detect the
      // repeated ~600 ms query stall, ignoring initial shader warm-up and
      // isolated scheduling spikes.
      if (rendered > 1) {
        consecutive_slow_waits =
            wait_ms > 200 ? consecutive_slow_waits + 1 : 0;
        Require(consecutive_slow_waits < 3,
                "Repeated excessive D3D11 completion waits");
      }
    }
    Require(rendered == 8, "No synthetic video frames from native mpv");
    ComPtr<IDXGIDevice> dxgi_device;
    ComPtr<IDXGIAdapter> adapter;
    Check(surface.device()->QueryInterface(IID_PPV_ARGS(&dxgi_device)));
    Check(dxgi_device->GetAdapter(&adapter));
    DXGI_ADAPTER_DESC adapter_desc{};
    Check(adapter->GetDesc(&adapter_desc));
    std::wcout << L"Hardware adapter: " << adapter_desc.Description << L"\n";
    ComPtr<ID3D11Device> consumer;
    ComPtr<ID3D11DeviceContext> consumer_context;
    const D3D_FEATURE_LEVEL levels[]{D3D_FEATURE_LEVEL_11_0};
    Check(D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
                           D3D11_CREATE_DEVICE_BGRA_SUPPORT, levels, 1,
                           D3D11_SDK_VERSION, &consumer, nullptr,
                           &consumer_context));
    ComPtr<ID3D11Texture2D> imported;
    Check(consumer->OpenSharedResource(surface.handle(),
                                      IID_PPV_ARGS(&imported)));
    CheckGreen(consumer.Get(), consumer_context.Get(), imported.Get());
    api.mpv_render_context_free_ptr(render);
    render = nullptr;
    api.mpv_terminate_destroy_ptr(player);
  } catch (...) {
    if (render) api.mpv_render_context_free_ptr(render);
    api.mpv_terminate_destroy_ptr(player);
    throw;
  }
}
}  // namespace

int wmain(int argc, wchar_t** argv) {
  if (argc != 2) {
    std::cerr << "Usage: mpv_d3d11_regression <absolute pinned libmpv-2.dll>\n";
    return 2;
  }
  // Search dependencies only beside the chosen DLL and in system directories.
  HMODULE module = LoadLibraryExW(argv[1], nullptr,
      LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
  if (!module) {
    std::cerr << "Unable to load pinned DLL, Win32=" << GetLastError() << "\n";
    return 1;
  }
  int result = 0;
  try {
    Api api(module);
    Run(api);
    std::cout << "Pinned mpv native D3D11 + cross-device import: PASS\n";
  } catch (const std::exception& error) {
    std::cerr << error.what() << "\n";
    result = 1;
  }
  FreeLibrary(module);
  return result;
}
