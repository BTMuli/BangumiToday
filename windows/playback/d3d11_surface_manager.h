#ifndef BANGUMI_PLAYBACK_D3D11_SURFACE_MANAGER_H_
#define BANGUMI_PLAYBACK_D3D11_SURFACE_MANAGER_H_

#include <d3d11_4.h>
#include <dxgi.h>
#include <wrl/client.h>

#include <array>
#include <chrono>
#include <optional>
#include <exception>
#include <string>
#include <utility>

#include "gpu_copy_wait.h"
#include "graphics_device_lost.h"
#include "native_log.h"
#include "render_diagnostics.h"

// Native D3D11 producer. Every published texture is immutable; Flutter
// keeps its existing shared-HANDLE import and lifetime contract.
class D3D11SurfaceManager {
 public:
  explicit D3D11SurfaceManager(int32_t width, int32_t height,
                               IDXGIAdapter* adapter = nullptr,
                               D3D_DRIVER_TYPE driver = D3D_DRIVER_TYPE_HARDWARE)
      : width_(width), height_(height) {
    const D3D_FEATURE_LEVEL levels[]{D3D_FEATURE_LEVEL_11_0};
    D3D_FEATURE_LEVEL level{};
    Check(D3D11CreateDevice(adapter, adapter ? D3D_DRIVER_TYPE_UNKNOWN : driver,
                           nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT, levels, 1,
                           D3D11_SDK_VERSION, &device_, &level, &context_),
          "Unable to create the native D3D11 device.");
    Check(context_.As(&multithread_), "D3D11 multithread protection unavailable.");
    multithread_->SetMultithreadProtected(TRUE);
    D3D11_QUERY_DESC query{D3D11_QUERY_EVENT, 0};
    Check(device_->CreateQuery(&query, &slots_[0].completion),
          "Unable to create the native D3D11 completion query.");
    if (SUCCEEDED(device_->CreateQuery(&query, &slots_[1].completion)))
      max_in_flight_ = kMaxInFlight;
    wait_.SetContext(context_.Get());
    Microsoft::WRL::ComPtr<IDXGIDevice> dxgi_device;
    Microsoft::WRL::ComPtr<IDXGIAdapter> actual_adapter;
    DXGI_ADAPTER_DESC description{};
    if (SUCCEEDED(device_.As(&dxgi_device)) &&
        SUCCEEDED(dxgi_device->GetAdapter(&actual_adapter)) &&
        SUCCEEDED(actual_adapter->GetDesc(&description))) {
      // The adapter is the actual producer, not an enumerated GPU guess.
      // DXGI descriptions are UTF-16; mpv's per-player property uses UTF-8.
      char name[128 * 4]{};
      if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS,
                              description.Description, -1, name,
                              static_cast<int>(sizeof(name)), nullptr, nullptr))
        adapter_name_ = name;
      char message[256]{};
      _snprintf_s(message, sizeof(message), _TRUNCATE,
                  "D3D11 direct producer adapter_luid=%08lX:%08lX "
                  "vendor=0x%04X device=0x%04X feature_level=0x%X "
                  "explicit_frame_copies=0",
                  static_cast<unsigned long>(description.AdapterLuid.HighPart),
                  description.AdapterLuid.LowPart, description.VendorId,
                  description.DeviceId, static_cast<unsigned>(level));
      BangumiNativeLog(message);
    }
    PrepareSnapshot();
  }

  ID3D11Device* device() const { return device_.Get(); }
  const std::string& adapter_name() const { return adapter_name_; }
  int32_t width() const { return width_; }
  int32_t height() const { return height_; }
  HANDLE handle() const { return handle_; }
  Microsoft::WRL::ComPtr<ID3D11Texture2D> texture() const { return published_; }

  // Serialize the entire API state sequence, not just individual D3D calls.
  // Never call the mpv core or wait for GPU completion while holding this lock.
  template <class Callback>
  void WithContext(Callback callback) {
    ContextScope lock(multithread_.Get(), context_.Get());
    callback();
  }

  void SetSize(int32_t width, int32_t height,
               PlaybackRenderSample* sample = nullptr) {
    if (width == width_ && height == height_) return;
    DrainDiscarded(sample);
    prepared_.Reset();
    prepared_handle_ = nullptr;
    width_ = width;
    height_ = height;
    PrepareSnapshot(sample);
  }

  bool PrepareSnapshot(PlaybackRenderSample* sample = nullptr) {
    if (prepared_ || !HasCapacity()) return false;
    D3D11_TEXTURE2D_DESC description{};
    description.Width = static_cast<UINT>(width_);
    description.Height = static_cast<UINT>(height_);
    description.MipLevels = description.ArraySize = 1;
    description.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    description.SampleDesc.Count = 1;
    description.Usage = D3D11_USAGE_DEFAULT;  // Not D3D11_USAGE_IMMUTABLE.
    description.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    description.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> texture;
    {
      ScopedPlaybackTiming timing(sample, PlaybackRenderStage::snapshot);
      Check(device_->CreateTexture2D(&description, nullptr, &texture),
            "Unable to allocate the native D3D11 target.");
    }
    Microsoft::WRL::ComPtr<IDXGIResource> resource;
    HANDLE shared = nullptr;
    {
      ScopedPlaybackTiming timing(sample, PlaybackRenderStage::share);
      Check(texture.As(&resource), "Unable to query the native D3D11 target.");
      Check(resource->GetSharedHandle(&shared),
            "Unable to share the native D3D11 target.");
      if (!shared) throw std::runtime_error("Empty native D3D11 shared handle.");
    }
    prepared_ = std::move(texture);
    prepared_handle_ = shared;  // Legacy DXGI HANDLE: never CloseHandle.
    return true;
  }

  static constexpr size_t kMaxInFlight = 2;

  struct Completion {
    PlaybackRenderSample sample;
    PlaybackRenderClock::time_point started;
    std::exception_ptr error;
    bool published = false;
  };

  bool SupportsAsync() const { return max_in_flight_ == kMaxInFlight; }
  bool HasCapacity() const { return pending_count_ < max_in_flight_; }
  bool HasPending() const { return pending_count_ != 0; }
  int64_t PendingTargetTime() const {
    return HasPending() ? slots_[head_].sample.target_time_ns : 0;
  }

  // The caller retains its frame's accounting in this slot until completion.
  // Queries and targets are never reused while the GPU owns them.
  template <class Callback>
  void Submit(Callback callback, PlaybackRenderSample sample,
              PlaybackRenderClock::time_point started) {
    if (!HasCapacity()) throw std::logic_error("Native D3D11 queue is full.");
    PrepareSnapshot(&sample);
    auto& slot = slots_[(head_ + pending_count_) % max_in_flight_];
    slot.sample = sample;
    slot.started = started;
    slot.error = nullptr;
    slot.discard = false;
    slot.first_poll = true;
    WithContext([&] {
      try {
        ScopedPlaybackTiming timing(&slot.sample, PlaybackRenderStage::mpv_render);
        callback(prepared_.Get());
      } catch (...) {
        slot.error = std::current_exception();
      }
      // A failed render may still have submitted commands. Retire it normally,
      // but never expose its texture to Flutter.
      ScopedPlaybackTiming timing(&slot.sample, PlaybackRenderStage::copy_submit);
      context_->End(slot.completion.Get());
      slot.texture = std::move(prepared_);
      slot.handle = std::exchange(prepared_handle_, nullptr);
      ++pending_count_;
      wait_.Flush(context_.Get());
    });
    slot.submitted_at = PlaybackRenderClock::now();
    slot.sample.gpu_wait_started = slot.submitted_at;
  }

  // Nonblocking on the render worker unless a caller explicitly drains.
  // Retire FIFO, never publish a newer snapshot over an unfinished older one.
  std::optional<Completion> Poll(bool block = false) {
    if (!HasPending()) return std::nullopt;
    auto& slot = slots_[head_];
    for (;;) {
      ++slot.sample.gpu_polls;
      const auto result = context_->GetData(
          slot.completion.Get(), nullptr, 0,
          slot.first_poll ? 0 : D3D11_ASYNC_GETDATA_DONOTFLUSH);
      slot.first_poll = false;
      if (result == S_OK) break;
      Check(result, "Unable to complete the native D3D11 frame.");
      Check(device_->GetDeviceRemovedReason(), "Native D3D11 device removed.");
      if (PlaybackRenderClock::now() - slot.submitted_at >=
          std::chrono::seconds(1)) {
        slot.sample.gpu_timeout = true;
        throw std::runtime_error("Timed out completing the native D3D11 frame.");
      }
      if (!block) return std::nullopt;
      wait_.Wait(2);
    }
    const auto now = PlaybackRenderClock::now();
    const auto index = static_cast<size_t>(PlaybackRenderStage::copy_wait);
    slot.sample.measured[index] = true;
    slot.sample.stages[index] = PlaybackRenderMilliseconds(
        now - slot.submitted_at);
    const bool publish = !slot.discard && !slot.error;
    if (publish) {
      published_ = std::move(slot.texture);
      handle_ = slot.handle;
    } else {
      slot.texture.Reset();
    }
    Completion completed{slot.sample, slot.started, slot.error, publish};
    slot.handle = nullptr;
    slot.error = nullptr;
    head_ = (head_ + 1) % max_in_flight_;
    --pending_count_;
    return completed;
  }

  void DiscardPending() {
    for (size_t i = 0; i < pending_count_; ++i)
      slots_[(head_ + i) % max_in_flight_].discard = true;
  }

  void DrainDiscarded(PlaybackRenderSample* sample = nullptr) {
    if (!HasPending()) return;
    ScopedPlaybackTiming timing(sample, PlaybackRenderStage::prior_copy);
    DiscardPending();
    while (HasPending()) Poll(true);
  }

  // Keep the proven synchronous path for startup, seek, resize, redraw and
  // fallback. No deferred result survives a synchronous barrier.
  template <class Callback>
  void Draw(Callback callback, PlaybackRenderSample* sample = nullptr) {
    DrainDiscarded(sample);
    Submit(callback, sample ? *sample : PlaybackRenderSample{},
           PlaybackRenderClock::now());
    auto completed = Poll(true);
    if (sample) *sample = completed->sample;
    if (completed->error) std::rethrow_exception(completed->error);
  }

 private:
  class ContextScope {
   public:
    ContextScope(ID3D11Multithread* lock, ID3D11DeviceContext* context)
        : lock_(lock), context_(context) {
      lock_->Enter();
      context_->ClearState();
    }
    ~ContextScope() {
      context_->ClearState();
      lock_->Leave();
    }
    ContextScope(const ContextScope&) = delete;
    ContextScope& operator=(const ContextScope&) = delete;
   private:
    ID3D11Multithread* lock_;
    ID3D11DeviceContext* context_;
  };

  void Check(HRESULT result, const char* message) {
    if (SUCCEEDED(result)) return;
    if (device_ && FAILED(device_->GetDeviceRemovedReason()))
      throw PlaybackGraphicsDeviceLost(message);
    throw std::runtime_error(message);
  }

  struct Slot {
    Microsoft::WRL::ComPtr<ID3D11Query> completion;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> texture;
    HANDLE handle = nullptr;
    PlaybackRenderSample sample;
    PlaybackRenderClock::time_point started{};
    PlaybackRenderClock::time_point submitted_at{};
    std::exception_ptr error;
    bool discard = false;
    bool first_poll = true;
  };

  int32_t width_;
  int32_t height_;
  std::string adapter_name_;
  Microsoft::WRL::ComPtr<ID3D11Device> device_;
  Microsoft::WRL::ComPtr<ID3D11DeviceContext> context_;
  Microsoft::WRL::ComPtr<ID3D11Multithread> multithread_;
  std::array<Slot, kMaxInFlight> slots_;
  size_t max_in_flight_ = 1;
  size_t head_ = 0;
  size_t pending_count_ = 0;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> prepared_;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> published_;
  HANDLE prepared_handle_ = nullptr;
  HANDLE handle_ = nullptr;

  PlaybackGpuCopyWait wait_;
};

#endif
