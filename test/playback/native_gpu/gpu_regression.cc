#include <d3d11_4.h>
#include <d3d12.h>
#include <dxgi1_4.h>
#include <wrl/client.h>

#include <chrono>
#include <cstdint>
#include <future>
#include <iostream>
#include <stdexcept>
#include <thread>
#include <vector>

#include "gpu_copy_wait.h"
#include "gpu_test_support.h"
#include "inference/frame_budget.h"
#include "inference/frame_contract.h"

namespace {
using namespace playback_gpu_test;
using Clock = std::chrono::steady_clock;

void CheckColorConversion() {
  using namespace bangumi::inference;
  FrameDescription frame;
  frame.coded_width = frame.visible_width = 720;
  frame.coded_height = frame.visible_height = 480;
  frame.range = ColorRange::kLimited;
  for (auto format : {PixelFormat::kNv12, PixelFormat::kP010}) {
    frame.format = format;
    frame.matrix = ColorMatrix::kNone;
    Require(!ValidateFrameDescription(frame).empty(), "Unknown matrix accepted");
    frame.matrix = ColorMatrix::kBt601;
    const auto plan = MakeFramePlan(frame);
    Require(plan.visible_width == 720 && plan.model_width == 768 &&
                plan.model_height == 480,
            "DVD model dimensions must use the decoded grid");
    const auto sd = MakeColorConversion(frame);
    Require(sd.kr == 0.299f && sd.kg == 0.587f && sd.kb == 0.114f,
            "Incorrect BT.601 matrix");
    frame.matrix = ColorMatrix::kBt709;
    const auto hd = MakeColorConversion(frame);
    Require(hd.kr == 0.2126f && hd.kg == 0.7152f && hd.kb == 0.0722f,
            "Incorrect BT.709 matrix");
    const float scale = format == PixelFormat::kP010 ? 256.f : 1.f;
    for (const auto& color : {sd, hd}) {
      Require(color.y_offset == 16 * scale && color.y_scale == 219 * scale &&
                  color.c_offset == 128 * scale && color.c_scale == 224 * scale,
              "Incorrect limited-range conversion");
    }
  }
}

void CheckBudget() {
  using bangumi::inference::FrameBudgetMonitor;
  FrameBudgetMonitor budget;
  budget.Configure(24);
  for (int window = 0; window < 3; ++window) {
    for (int sample = 0; sample < 4; ++sample)
      budget.AddFrame(5, 500, 12);
    Require(budget.snapshot().window_frames == 48,
            "Skipped measurements lost completed frames");
    Require(!budget.snapshot().low_throughput &&
                !budget.snapshot().fallback_recommended,
            "Sparse GPU sampling falsely triggered fallback");
  }
  budget.Reset();
  for (int sample = 0; sample < 12; ++sample) budget.AddFrame(5, 500);
  Require(budget.snapshot().low_throughput &&
              budget.snapshot().fallback_recommended,
          "Real low throughput did not trigger fallback");
  budget.Reset();
  for (int sample = 0; sample < 60; ++sample) budget.AddFrame(50, 100, 2);
  Require(budget.snapshot().over_budget &&
              budget.snapshot().fallback_recommended,
          "Sampling hid sustained slow inference");
  budget.Configure(12);
  for (int sample = 0; sample < 78; ++sample)
    budget.AddFrame(50, 1000.0 / 12);
  Require(!budget.snapshot().over_budget &&
              budget.snapshot().consecutive_over_budget_windows == 0,
          "Half speed inherited the full-rate GPU budget");
  budget.Configure(24);
  for (int sample = 0; sample < 120; ++sample) budget.AddFrame(50, 50);
  Require(budget.snapshot().fallback_recommended,
          "Returning to full speed did not restore the GPU budget");
  budget.AddFrame(5, 2500, 1);
  Require(!budget.snapshot().fallback_recommended,
          "Idle time did not reset the budget");
  bool rejected = false;
  try {
    budget.AddFrame(1, 1, 0);
  } catch (const std::invalid_argument&) {
    rejected = true;
  }
  Require(rejected, "A sample must represent at least one completed frame");
}

void AwaitCopy(ID3D11DeviceContext* context, ID3D11Query* query,
               PlaybackGpuCopyWait& wait) {
  const auto deadline = Clock::now() + std::chrono::seconds(2);
  for (;;) {
    const auto result = context->GetData(query, nullptr, 0,
                                         D3D11_ASYNC_GETDATA_DONOTFLUSH);
    if (result == S_OK) return;
    Require(result == S_FALSE, "Copy completion query failed");
    Require(Clock::now() < deadline, "Copy completion timed out");
    wait.Wait(10);
  }
}

void CheckCopies(ID3D11Device* device, ID3D11DeviceContext* context,
                 bool events) {
  PlaybackGpuCopyWait wait;
  wait.SetContext(events ? context : nullptr);
  const D3D11_QUERY_DESC query_description{D3D11_QUERY_EVENT, 0};
  ComPtr<ID3D11Query> query;
  Check(device->CreateQuery(&query_description, &query));
  ComPtr<ID3D11Texture2D> first_snapshot;
  for (UINT frame = 0; frame < 24; ++frame) {
    D3D11_TEXTURE2D_DESC description{};
    description.Width = frame < 12 ? 64 : 257;
    description.Height = frame < 12 ? 48 : 129;
    description.MipLevels = description.ArraySize = 1;
    description.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    description.SampleDesc.Count = 1;
    description.Usage = D3D11_USAGE_DEFAULT;
    description.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
    const uint32_t color = 0xff102030 + frame;
    std::vector<uint32_t> pixels(size_t{description.Width} * description.Height,
                                  color);
    D3D11_SUBRESOURCE_DATA initial{pixels.data(), description.Width * 4, 0};
    ComPtr<ID3D11Texture2D> source;
    ComPtr<ID3D11Texture2D> snapshot;
    Check(device->CreateTexture2D(&description, &initial, &source));
    Check(device->CreateTexture2D(&description, nullptr, &snapshot));
    context->CopyResource(snapshot.Get(), source.Get());
    context->End(query.Get());
    wait.Flush(context);
    AwaitCopy(context, query.Get(), wait);
    CheckPixels(device, context, snapshot.Get(), color);
    if (frame == 0) first_snapshot = snapshot;
  }
  CheckPixels(device, context, first_snapshot.Get(), 0xff102030);
}

void CheckPendingCopy(ID3D11Device* device, ID3D11DeviceContext* context) {
  ComPtr<ID3D11Device5> device5;
  ComPtr<ID3D11DeviceContext4> context4;
  Check(device->QueryInterface(IID_PPV_ARGS(&device5)));
  Check(context->QueryInterface(IID_PPV_ARGS(&context4)));
  ComPtr<ID3D11Fence> fence;
  Check(device5->CreateFence(0, D3D11_FENCE_FLAG_SHARED,
                              IID_PPV_ARGS(&fence)));
  ComPtr<IDXGIDevice> dxgi;
  ComPtr<IDXGIAdapter> adapter;
  Check(device->QueryInterface(IID_PPV_ARGS(&dxgi)));
  Check(dxgi->GetAdapter(&adapter));
  ComPtr<ID3D12Device> device12;
  Check(D3D12CreateDevice(adapter.Get(), D3D_FEATURE_LEVEL_11_0,
                          IID_PPV_ARGS(&device12)));
  HANDLE shared = nullptr;
  Check(fence->CreateSharedHandle(nullptr, GENERIC_ALL, nullptr, &shared));
  ComPtr<ID3D12Fence> cpu_fence;
  const auto opened = device12->OpenSharedHandle(shared, IID_PPV_ARGS(&cpu_fence));
  CloseHandle(shared);
  Check(opened);
  PlaybackGpuCopyWait wait;
  wait.SetContext(context);
  const D3D11_QUERY_DESC description{D3D11_QUERY_EVENT, 0};
  ComPtr<ID3D11Query> query;
  Check(device->CreateQuery(&description, &query));
  Check(context4->Wait(fence.Get(), 1));
  context->End(query.Get());
  wait.Flush(context);
  const auto started = Clock::now();
  wait.Wait(10);
  const auto elapsed = Clock::now() - started;
  const auto incomplete = context->GetData(query.Get(), nullptr, 0,
                                            D3D11_ASYNC_GETDATA_DONOTFLUSH);
  // Release the GPU even if an assertion fails; never leave its queue blocked.
  Check(cpu_fence->Signal(1));
  AwaitCopy(context, query.Get(), wait);
  Require(elapsed < std::chrono::seconds(1), "Event wait exceeded its deadline");
  Require(incomplete == S_FALSE, "A wakeup incorrectly completed pending work");

  // The copy query can finish before Flush1's wider batch. Keep that batch
  // blocked after the query, then let the query itself complete after 5 ms.
  Check(context4->Wait(fence.Get(), 2));
  context->End(query.Get());
  Check(context4->Wait(fence.Get(), 3));
  wait.Flush(context);
  auto release_query = std::async(std::launch::async, [cpu_fence] {
    std::this_thread::sleep_for(std::chrono::milliseconds(5));
    return cpu_fence->Signal(2);
  });
  const auto query_started = Clock::now();
  auto result = S_FALSE;
  while (result == S_FALSE &&
         Clock::now() - query_started < std::chrono::seconds(1)) {
    result = context->GetData(query.Get(), nullptr, 0,
                              D3D11_ASYNC_GETDATA_DONOTFLUSH);
    if (result == S_FALSE) wait.Wait(100);
  }
  const auto query_elapsed = Clock::now() - query_started;
  // Always release the tail before checking results or joining the signaler.
  Check(cpu_fence->Signal(3));
  Check(release_query.get());
  AwaitCopy(context, query.Get(), wait);
  Require(result == S_OK, "The completed prefix query was not observed");
  std::cout << "Completed copy observed with the flush tail blocked: "
            << std::chrono::duration<double, std::milli>(query_elapsed).count()
            << " ms\n";
  Require(query_elapsed < std::chrono::milliseconds(50),
          "A delayed flush event stalled an already completed copy query");
}
}  // namespace

int main() {
  try {
    CheckColorConversion();
    CheckBudget();
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    const D3D_FEATURE_LEVEL level = D3D_FEATURE_LEVEL_11_0;
    Check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_WARP, nullptr, 0, &level,
                            1, D3D11_SDK_VERSION, &device, nullptr, &context));
    CheckCopies(device.Get(), context.Get(), true);
    CheckCopies(device.Get(), context.Get(), false);
    CheckPendingCopy(device.Get(), context.Get());
    std::cout << "PASS: event and timer copies, immutable resized snapshots, "
                 "pending GPU deadline, sampled frame budget\n";
    return 0;
  } catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
