// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.

#ifndef VIDEO_OUTPUT_H_
#define VIDEO_OUTPUT_H_

#include <client.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>
#include <render.h>
#include <render_gl.h>

#include <atomic>
#include <chrono>
#include <future>
#include <memory>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

#include "angle_surface_manager.h"
#include "frame_scheduler.h"
#include "playback_presentation.h"
#include "d3d11_surface_manager.h"
#include "render_d3d11.h"
#include "render_diagnostics.h"
#include "render_queue.h"
#include "thread_pool.h"

typedef struct _VideoOutputConfiguration {
  std::optional<int64_t> width;
  std::optional<int64_t> height;
  bool enable_hardware_acceleration;

  _VideoOutputConfiguration(std::optional<int64_t> width = std::nullopt,
                            std::optional<int64_t> height = std::nullopt,
                            bool enable_hardware_acceleration = true)
      : width(width),
        height(height),
        enable_hardware_acceleration(enable_hardware_acceleration) {}
} VideoOutputConfiguration;

struct PlaybackGpuFrame {
  PlaybackTextureTiming timing;
  FlutterDesktopGpuSurfaceDescriptor descriptor{};
  Microsoft::WRL::ComPtr<ID3D11Texture2D> resource;
};

struct PlaybackGpuTexture {
  int64_t id = 0;
  int64_t width = 1;
  int64_t height = 1;
  std::shared_ptr<PlaybackGpuFrame> frame;
  // Keep the returned descriptor stable through PopulateTexture, including
  // its reads after the engine invokes the descriptor's release callback.
  std::shared_ptr<PlaybackGpuFrame> sampled_frame;
};

// Unregister callbacks own this store rather than the VideoOutput. They can
// finish after another texture is registered without touching a dead player.
struct PlaybackTextureStore {
  std::mutex mutex;
  std::unique_ptr<bangumi::TimingSamples> first_import;
  bool closed = false;
  int64_t active_id = 0;
  int64_t sampled_id = 0;
  std::unordered_map<int64_t, std::unique_ptr<flutter::TextureVariant>>
      variants;
  std::unordered_map<int64_t, std::shared_ptr<PlaybackGpuTexture>> gpu;
  std::unordered_map<int64_t, std::shared_ptr<FlutterDesktopPixelBuffer>>
      pixels;
  std::unordered_map<int64_t, std::shared_future<void>> unregistering;
};

class VideoOutput {
 public:
  int64_t texture_id() const {
    std::lock_guard<std::mutex> lock(texture_store_->mutex);
    return texture_id_;
  }
  int64_t width() const {
    std::lock_guard<std::mutex> lock(texture_store_->mutex);
    auto gpu = texture_store_->gpu.find(texture_id_);
    if (gpu != texture_store_->gpu.end()) return gpu->second->width;
    auto pixels = texture_store_->pixels.find(texture_id_);
    if (pixels != texture_store_->pixels.end()) return pixels->second->width;
    return 1;
  }
  int64_t height() const {
    std::lock_guard<std::mutex> lock(texture_store_->mutex);
    auto gpu = texture_store_->gpu.find(texture_id_);
    if (gpu != texture_store_->gpu.end()) return gpu->second->height;
    auto pixels = texture_store_->pixels.find(texture_id_);
    if (pixels != texture_store_->pixels.end()) return pixels->second->height;
    return 1;
  }

  VideoOutput(int64_t handle, VideoOutputConfiguration configuration,
              flutter::PluginRegistrarWindows* registrar,
              ThreadPool* thread_pool_ref);

  ~VideoOutput();

  void SetTextureUpdateCallback(
      std::function<void(int64_t, int64_t, int64_t)> callback);

  void SetSize(std::optional<int64_t> width, std::optional<int64_t> height);

 private:
  void NotifyRender();

  void ProcessRender(bool force, double queue_ms, uint64_t requests);
  void UpdatePresentation();
  void RecoverSoftwareRendering(const char* reason = nullptr);
  bool InitializeNativeD3D11();
  void InitializeD3D11Async();
  void CloseD3D11Async();
  bool ReadD3D11Events();
  bool ArmD3D11Completion(int64_t delay_ns = 2'000'000);
  void PollD3D11Frames(bool block = false);
  void PublishD3D11Ready();
  void InvalidateD3D11Ready();
  void RenderNativeTarget(ID3D11Texture2D* target);
  void StoreGpuFrame(PlaybackRenderSample* sample);
  bool PublishFrame(PlaybackRenderSample* sample);

  void ObserveCompletedFrame(const PlaybackRenderSample& sample);
  void RecordRender(PlaybackRenderSample& sample, bool success,
                    const char* error = nullptr, bool observe = true);
  void FallbackD3D11Async(const char* reason);

  void RecordSkip(PlaybackRenderSample& sample);
  void PublishRenderDrops(PlaybackRenderClock::time_point now);

  void FlushRenderStatistics(PlaybackRenderClock::time_point finished);

  void LogRenderSample(const PlaybackRenderSample& sample, const char* kind,
                       const char* error = nullptr);

  bool Render(PlaybackRenderSample* sample);

  bool SkipLateFrame(PlaybackRenderSample* sample,
                     const mpv_render_frame_info& frame);

  // Allocate the immutable snapshot for the next frame after the current one
  // has been published. Allocation spikes then overlap presentation instead
  // of extending this frame's deadline.
  void PrefetchSnapshot();

  void CheckAndResize(PlaybackRenderSample* sample);

  void Resize(int64_t required_width, int64_t required_height,
              PlaybackRenderSample* sample = nullptr);

  void PublishTexture();

  void RetireSampledTextures();

  std::shared_future<void> UnregisterTexture(int64_t id);

  int64_t GetVideoWidth();

  int64_t GetVideoHeight();

  std::optional<int64_t> width_ = std::nullopt;
  std::optional<int64_t> height_ = std::nullopt;
  VideoOutputConfiguration configuration_ = VideoOutputConfiguration{};

  mpv_handle* handle_ = nullptr;
  mpv_render_context* render_context_ = nullptr;
  int64_t texture_id_ = 0;
  flutter::PluginRegistrarWindows* registrar_ = nullptr;
  ThreadPool* thread_pool_ref_ = nullptr;
  // Set before draining accepted work on the render thread.
  std::atomic<bool> destroyed_{false};
  PlaybackRenderQueue render_queue_;
  PlaybackFrameScheduler frame_scheduler_;
  HWND playback_window_ = nullptr;
  PlaybackGpuScheduling gpu_scheduling_;
  bool boost_requested_ = false;
  bool boost_applied_ = false;
  PlaybackRenderClock::time_point restore_retry_{};
  std::chrono::steady_clock::time_point statistics_since_ =
      std::chrono::steady_clock::now();
  std::chrono::steady_clock::time_point last_render_error_{};
  std::chrono::steady_clock::time_point last_slow_report_{};
  uint64_t render_sequence_ = 0;
  uint64_t size_request_ = 0;
  uint64_t render_errors_ = 0;
  uint64_t deadline_skips_ = 0;
  uint64_t superseded_total_ = 0;
  uint64_t reported_drops_ = UINT64_MAX;
  PlaybackRenderClock::time_point next_drop_report_{};
  PlaybackRenderStatistics render_statistics_;
  std::unique_ptr<PlaybackFrameTimings> frame_timings_;
  LUID producer_luid_{};

  std::shared_ptr<PlaybackTextureStore> texture_store_ =
      std::make_shared<PlaybackTextureStore>();
  std::vector<int64_t> retired_texture_ids_;
  bool texture_update_pending_ = false;

  // H/W rendering.

  std::unique_ptr<ANGLESurfaceManager> surface_manager_ = nullptr;
  std::unique_ptr<D3D11SurfaceManager> d3d11_surface_manager_ = nullptr;
  bool native_renderer_identity_published_ = false;

  // Only the render worker owns the observer, queue state, timer and wait.
  // The wait callback only clears its armed flag and posts a coalesced wake.
  mpv_handle* d3d11_events_ = nullptr;
  struct PausedRedraw {
    std::string client;
    std::string token;
  };
  std::optional<PausedRedraw> paused_redraw_;
  HANDLE d3d11_completion_timer_ = nullptr;
  PTP_WAIT d3d11_completion_wait_ = nullptr;
  std::atomic<bool> d3d11_completion_armed_{false};
  // A completed immutable surface remains the manager's published resource
  // until it is handed to Flutter or superseded. Only the worker owns it.
  std::optional<D3D11SurfaceManager::Completion> d3d11_ready_;
  PlaybackPublicationPolicy d3d11_publication_policy_;
  std::optional<bool> d3d11_paused_;
  std::optional<double> d3d11_speed_;
  bool d3d11_clocked_ = false;
  bool d3d11_async_enabled_ = false;
  bool d3d11_async_forced_ = false;
  PlaybackAsyncPublicationPolicy d3d11_async_policy_;
  uint64_t d3d11_superseded_ = 0;
  uint64_t d3d11_expired_ = 0;  // Subset of superseded: expired at publication.
  bool d3d11_seeking_ = false;
  bool d3d11_barrier_ = true;
  uint64_t d3d11_generation_ = 0;

  uint64_t d3d11_deferred_requests_ = 0;
  PlaybackRenderClock::time_point d3d11_deferred_since_{};

  // S/W rendering.

  std::unique_ptr<uint8_t[]> pixel_buffer_ = nullptr;

  // Notify when the new texture's first frame is ready. Initialization sends
  // its ID with a zero-size rectangle so the Dart controller can start
  // playback.
  std::function<void(int64_t, int64_t, int64_t)> texture_update_callback_ =
      [](int64_t, int64_t, int64_t) {};
};

#endif  // VIDEO_OUTPUT_H_
