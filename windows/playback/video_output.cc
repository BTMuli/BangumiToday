// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.

#include "video_output.h"

#include <algorithm>
#include <cstring>
#include <iomanip>
#include <sstream>
#include <thread>

#include "native_log.h"

// Limit the frame size to 1080p in software rendering.
// This is for performance reasons & to avoid allocating too much memory.
#define SW_RENDERING_MAX_WIDTH 1920
#define SW_RENDERING_MAX_HEIGHT 1080
#define SW_RENDERING_PIXEL_BUFFER_SIZE \
  (SW_RENDERING_MAX_WIDTH) * (SW_RENDERING_MAX_HEIGHT) * (4)

static_assert(PlaybackFrameInfo::kPresent == MPV_RENDER_FRAME_INFO_PRESENT,
              "libmpv PRESENT frame flag changed");
static_assert(PlaybackFrameInfo::kRedraw == MPV_RENDER_FRAME_INFO_REDRAW,
              "libmpv REDRAW frame flag changed");
static_assert(PlaybackFrameInfo::kRepeat == MPV_RENDER_FRAME_INFO_REPEAT,
              "libmpv REPEAT frame flag changed");
static_assert(PlaybackFrameInfo::kBlockVsync ==
                  MPV_RENDER_FRAME_INFO_BLOCK_VSYNC,
              "libmpv BLOCK_VSYNC frame flag changed");

namespace {
// The Dart preference was set before VideoController creation. This single
// pre-context read cannot block an existing renderer for this Player. Never
// synchronously query mpv from the active render/frame worker.
bool PreferNativeD3D11(mpv_handle* handle) {
  mpv_node preference{};
  const auto status = mpv_get_property(
      handle, "user-data/bangumi/preferred-renderer", MPV_FORMAT_NODE,
      &preference);
  if (status < 0) return true;  // Default: try hardware D3D11.
  const bool prefer_d3d11 =
      preference.format != MPV_FORMAT_STRING || !preference.u.string ||
      std::strcmp(preference.u.string, "angle") != 0;
  mpv_free_node_contents(&preference);
  return prefer_d3d11;
}

// Share the actual native D3D11 adapter with this Player. The render worker
// must never synchronously set mpv core properties.
void PublishNativeRenderer(mpv_handle* handle, const char* renderer) {
  constexpr uint64_t renderer_reply = (uint64_t{1} << 62) + 2;
  const auto status = mpv_set_property_async(
      handle, renderer_reply, "user-data/bangumi/d3d11-renderer",
      MPV_FORMAT_STRING, &renderer);
  if (status < 0) BangumiNativeLog(mpv_error_string(status), true);
}

void PublishRenderBackend(mpv_handle* handle, const char* backend) {
  constexpr uint64_t backend_reply = (uint64_t{1} << 62) + 3;
  const auto status = mpv_set_property_async(
      handle, backend_reply, "user-data/bangumi/render-backend",
      MPV_FORMAT_STRING, &backend);
  if (status < 0) BangumiNativeLog(mpv_error_string(status), true);
}

PlaybackFrameInfo FrameInfo(const mpv_render_frame_info& frame) {
  return {frame.flags, frame.target_time};
}
}  // namespace

VideoOutput::VideoOutput(int64_t handle, VideoOutputConfiguration configuration,
                         flutter::PluginRegistrarWindows* registrar,
                         ThreadPool* thread_pool_ref)
    : handle_(reinterpret_cast<mpv_handle*>(handle)),
      width_(configuration.width),
      height_(configuration.height),
      configuration_(configuration),
      registrar_(registrar),
      thread_pool_ref_(thread_pool_ref),
      render_queue_(
          [this](std::function<void()> task) {
            thread_pool_ref_->Post(std::move(task));
          },
          [this](bool force, double queue_ms, uint64_t requests) {
            ProcessRender(force, queue_ms, requests);
          }) {
  BangumiNativeLog("VideoOutput: creating render context");
  wchar_t diagnostics_flag[2]{};
  if (GetEnvironmentVariableW(L"BANGUMI_PLAYBACK_DIAGNOSTICS",
                              diagnostics_flag, 2) != 1 ||
      diagnostics_flag[0] != L'0') {
    frame_timings_ = std::make_unique<PlaybackFrameTimings>();
    texture_store_->first_import = std::make_unique<bangumi::TimingSamples>();
  }
  if (auto* view = registrar_->GetView())
    playback_window_ = GetAncestor(view->GetNativeWindow(), GA_ROOT);
  // The constructor must be invoked through the thread pool, because
  // |ANGLESurfaceManager| & libmpv render context creation can conflict with
  // the existing |Render| or |Resize| calls from another |VideoOutput|
  // instances (which will result in access violation).
  auto future = thread_pool_ref_->Post([&]() {
    mpv_set_option_string(handle_, "video-sync", "audio");
    mpv_set_option_string(handle_, "video-timing-offset", "0");
    // The preferred backend is per Player; explicit ANGLE skips the D3D11
    // attempt. Unsupported D3D11 falls through to ANGLE, then software.
    auto is_hardware_acceleration_enabled = false;
    if (configuration.enable_hardware_acceleration &&
        PreferNativeD3D11(handle_)) {
      is_hardware_acceleration_enabled = InitializeNativeD3D11();
    }
    // Attempt ANGLE after an unsupported/failed native initialization.
    if (configuration.enable_hardware_acceleration &&
        !is_hardware_acceleration_enabled) {
      try {
        // OpenGL context needs to be set before |mpv_render_context_create|.
        surface_manager_ = std::make_unique<ANGLESurfaceManager>(
            static_cast<int32_t>(width_.value_or(1)),
            static_cast<int32_t>(height_.value_or(1)));
        surface_manager_->MakeCurrent(true);
        Resize(width_.value_or(1), height_.value_or(1));
        mpv_opengl_init_params gl_init_params{
            [](auto, auto name) {
              return reinterpret_cast<void*>(eglGetProcAddress(name));
            },
            nullptr,
        };
        // GPU screenshots are dispatched through mpv_render_context_update.
        // This worker never synchronously queries the mpv core, and processes
        // update callbacks even when there is no new video frame.
        int advanced_control = 1;
        mpv_render_param params[] = {
            {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_OPENGL},
            {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl_init_params},
            {MPV_RENDER_PARAM_ADVANCED_CONTROL, &advanced_control},
            {MPV_RENDER_PARAM_INVALID, nullptr},
        };
        // Create render context.
        const auto status =
            mpv_render_context_create(&render_context_, handle_, params);
        if (status == 0) {
          mpv_render_context_set_update_callback(
              render_context_,
              [](void* context) {
                // Notify Flutter that a new frame is available. The actual
                // rendering will take place in the |Render| method, which will
                // be called by Flutter on the render thread.
                auto that = reinterpret_cast<VideoOutput*>(context);
                that->NotifyRender();
              },
              reinterpret_cast<void*>(this));
          // Set flag to true, indicating that H/W rendering is supported.
          is_hardware_acceleration_enabled = true;
          PublishRenderBackend(handle_, "angle");
          BangumiNativeLog("VideoOutput: using hardware rendering backend=angle");
          std::cout << "media_kit: VideoOutput: Using H/W rendering."
                    << std::endl;
        } else {
          BangumiNativeLog(mpv_error_string(status), true);
        }
      } catch (const std::exception& error) {
        BangumiNativeLog(error.what(), true);
      } catch (...) {
        BangumiNativeLog("Unknown hardware rendering initialization error", true);
      }
    }
    if (!is_hardware_acceleration_enabled) {
      surface_manager_.reset();
      BangumiNativeLog("VideoOutput: falling back to software rendering");
      std::cout << "media_kit: VideoOutput: Using S/W rendering." << std::endl;
      // Allocate a "large enough" buffer ahead of time.
      pixel_buffer_ =
          std::make_unique<uint8_t[]>(SW_RENDERING_PIXEL_BUFFER_SIZE);
      Resize(width_.value_or(1), height_.value_or(1));
      mpv_render_param params[] = {
          {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW},
          {MPV_RENDER_PARAM_INVALID, nullptr},
      };
      const auto status =
          mpv_render_context_create(&render_context_, handle_, params);
      if (status == 0) {
        mpv_render_context_set_update_callback(
            render_context_,
            [](void* context) {
              // Notify Flutter that a new frame is available. The actual
              // rendering will take place in the |Render| method, which will be
              // called by Flutter on the render thread.
              auto that = reinterpret_cast<VideoOutput*>(context);
              that->NotifyRender();
            },
            reinterpret_cast<void*>(this));
        PublishRenderBackend(handle_, "software");
        PublishNativeRenderer(handle_, "software renderer");
        native_renderer_identity_published_ = true;
      } else {
        BangumiNativeLog(mpv_error_string(status), true);
      }
    }
  });
  future.wait();
}

VideoOutput::~VideoOutput() {
  BangumiNativeLog("VideoOutput: disposal started");
  render_queue_.Close();
  destroyed_ = true;
  {
    // Finish any texture callback before the render context or surface is
    // freed.
    std::lock_guard<std::mutex> lock(texture_store_->mutex);
    texture_store_->closed = true;
    texture_store_->active_id = 0;
  }
  thread_pool_ref_
      ->Post([this]() {
        if (d3d11_surface_manager_) {
          try {
            d3d11_surface_manager_->DrainDiscarded();
          } catch (const std::exception& error) {
            BangumiNativeLog(error.what(), true);
          }
        }
        FlushRenderStatistics(PlaybackRenderClock::now());
        if (surface_manager_) {
          try {
            surface_manager_->MakeCurrent(true);
          } catch (const std::exception& error) {
            // A lost context must not skip mpv cleanup and leave its core
            // waiting forever for a render context that is being disposed.
            BangumiNativeLog(error.what(), true);
          }
        }
        if (native_renderer_identity_published_)
          PublishNativeRenderer(handle_, "");
        if (render_context_) {
          PublishRenderBackend(handle_, "");
          mpv_render_context_set_update_callback(render_context_, nullptr,
                                                 nullptr);
          mpv_render_context_free(render_context_);
          render_context_ = nullptr;
        }
        CloseD3D11Async();
        if (surface_manager_) {
          try {
            surface_manager_->MakeCurrent(false);
          } catch (const std::exception& error) {
            BangumiNativeLog(error.what(), true);
          }
        }
      })
      .wait();

  std::vector<int64_t> ids;
  std::vector<std::shared_future<void>> pending;
  {
    std::lock_guard<std::mutex> lock(texture_store_->mutex);
    for (const auto& entry : texture_store_->variants)
      ids.push_back(entry.first);
    for (const auto& entry : texture_store_->unregistering) {
      pending.push_back(entry.second);
    }
  }
  for (auto id : ids) pending.push_back(UnregisterTexture(id));
  for (auto& future : pending) future.wait();
  // EGL creation, rendering and destruction all use the same worker thread.
  thread_pool_ref_
      ->Post([this]() {
        surface_manager_.reset();
        d3d11_surface_manager_.reset();
        pixel_buffer_.reset();
      })
      .wait();
  std::lock_guard<std::mutex> lock(texture_store_->mutex);
  texture_id_ = 0;
  BangumiNativeLog("VideoOutput: disposal completed");
}

bool VideoOutput::InitializeNativeD3D11() {
  // Retain the tested default hardware producer selection. Do not route
  // through an unrelated GPU if Flutter's consumer uses another adapter:
  // legacy shared handles require the same DXGI adapter.
  try {
    Microsoft::WRL::ComPtr<IDXGIAdapter> consumer_adapter;
    Microsoft::WRL::ComPtr<IDXGIAdapter1> consumer_adapter1;
    DXGI_ADAPTER_DESC1 consumer_desc{};
    if (!registrar_->GetGraphicsAdapter(consumer_adapter.GetAddressOf()) ||
        !consumer_adapter ||
        FAILED(consumer_adapter.As(&consumer_adapter1)) ||
        FAILED(consumer_adapter1->GetDesc1(&consumer_desc)) ||
        (consumer_desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE)) {
      throw std::runtime_error("Flutter hardware DXGI adapter unavailable.");
    }
    d3d11_surface_manager_ = std::make_unique<D3D11SurfaceManager>(
        static_cast<int32_t>(width_.value_or(1)),
        static_cast<int32_t>(height_.value_or(1)));
    Microsoft::WRL::ComPtr<IDXGIDevice> producer_dxgi;
    Microsoft::WRL::ComPtr<IDXGIAdapter> producer_adapter;
    DXGI_ADAPTER_DESC producer_desc{};
    if (FAILED(d3d11_surface_manager_->device()->QueryInterface(
            IID_PPV_ARGS(&producer_dxgi))) ||
        FAILED(producer_dxgi->GetAdapter(&producer_adapter)) ||
        FAILED(producer_adapter->GetDesc(&producer_desc)) ||
        producer_desc.AdapterLuid.HighPart != consumer_desc.AdapterLuid.HighPart ||
        producer_desc.AdapterLuid.LowPart != consumer_desc.AdapterLuid.LowPart) {
      throw std::runtime_error(
          "Native D3D11 producer and Flutter consumer adapters differ.");
    }
    producer_luid_ = producer_desc.AdapterLuid;
    // Create the independent event client before the advanced render context
    // exists: no synchronous core calls from an active render worker.
    InitializeD3D11Async();
    if (d3d11_events_ &&
        mpv_observe_property(d3d11_events_, 1, "pause", MPV_FORMAT_FLAG) >= 0 &&
        mpv_observe_property(d3d11_events_, 2, "speed", MPV_FORMAT_DOUBLE) >= 0) {
      // Allow GPU work to start before the audio-timed display deadline.
      // Publication itself is delayed on the worker, not inside libmpv.
      d3d11_clocked_ =
          mpv_set_option_string(handle_, "video-timing-offset", "0.050") >= 0;
      if (d3d11_clocked_)
        BangumiNativeLog("VideoOutput: D3D11 timed publication render_lead_ms=50");
    }
    mpv_d3d11_init_params init{d3d11_surface_manager_->device()};
    int advanced_control = 1;
    mpv_render_param params[]{
        {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_D3D11},
        {MPV_RENDER_PARAM_D3D11_INIT_PARAMS, &init},
        {MPV_RENDER_PARAM_ADVANCED_CONTROL, &advanced_control},
        {MPV_RENDER_PARAM_INVALID, nullptr},
    };
    const auto status =
        mpv_render_context_create(&render_context_, handle_, params);
    if (status < 0) throw std::runtime_error(mpv_error_string(status));
    Resize(width_.value_or(1), height_.value_or(1));
    mpv_render_context_set_update_callback(
        render_context_,
        [](void* context) { static_cast<VideoOutput*>(context)->NotifyRender(); },
        this);
    const auto& adapter = d3d11_surface_manager_->adapter_name();
    if (!adapter.empty()) {
      PublishNativeRenderer(handle_, adapter.c_str());
      native_renderer_identity_published_ = true;
    }
    PublishRenderBackend(handle_, "d3d11");
    BangumiNativeLog("VideoOutput: native D3D11 direct rendering "
                     "backend=d3d11 explicit_frame_copies=0");
    return true;
  } catch (const std::exception& error) {
    BangumiNativeLog(error.what(), true);
  } catch (...) {
    BangumiNativeLog("Unknown native D3D11 initialization error", true);
  }
  if (render_context_) {
    mpv_render_context_free(render_context_);
    render_context_ = nullptr;
  }
  if (d3d11_clocked_) mpv_set_option_string(handle_, "video-timing-offset", "0");
  CloseD3D11Async();
  d3d11_surface_manager_.reset();
  BangumiNativeLog("VideoOutput: native D3D11 unavailable; retrying ANGLE");
  return false;
}

void VideoOutput::InitializeD3D11Async() {
  // The clock/timer is useful even when GPU completion is synchronous.
  bool enable_async = d3d11_surface_manager_->SupportsAsync();
  wchar_t flag[2]{};
  if (GetEnvironmentVariableW(L"BANGUMI_D3D11_ASYNC", flag, 2) == 1) {
    if (flag[0] == L'0') enable_async = false;
    d3d11_async_forced_ = flag[0] == L'1';
  }
  d3d11_completion_timer_ = CreateWaitableTimerExW(
      nullptr, nullptr, 0x00000002, TIMER_MODIFY_STATE | SYNCHRONIZE);
  if (d3d11_completion_timer_) {
    d3d11_completion_wait_ = CreateThreadpoolWait(
        [](PTP_CALLBACK_INSTANCE, void* context, PTP_WAIT, TP_WAIT_RESULT) {
          auto* self = static_cast<VideoOutput*>(context);
          self->d3d11_completion_armed_ = false;
          // Never touch mpv, textures or the immediate context here.
          try {
            self->render_queue_.RequestPoll();
          } catch (...) {
          }
        }, this, nullptr);
  }
  if (d3d11_completion_wait_)
    d3d11_events_ = mpv_create_weak_client(handle_, "bt_d3d11_async");
  if (!d3d11_events_) {
    CloseD3D11Async();
    BangumiNativeLog("VideoOutput: D3D11 asynchronous wake unavailable; using synchronous publication");
    return;
  }
  // This independent client never consumes media_kit's event queue. Keep
  // only the lifecycle/discontinuity messages needed to protect snapshots.
  for (int i = MPV_EVENT_NONE + 1; i <= MPV_EVENT_HOOK; ++i) {
    const bool needed = i == MPV_EVENT_SEEK ||
                        i == MPV_EVENT_CLIENT_MESSAGE ||
                        i == MPV_EVENT_START_FILE ||
                        i == MPV_EVENT_END_FILE ||
                        i == MPV_EVENT_PLAYBACK_RESTART ||
                        i == MPV_EVENT_VIDEO_RECONFIG ||
                        i == MPV_EVENT_SHUTDOWN ||
                        i == MPV_EVENT_QUEUE_OVERFLOW ||
                        i == MPV_EVENT_PROPERTY_CHANGE;
    if (!needed) mpv_request_event(d3d11_events_, static_cast<mpv_event_id>(i), 0);
  }
  mpv_set_wakeup_callback(
      d3d11_events_,
      [](void* context) {
        try {
          static_cast<VideoOutput*>(context)->render_queue_.RequestPoll();
        } catch (...) {
        }
      }, this);
  d3d11_async_enabled_ = enable_async;
  if (enable_async)
    BangumiNativeLog(d3d11_async_forced_
        ? "VideoOutput: D3D11 asynchronous publication mode=forced max_in_flight=2"
        : "VideoOutput: D3D11 asynchronous publication mode=adaptive max_in_flight=2");
}

void VideoOutput::CloseD3D11Async() {
  paused_redraw_.reset();
  InvalidateD3D11Ready();
  d3d11_clocked_ = false;
  d3d11_async_enabled_ = false;
  if (d3d11_completion_wait_) {
    SetThreadpoolWait(d3d11_completion_wait_, nullptr, nullptr);
    if (d3d11_completion_timer_)
      CancelWaitableTimer(d3d11_completion_timer_);
    WaitForThreadpoolWaitCallbacks(d3d11_completion_wait_, TRUE);
    CloseThreadpoolWait(d3d11_completion_wait_);
    d3d11_completion_wait_ = nullptr;
  }
  d3d11_completion_armed_ = false;
  if (d3d11_completion_timer_) {
    CloseHandle(d3d11_completion_timer_);
    d3d11_completion_timer_ = nullptr;
  }
  if (d3d11_events_) {
    mpv_set_wakeup_callback(d3d11_events_, nullptr, nullptr);
    mpv_destroy(d3d11_events_);
    d3d11_events_ = nullptr;
  }
  d3d11_deferred_requests_ = 0;

  d3d11_deferred_since_ = {};
}

bool VideoOutput::ReadD3D11Events() {
  if (!d3d11_events_) return true;
  for (;;) {
    const auto* event = mpv_wait_event(d3d11_events_, 0);
    if (event->event_id == MPV_EVENT_NONE) return true;
    bool invalidate = false;
    bool redraw = false;
    switch (event->event_id) {
      case MPV_EVENT_CLIENT_MESSAGE: {
        const auto* message =
            static_cast<mpv_event_client_message*>(event->data);
        if (message && message->num_args == 3 &&
            std::strcmp(message->args[0], "bt-paused-redraw") == 0 &&
            message->args[1][0] == '@') {
          // Copy event-owned strings before the next mpv_wait_event. A newer
          // transition supersedes any request still waiting on this worker.
          paused_redraw_ = PausedRedraw{message->args[1], message->args[2]};
          // mpv can deliver this message before the pause property change.
          // In that case the pause event below will schedule the redraw.
          if (d3d11_paused_.value_or(false)) render_queue_.Request(true);
        }
        break;
      }
      case MPV_EVENT_SEEK:
      case MPV_EVENT_START_FILE:
        paused_redraw_.reset();
        d3d11_seeking_ = true;
        invalidate = true;
        break;
      case MPV_EVENT_PLAYBACK_RESTART:
        d3d11_seeking_ = false;
        invalidate = true;
        redraw = d3d11_paused_.value_or(false);
        break;
      case MPV_EVENT_VIDEO_RECONFIG:
        invalidate = true;
        break;
      case MPV_EVENT_END_FILE: {
        paused_redraw_.reset();
        const auto* end = static_cast<mpv_event_end_file*>(event->data);
        // The final completed frame is still useful at natural EOF.
        invalidate = !end || end->reason != MPV_END_FILE_REASON_EOF;
        d3d11_seeking_ = invalidate;
        break;
      }
      case MPV_EVENT_PROPERTY_CHANGE: {
        const auto* property = static_cast<mpv_event_property*>(event->data);
        if (!property || !property->data) break;
        if (event->reply_userdata == 1 && property->format == MPV_FORMAT_FLAG) {
          const bool paused = *static_cast<int*>(property->data) != 0;
          invalidate = d3d11_paused_ && *d3d11_paused_ != paused;
          // A pause after early rendering must show the current paused image,
          // not publish a snapshot scheduled against the old clock later.
          redraw = paused && (invalidate || paused_redraw_.has_value());
          if (invalidate && !paused) paused_redraw_.reset();
          d3d11_paused_ = paused;
        } else if (event->reply_userdata == 2 &&
                   property->format == MPV_FORMAT_DOUBLE) {
          const double speed = *static_cast<double*>(property->data);
          invalidate = d3d11_speed_ && *d3d11_speed_ != speed;
          d3d11_speed_ = speed;
        }
        break;
      }
      case MPV_EVENT_QUEUE_OVERFLOW:
        paused_redraw_.reset();
        invalidate = true;
        d3d11_async_enabled_ = false;
        break;
      case MPV_EVENT_SHUTDOWN:
        // Weak clients must detach on shutdown; free the render context first.
        d3d11_surface_manager_->DiscardPending();
        try {
          d3d11_surface_manager_->DrainDiscarded();
        } catch (const std::exception& error) {
          BangumiNativeLog(error.what(), true);
        }
        if (render_context_) {
          mpv_render_context_set_update_callback(render_context_, nullptr, nullptr);
          mpv_render_context_free(render_context_);
          render_context_ = nullptr;
        }
        CloseD3D11Async();
        return false;
      default:
        break;
    }
    if (invalidate) {
      ++d3d11_generation_;
      frame_scheduler_.Invalidate();
      d3d11_async_policy_.Reset();
      d3d11_barrier_ = true;
      InvalidateD3D11Ready();
      d3d11_surface_manager_->DiscardPending();
    }
    if (redraw) render_queue_.Request(true);
  }
}

bool VideoOutput::ArmD3D11Completion(int64_t delay_ns) {
  if (!d3d11_completion_wait_ || destroyed_) return false;
  if (d3d11_completion_armed_.exchange(true)) return true;
  LARGE_INTEGER due{};
  // Relative 100 ns ticks; round up so a wake cannot publish early.
  due.QuadPart = -(std::max)(int64_t{1}, (delay_ns + 99) / 100);
  if (!SetWaitableTimer(d3d11_completion_timer_, &due, 0, nullptr, nullptr,
                       FALSE)) {
    d3d11_completion_armed_ = false;
    return false;
  }
  SetThreadpoolWait(d3d11_completion_wait_, d3d11_completion_timer_, nullptr);
  return true;
}

void VideoOutput::InvalidateD3D11Ready() {
  d3d11_ready_.reset();
  d3d11_publication_policy_.Reset();
}

void VideoOutput::PublishD3D11Ready() {
  if (!ReadD3D11Events() || !d3d11_ready_ || destroyed_) return;
  auto& sample = d3d11_ready_->sample;
  const auto now = mpv_get_time_ns(handle_);
  const bool protected_frame =
      sample.protect_publication || texture_update_pending_ ||
      d3d11_barrier_ || d3d11_seeking_;
  bool newer_due = false;
  if (!protected_frame && sample.interval_ns > 0 &&
      now - sample.target_time_ns >= sample.interval_ns) {
    const auto pending = d3d11_surface_manager_->PendingTargetTime();
    newer_due = pending > sample.target_time_ns && pending <= now;
    if (!newer_due) {
      // The sync path can have a newer frame waiting in mpv rather than in
      // the GPU queue. Query only when a completed frame is already expired.
      mpv_render_frame_info next{};
      if (mpv_render_context_get_info(
              render_context_, {MPV_RENDER_PARAM_NEXT_FRAME_INFO, &next}) >= 0) {
        constexpr uint64_t untimed = PlaybackFrameInfo::kRedraw |
                                     PlaybackFrameInfo::kRepeat |
                                     PlaybackFrameInfo::kBlockVsync;
        newer_due = (next.flags & PlaybackFrameInfo::kPresent) &&
                    !(next.flags & untimed) &&
                    next.target_time > sample.target_time_ns &&
                    next.target_time <= now;
      }
    }
  }
  if (d3d11_publication_policy_.ShouldDiscard(
          sample.target_time_ns, sample.interval_ns, now, newer_due,
          protected_frame)) {
    // Count a completed but replaced frame once, using the existing native
    // loss counters. Never discard the only/final picture during starvation.
    ++d3d11_superseded_;
    ++d3d11_expired_;
    ++superseded_total_;
    PublishRenderDrops(PlaybackRenderClock::now());
    d3d11_ready_.reset();
    if (!d3d11_surface_manager_->HasPending()) render_queue_.Request();
    return;
  }
  const auto publishing = PlaybackRenderClock::now();
  StoreGpuFrame(&sample);
  PublishFrame(&sample);
  d3d11_barrier_ = false;
  sample.finished = PlaybackRenderClock::now();
  sample.elapsed_ms += PlaybackRenderMilliseconds(sample.finished - publishing);
  // elapsed_ms was captured at GPU completion; intentional deadline waiting
  // must not be mistaken for rendering cost or trigger adaptive async mode.
  RecordRender(sample, true, nullptr, false);
  d3d11_ready_.reset();
  // Do not allocate the next target before an already-ready frame's deadline.
  if (!d3d11_surface_manager_->HasPending()) PrefetchSnapshot();
}

void VideoOutput::PollD3D11Frames(bool block) {
  for (;;) {
    if (!ReadD3D11Events() || destroyed_) return;
    if (d3d11_ready_) {
      const auto now = mpv_get_time_ns(handle_);
      const auto delay = PlaybackPublicationPolicy::WaitNs(
          d3d11_ready_->sample.target_time_ns, now);
      if (delay > 0) {
        // Keep the completed immutable texture private until its deadline.
        // The manager still owns it; do not retire another target over it.
        if (ArmD3D11Completion((std::min)(
                delay, PlaybackPublicationPolicy::kMaxDeadlineWakeNs))) return;
        d3d11_async_enabled_ = false;
        d3d11_async_policy_.Reset();
        // Exceptional timer failure only: never expose an early frame.
        std::this_thread::sleep_for(std::chrono::nanoseconds(
            (std::min)(delay, PlaybackPublicationPolicy::kMaxDeadlineWakeNs)));
        continue;
      }
      const auto pending = d3d11_surface_manager_->PendingTargetTime();
      if (d3d11_ready_->sample.protect_publication || texture_update_pending_ ||
          d3d11_barrier_ || !d3d11_surface_manager_->HasPending() ||
          pending > now) {
        PublishD3D11Ready();
        continue;
      }
    }
    if (!d3d11_surface_manager_->HasPending()) return;
    const auto generation = d3d11_generation_;
    // A ready frame is not held back for another GPU query. Coalesce only
    // already-completed due frames; later targets get their own deadline.
    auto completed = d3d11_surface_manager_->Poll(block && !d3d11_ready_);
    if (!completed) {
      PublishD3D11Ready();
      if (!render_context_ || ArmD3D11Completion()) return;
      BangumiNativeLog("VideoOutput: D3D11 completion wake failed; using synchronous publication", true);
      d3d11_async_enabled_ = false;
      d3d11_async_policy_.Reset();
      block = true;
      continue;
    }
    auto& sample = completed->sample;
    sample.finished = PlaybackRenderClock::now();
    sample.elapsed_ms = PlaybackRenderMilliseconds(sample.finished - completed->started);
    if (!ReadD3D11Events()) return;
    if (completed->error) {
      try {
        std::rethrow_exception(completed->error);
      } catch (const PlaybackGraphicsDeviceLost&) {
        throw;
      } catch (const std::exception& error) {
        RecordRender(sample, false, error.what());
        throw;
      } catch (...) {
        RecordRender(sample, false, "Unknown native render exception");
        throw std::runtime_error("Unknown native render exception");
      }
    }
    if (completed->published && generation == d3d11_generation_) {
      ObserveCompletedFrame(sample);
      if (d3d11_ready_) {
        ++d3d11_superseded_;
        ++superseded_total_;
      }
      d3d11_ready_ = std::move(completed);
    }
  }
}

void VideoOutput::FallbackD3D11Async(const char* reason) {
  BangumiNativeLog(reason, true);
  BangumiNativeLog("VideoOutput: D3D11 async failure; retrying synchronous publication", true);
  d3d11_async_enabled_ = false;
  d3d11_async_policy_.Reset();
  d3d11_barrier_ = true;
  ++d3d11_generation_;
  frame_scheduler_.Invalidate();
  InvalidateD3D11Ready();
  try {
    // If the device is still usable, retire outstanding work and redraw on
    // the original synchronous native path. Never reuse an unfinished target.
    d3d11_surface_manager_->DrainDiscarded();
  } catch (const PlaybackGraphicsDeviceLost&) {
    RecoverSoftwareRendering();
    return;
  } catch (const std::exception& error) {
    BangumiNativeLog(error.what(), true);
    RecoverSoftwareRendering(
        "VideoOutput: D3D11 work could not retire; recovering software output");
    return;
  }
  if (render_context_) render_queue_.Request(true);
}

void VideoOutput::NotifyRender() { render_queue_.Request(); }

void VideoOutput::UpdatePresentation() {
  const auto state = ReadPlaybackPresentation(playback_window_);
  const bool changed = state != gpu_scheduling_.state();
  if (changed) {
    // Split counters before changing the label on the render worker.
    const auto now = PlaybackRenderClock::now();
    FlushRenderStatistics(now);
    statistics_since_ = now;
  }
  const bool boost = gpu_scheduling_.Update(state);
  if (!d3d11_surface_manager_) return;
  if (boost == boost_requested_ &&
      (boost || !boost_applied_ || PlaybackRenderClock::now() < restore_retry_))
    return;
  if (!changed) FlushRenderStatistics(PlaybackRenderClock::now());
  boost_requested_ = boost;
  if (boost == boost_applied_) return;

  // This device is private to the video producer. Leave non-default driver
  // settings alone, and never change the Flutter device or process priority.
  Microsoft::WRL::ComPtr<IDXGIDevice> dxgi;
  HRESULT hr = d3d11_surface_manager_->device()->QueryInterface(
      IID_PPV_ARGS(&dxgi));
  int previous = 0;
  if (SUCCEEDED(hr)) hr = dxgi->GetGPUThreadPriority(&previous);
  if (SUCCEEDED(hr) && previous == (boost ? 0 : 2)) {
    hr = dxgi->SetGPUThreadPriority(boost ? 2 : 0);
    if (SUCCEEDED(hr)) boost_applied_ = boost;
  } else if (SUCCEEDED(hr) && !boost) {
    // Another component has already replaced our priority.
    boost_applied_ = false;
  }
  if (FAILED(hr) && !boost)
    restore_retry_ = PlaybackRenderClock::now() + std::chrono::seconds(5);
  char message[256]{};
  _snprintf_s(message, sizeof(message), _TRUNCATE,
              "VideoOutput handle=%p presentation=%s gpu_boost_requested=%d "
              "gpu_boost_applied=%d previous_priority=%d hr=0x%08lX",
              handle_, PresentationName(state), boost, boost_applied_, previous,
              static_cast<unsigned long>(hr));
  BangumiNativeLog(message, FAILED(hr));
}

void VideoOutput::ProcessRender(bool force, double queue_ms,
                                uint64_t requests) {
  if (destroyed_ || !render_context_) return;
  if (!d3d11_surface_manager_ && !force && !requests) return;
  if (!d3d11_surface_manager_) UpdatePresentation();
  const auto started = PlaybackRenderClock::now();
  PlaybackRenderSample sample;
  sample.size_request = size_request_;
  sample.queue_ms = queue_ms;
  sample.requests = requests;
  sample.force = force;
  std::optional<PausedRedraw> redraw;
  try {
    if (d3d11_surface_manager_) {
      try {
        if (!ReadD3D11Events()) return;
        if (force) {
          // Only this forced Draw can satisfy the request. Polling an older
          // completion, an exception, or a later regular frame cannot.
          if (d3d11_paused_.value_or(false) && !d3d11_seeking_)
            redraw = std::exchange(paused_redraw_, std::nullopt);
          InvalidateD3D11Ready();
          d3d11_surface_manager_->DiscardPending();
        } else {
          PollD3D11Frames();
        }
      } catch (const PlaybackGraphicsDeviceLost&) {
        throw;
      } catch (const std::exception& error) {
        FallbackD3D11Async(error.what());
        return;
      }
      if (!render_context_) return;
      if (!force && (d3d11_ready_ || !d3d11_surface_manager_->HasCapacity())) {
        if (requests && d3d11_deferred_since_ == PlaybackRenderClock::time_point{})
          d3d11_deferred_since_ = started - std::chrono::duration_cast<
              PlaybackRenderClock::duration>(std::chrono::duration<double, std::milli>(queue_ms));
        d3d11_deferred_requests_ += requests;
        return;  // Do not consume mpv's update while the queue is full.
      }
      if (d3d11_deferred_requests_) {
        sample.requests += std::exchange(d3d11_deferred_requests_, uint64_t{0});
        sample.queue_ms = (std::max)(sample.queue_ms,
            PlaybackRenderMilliseconds(started - d3d11_deferred_since_));
        d3d11_deferred_since_ = {};
      }
      if (!force && !sample.requests) return;  // Completion-only wake.
    }
    if (d3d11_surface_manager_) UpdatePresentation();
    sample.sequence = ++render_sequence_;
    {
      ScopedPlaybackTiming timing(&sample, PlaybackRenderStage::retire);
      RetireSampledTextures();
    }
    uint64_t updates;
    mpv_render_frame_info next_frame{};
    {
      ScopedPlaybackTiming timing(&sample, PlaybackRenderStage::update);
      if (surface_manager_) surface_manager_->MakeCurrent(true, &sample);
      // Read the deadline while the update's GL context is already current.
      // This render API query never synchronously waits for the mpv core.
      int result = 0;
      auto update_and_info = [&]() {
        updates = mpv_render_context_update(render_context_);
        if (force || (updates & MPV_RENDER_UPDATE_FRAME)) {
          result = mpv_render_context_get_info(
              render_context_, {MPV_RENDER_PARAM_NEXT_FRAME_INFO, &next_frame});
        }
      };
      if (d3d11_surface_manager_)
        d3d11_surface_manager_->WithContext(update_and_info);
      else
        update_and_info();
      if (surface_manager_) surface_manager_->MakeCurrent(false, &sample);
      if (result < 0) {
        throw std::runtime_error("Unable to get the next video frame deadline.");
      }
    }
    if (!force && !(updates & MPV_RENDER_UPDATE_FRAME)) return;
    {
      ScopedPlaybackTiming timing(&sample, PlaybackRenderStage::resize);
      CheckAndResize(&sample);
    }
    if (SkipLateFrame(&sample, next_frame)) {
      sample.finished = PlaybackRenderClock::now();
      sample.elapsed_ms = PlaybackRenderMilliseconds(sample.finished - started);
      RecordSkip(sample);
      PrefetchSnapshot();
      return;
    }
    constexpr uint64_t untimed = PlaybackFrameInfo::kRedraw |
                                 PlaybackFrameInfo::kRepeat |
                                 PlaybackFrameInfo::kBlockVsync;
    const bool timed_native =
        d3d11_surface_manager_ && !force &&
        (next_frame.flags & PlaybackFrameInfo::kPresent) &&
        !(next_frame.flags & untimed) && next_frame.target_time > 0;
    const bool asynchronous =
        timed_native && !texture_update_pending_ && !d3d11_barrier_ &&
        !d3d11_seeking_ && d3d11_async_enabled_ &&
        (d3d11_async_forced_ ||
         d3d11_async_policy_.active(sample.scheduler_generation));
    if (timed_native && (d3d11_clocked_ || asynchronous)) {
      try {
        d3d11_surface_manager_->Submit(
            [this](ID3D11Texture2D* target) { RenderNativeTarget(target); },
            sample, started);
      } catch (const PlaybackGraphicsDeviceLost&) {
        throw;
      } catch (const std::exception& error) {
        sample.finished = PlaybackRenderClock::now();
        sample.elapsed_ms = PlaybackRenderMilliseconds(sample.finished - started);
        RecordRender(sample, false, error.what());
        FallbackD3D11Async(error.what());
        return;
      }
      // First completion check allows driver submission exactly as in the
      // synchronous path. Unfinished frames are revisited by one-shot wakes.
      try {
        PollD3D11Frames(!asynchronous);
      } catch (const PlaybackGraphicsDeviceLost&) {
        throw;
      } catch (const std::exception& error) {
        FallbackD3D11Async(error.what());
        return;
      }
      return;
    }
    // Keep the original sync recovery for a native renderer whose timing
    // option could not be enabled, rather than discard the tail on mode exit.
    if (timed_native && d3d11_surface_manager_->HasPending()) {
      PollD3D11Frames(true);
      if (!render_context_) return;
    }
    // Forced/untimed redraws and resize barriers supersede scheduled images.
    // No held texture may survive a synchronous Draw that replaces it.
    if (d3d11_surface_manager_) InvalidateD3D11Ready();
    if (!Render(&sample)) return;
    if (d3d11_surface_manager_) d3d11_barrier_ = false;
    if (redraw && d3d11_events_ && !destroyed_) {
      // Draw drained older submissions and waited for GPU completion. The
      // immutable texture is now registered and Flutter accepted the update.
      const auto texture = std::to_string(texture_id_);
      const char* reply[]{"script-message-to", redraw->client.c_str(),
                          "bt-paused-published", redraw->token.c_str(),
                          texture.c_str(), nullptr};
      const auto status = mpv_command_async(d3d11_events_, 0, reply);
      if (status < 0) BangumiNativeLog(mpv_error_string(status), true);
    }
  } catch (const PlaybackGraphicsDeviceLost& error) {
    sample.device_lost = true;
    sample.finished = PlaybackRenderClock::now();
    sample.elapsed_ms = PlaybackRenderMilliseconds(sample.finished - started);
    RecordRender(sample, false, error.what());
    RecoverSoftwareRendering();
    return;
  } catch (const std::exception& error) {
    sample.finished = PlaybackRenderClock::now();
    sample.elapsed_ms = PlaybackRenderMilliseconds(sample.finished - started);
    RecordRender(sample, false, error.what());
    if (d3d11_surface_manager_ && d3d11_surface_manager_->HasPending()) {
      // A timed-out synchronous barrier cannot safely reuse its target.
      RecoverSoftwareRendering(
          "VideoOutput: D3D11 synchronous work could not retire; recovering software output");
      return;
    }
    throw;
  } catch (...) {
    sample.finished = PlaybackRenderClock::now();
    sample.elapsed_ms = PlaybackRenderMilliseconds(sample.finished - started);
    RecordRender(sample, false, "Unknown render exception");
    throw;
  }
  sample.finished = PlaybackRenderClock::now();
  sample.elapsed_ms = PlaybackRenderMilliseconds(sample.finished - started);
  RecordRender(sample, true);
  PrefetchSnapshot();
}

bool VideoOutput::SkipLateFrame(PlaybackRenderSample* sample,
                               const mpv_render_frame_info& frame) {
  const auto now = mpv_get_time_ns(handle_);
  sample->target_time_ns = frame.target_time;
  sample->frame_flags = frame.flags;
  if (frame.target_time > 0 && now > frame.target_time)
    sample->lateness_ms = (now - frame.target_time) / 1'000'000.0;
  const auto info = FrameInfo(frame);
  const auto old_generation = frame_scheduler_.generation();
  const bool skip_frame = frame_scheduler_.ShouldSkip(
      info, now, sample->force,
      texture_update_pending_ || (d3d11_surface_manager_ && d3d11_barrier_));
  if (d3d11_surface_manager_ && old_generation != frame_scheduler_.generation()) {
    ++d3d11_generation_;
    d3d11_async_policy_.Reset();
    InvalidateD3D11Ready();
    d3d11_surface_manager_->DiscardPending();
  }
  sample->interval_ns = frame_scheduler_.IntervalFor(info, sample->force);
  sample->scheduler_generation = frame_scheduler_.generation();
  sample->protect_publication = sample->force || texture_update_pending_ ||
      (d3d11_surface_manager_ && (d3d11_barrier_ || d3d11_seeking_)) ||
      frame_scheduler_.requires_progress();
  if (!skip_frame) return false;

  // Acknowledge the frame to mpv, allowing its audio clock to advance the VO.
  // This deliberately bypasses Draw/Read, glFinish, snapshot allocation and
  // the GPU copy. A skipped frame must never notify Flutter of a new texture.
  int skip = 1;
  int block = 0;
  mpv_render_param params[]{
      {MPV_RENDER_PARAM_SKIP_RENDERING, &skip},
      {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block},
      {MPV_RENDER_PARAM_INVALID, nullptr},
  };
  ScopedPlaybackTiming timing(sample, PlaybackRenderStage::mpv_render);
  if (surface_manager_) surface_manager_->MakeCurrent(true, sample);
  int result = 0;
  auto render = [&]() {
    result = mpv_render_context_render(render_context_, params);
  };
  if (d3d11_surface_manager_)
    d3d11_surface_manager_->WithContext(render);
  else
    render();
  if (surface_manager_) surface_manager_->MakeCurrent(false, sample);
  if (result < 0) {
    throw std::runtime_error("Unable to skip the overdue video frame.");
  }
  return true;
}

void VideoOutput::RecoverSoftwareRendering(const char* reason) {
  FlushRenderStatistics(PlaybackRenderClock::now());
  // The lost EGL context cannot service update callbacks or be retried. Free
  // the old render context on its worker so the core can make progress again.
  BangumiNativeLog(reason ? reason :
      "VideoOutput: GPU device lost; recovering software output", true);
  PublishRenderBackend(handle_, "");
  mpv_render_context_set_update_callback(render_context_, nullptr, nullptr);
  mpv_render_context_free(render_context_);
  render_context_ = nullptr;
  if (d3d11_clocked_) {
    double offset = 0.0;
    constexpr uint64_t reply = (uint64_t{1} << 62) + 5;
    mpv_set_property_async(handle_, reply, "video-timing-offset",
                           MPV_FORMAT_DOUBLE, &offset);
  }
  CloseD3D11Async();
  surface_manager_.reset();
  d3d11_surface_manager_.reset();
  boost_requested_ = boost_applied_ = false;
  // Clear any stale GL or native adapter evidence even after ANGLE loss.
  PublishNativeRenderer(handle_, "software renderer");
  native_renderer_identity_published_ = true;

  // Mutations are queued, never synchronously dispatched from the render
  // worker. Reinitialize decoding on the CPU after its D3D device was removed.
  // media_kit owns the client's low request IDs; keep native recovery replies
  // outside that range so they cannot complete a Dart command's waiter.
  constexpr uint64_t recovery_reply = uint64_t{1} << 62;
  const char* hwdec = "no";
  const auto decode_status = mpv_set_property_async(
      handle_, recovery_reply, "hwdec", MPV_FORMAT_STRING, &hwdec);
  if (decode_status < 0) BangumiNativeLog(mpv_error_string(decode_status), true);
  const char* remove_ai[]{"vf", "remove", "@bt-janai", nullptr};
  const auto filter_status =
      mpv_command_async(handle_, recovery_reply + 1, remove_ai);
  if (filter_status < 0) BangumiNativeLog(mpv_error_string(filter_status), true);
  pixel_buffer_ = std::make_unique<uint8_t[]>(SW_RENDERING_PIXEL_BUFFER_SIZE);
  if (width_)
    width_ = std::clamp(*width_, int64_t{0}, int64_t{SW_RENDERING_MAX_WIDTH});
  if (height_)
    height_ =
        std::clamp(*height_, int64_t{0}, int64_t{SW_RENDERING_MAX_HEIGHT});
  Resize((std::max)(int64_t{1}, width_.value_or(1)),
         (std::max)(int64_t{1}, height_.value_or(1)));
  mpv_render_param params[]{
      {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW},
      {MPV_RENDER_PARAM_INVALID, nullptr},
  };
  const auto status =
      mpv_render_context_create(&render_context_, handle_, params);
  if (status < 0) {
    render_queue_.Close();
    BangumiNativeLog(mpv_error_string(status), true);
    throw std::runtime_error("Unable to recover software video output.");
  }
  mpv_render_context_set_update_callback(
      render_context_,
      [](void* context) { static_cast<VideoOutput*>(context)->NotifyRender(); },
      this);
  PublishRenderBackend(handle_, "software");
  render_queue_.Request(true);
}

void VideoOutput::PublishRenderDrops(PlaybackRenderClock::time_point now) {
  // Publish both lifetime counters together. A statistics flush, resize or
  // mode switch must not look like a counter reset to the Dart monitor.
  const auto total = deadline_skips_ + superseded_total_;
  if (total == reported_drops_ || now < next_drop_report_) return;
  next_drop_report_ = now + std::chrono::milliseconds(250);
  char counts[48]{};
  _snprintf_s(counts, sizeof(counts), _TRUNCATE, "%llu,%llu",
              deadline_skips_, superseded_total_);
  const char* value = counts;
  constexpr uint64_t reply = (uint64_t{1} << 62) + 4;
  if (mpv_set_property_async(handle_, reply, "user-data/bangumi/render-drops",
                             MPV_FORMAT_STRING, &value) >= 0)
    reported_drops_ = total;
}

void VideoOutput::RecordSkip(PlaybackRenderSample& sample) {
  sample.texture = texture_id_;
  sample.width = width();
  sample.height = height();
  ++deadline_skips_;
  PublishRenderDrops(sample.finished);
  render_statistics_.RecordSkip(sample);
  // Skipping still calls the renderer and can block. Record the complete
  // attempt after its scoped stage timing ends, including skip-only intervals.
  if (sample.finished - statistics_since_ >= std::chrono::seconds(60) ||
      ((sample.elapsed_ms >= 50 || sample.queue_ms >= 50) &&
       sample.finished - last_slow_report_ >= std::chrono::seconds(5))) {
    FlushRenderStatistics(sample.finished);
  }
}

void VideoOutput::PrefetchSnapshot() {
  if (!surface_manager_ && !d3d11_surface_manager_) return;
  const auto started = PlaybackRenderClock::now();
  try {
    const bool prepared = d3d11_surface_manager_
                              ? d3d11_surface_manager_->PrepareSnapshot()
                              : surface_manager_->PrepareSnapshot();
    if (!prepared) return;
  } catch (const std::exception&) {
    // The next rendered frame retries allocation on the frame path and reports
    // a lost device or a persistent failure there.
    return;
  }
  const auto elapsed = PlaybackRenderMilliseconds(PlaybackRenderClock::now() - started);
  render_statistics_.RecordPrefetch(elapsed);
  if (frame_timings_) frame_timings_->prefetch.Add(elapsed);
}

void VideoOutput::LogRenderSample(const PlaybackRenderSample& sample,
                                  const char* kind, const char* error) {
  char stages[1024]{};
  size_t used = 0;
  for (size_t i = 0; i < sample.stages.size(); ++i) {
    const auto count = _snprintf_s(
        stages + used, sizeof(stages) - used, _TRUNCATE, "%s=%.2f ",
        PlaybackRenderStageName(static_cast<PlaybackRenderStage>(i)),
        sample.stages[i]);
    if (count < 0) break;
    used += static_cast<size_t>(count);
  }
  char message[2048]{};
  _snprintf_s(
      message, sizeof(message), _TRUNCATE,
      "VideoOutput %s handle=%p backend=%s sequence=%llu size_request=%llu "
      "texture=%lld size=%lldx%lld force=%d requests=%llu gpu_polls=%llu "
      "queue_ms=%.2f render_ms=%.2f age_ms=%.2f "
      "gpu_wait_start_steady_us=%lld target_time_ns=%lld frame_flags=%llu "
      "lateness_ms=%.2f output_lateness_ms=%.2f "
      "failed_stage=%s stages_ms={%s} error=%s",
      kind, handle_,
      d3d11_surface_manager_ ? "d3d11" : surface_manager_ ? "angle" : "software",
      sample.sequence, sample.size_request,
      static_cast<long long>(sample.texture),
      static_cast<long long>(sample.width),
      static_cast<long long>(sample.height), sample.force ? 1 : 0,
      sample.requests, sample.gpu_polls, sample.queue_ms, sample.elapsed_ms,
      PlaybackRenderMilliseconds(PlaybackRenderClock::now() - sample.finished),
      static_cast<long long>(std::chrono::duration_cast<std::chrono::microseconds>(
          sample.gpu_wait_started.time_since_epoch()).count()),
      static_cast<long long>(sample.target_time_ns), sample.frame_flags,
      sample.lateness_ms, sample.output_lateness_ms,
      sample.failed_stage ? sample.failed_stage : "none", stages,
      error ? error : "none");
  BangumiNativeLog(message, error != nullptr);
}

void VideoOutput::ObserveCompletedFrame(const PlaybackRenderSample& sample) {
  if (sample.force) return;
  const PlaybackFrameInfo info{sample.frame_flags, sample.target_time_ns};
  if (!d3d11_surface_manager_) {
    frame_scheduler_.RecordRender(info, sample.elapsed_ms);
    return;
  }
  // Completion may arrive after a later target was already scheduled. Train
  // from the generation and interval captured at submission, not the latest
  // target alone. Superseded completed frames are still real GPU work.
  const bool accepted = frame_scheduler_.RecordCompletedRender(
      info, sample.elapsed_ms, sample.interval_ns, sample.scheduler_generation);
  const auto stage = static_cast<size_t>(PlaybackRenderStage::copy_wait);
  if (sample.target_time_ns > 0 && sample.measured[stage])
    gpu_scheduling_.ObserveWait(sample.stages[stage]);
  if (!accepted || !sample.measured[stage] || !d3d11_async_enabled_ ||
      d3d11_async_forced_) return;
  const bool before = d3d11_async_policy_.active(sample.scheduler_generation);
  d3d11_async_policy_.Observe(sample.stages[stage], sample.interval_ns,
                            sample.scheduler_generation);
  const bool after = d3d11_async_policy_.active(sample.scheduler_generation);
  if (before != after)
    BangumiNativeLog(after
        ? "VideoOutput: D3D11 adaptive publication=asynchronous"
        : "VideoOutput: D3D11 adaptive publication=synchronous");
}

void VideoOutput::RecordRender(PlaybackRenderSample& sample, bool success,
                               const char* error, bool observe) {
  PublishRenderDrops(sample.finished);
  sample.texture = texture_id_;
  sample.width = width();
  sample.height = height();
  if (success && observe) ObserveCompletedFrame(sample);
  if (success && sample.target_time_ns > 0) {
    const auto now = mpv_get_time_ns(handle_);
    if (now > sample.target_time_ns)
      sample.output_lateness_ms = (now - sample.target_time_ns) / 1'000'000.0;
  }
  render_statistics_.Record(sample, success);
  if (frame_timings_) frame_timings_->Record(sample, success);
  if (!success) {
    ++render_errors_;
    if (render_errors_ == 1 ||
        sample.finished - last_render_error_ >= std::chrono::seconds(5)) {
      LogRenderSample(sample, "failure", error);
      last_render_error_ = sample.finished;
    }
  }
  // Failed attempts contribute to every timing/count, not just errors_total.
  // Fixed thresholds let Dart's FPS/rate budget explain sub-50ms slowdowns
  // without synchronous mpv property reads on the render worker.
  if (sample.finished - statistics_since_ >= std::chrono::seconds(60) ||
      ((sample.elapsed_ms >= 50 || sample.queue_ms >= 50 || !success) &&
       sample.finished - last_slow_report_ >= std::chrono::seconds(5))) {
    FlushRenderStatistics(sample.finished);
  }
}

void VideoOutput::FlushRenderStatistics(
    PlaybackRenderClock::time_point finished) {
  const auto& stats = render_statistics_;
  // A first import can arrive after the last producer interval. Take it
  // under the existing callback lock, then format and log outside the lock.
  bangumi::TimingSamples imports;
  if (frame_timings_) {
    std::lock_guard<std::mutex> lock(texture_store_->mutex);
    imports = *texture_store_->first_import;
    *texture_store_->first_import = {};
  }
  if (stats.attempts == 0 && stats.deadline_skips == 0 &&
      stats.prefetches == 0 && d3d11_superseded_ == 0 && !imports.count())
    return;
  const auto divisor = stats.attempts ? stats.attempts : uint64_t{1};
  char stages[1536]{};
  size_t used = 0;
  for (size_t i = 0; i < stats.totals.size(); ++i) {
    const auto count = _snprintf_s(
        stages + used, sizeof(stages) - used, _TRUNCATE, "%s=%.2f/%.2f ",
        PlaybackRenderStageName(static_cast<PlaybackRenderStage>(i)),
        stats.totals[i] / divisor, stats.maxima[i]);
    if (count < 0) break;
    used += static_cast<size_t>(count);
  }
  char message[2048]{};
  _snprintf_s(message, sizeof(message), _TRUNCATE,
              "VideoOutput handle=%p backend=%s texture=%lld size=%lldx%lld "
              "attempts=%llu frames=%llu failures=%llu interval_ms=%.1f "
              "render_avg_ms=%.2f render_max_ms=%.2f "
              "over_20ms=%llu over_33ms=%llu slow_frames=%llu "
              "errors_total=%llu prefetch_count=%llu prefetch_avg_ms=%.2f "
              "prefetch_max_ms=%.2f queue_avg_ms=%.2f queue_max_ms=%.2f "
              "deadline_skips=%llu deadline_skips_total=%llu async_superseded=%llu "
              "skip_avg_ms=%.2f skip_max_ms=%.2f skip_queue_max_ms=%.2f "
              "skip_lateness_max_ms=%.2f lateness_max_ms=%.2f "
              "output_lateness_max_ms=%.2f publication_expired=%llu "
              "presentation=%s gpu_boost_applied=%d stages_avg_max_ms={%s}",
              handle_,
              d3d11_surface_manager_ ? "d3d11" : surface_manager_ ? "angle"
                                                               : "software",
              static_cast<long long>(texture_id_),
              static_cast<long long>(width()), static_cast<long long>(height()),
              stats.attempts, stats.frames, stats.failures,
              PlaybackRenderMilliseconds(finished - statistics_since_),
              stats.total_ms / divisor, stats.worst.elapsed_ms,
              stats.over_20, stats.over_33, stats.over_50, render_errors_,
              stats.prefetches,
              stats.prefetches ? stats.prefetch_total_ms / stats.prefetches
                               : 0.0,
              stats.prefetch_max_ms, stats.queue_total_ms / divisor,
              stats.queue_max_ms,
              stats.deadline_skips, deadline_skips_, d3d11_superseded_,
              stats.deadline_skips
                  ? stats.skip_total_ms / stats.deadline_skips
                  : 0,
              stats.worst_skip.elapsed_ms, stats.skip_queue_max_ms,
              stats.skip_lateness_max_ms, stats.lateness_max_ms,
              stats.output_lateness_max_ms, d3d11_expired_,
              PresentationName(gpu_scheduling_.state()), boost_applied_, stages);
  BangumiNativeLog(message);
  if (frame_timings_) {
    try {
      std::ostringstream out;
      out.imbue(std::locale::classic());
      out << std::fixed << std::setprecision(3)
          << "VideoOutput timings handle=" << handle_ << " texture=" << texture_id_
          << " backend=" << (d3d11_surface_manager_ ? "d3d11" :
                             surface_manager_ ? "angle" : "software")
          << " presentation=" << PresentationName(gpu_scheduling_.state())
          << " gpu_boost_applied=" << boost_applied_
          << " size=" << width() << 'x' << height()
          << " sequence=" << render_sequence_ << " size_request=" << size_request_
          << " interval_ms=" << PlaybackRenderMilliseconds(finished - statistics_since_);
      const auto* luid = d3d11_surface_manager_ ? &producer_luid_ :
                         surface_manager_ ? surface_manager_->adapter_luid() : nullptr;
      if (luid)
        out << " renderLuid=" << static_cast<DWORD>(luid->HighPart)
            << ':' << luid->LowPart;
      frame_timings_->Write(out);
      imports.Write(out, "readyToFirstImport");
      BangumiNativeLog(out.str().c_str());
    } catch (...) {
      // Diagnostics must not interrupt teardown or device recovery.
    }
    *frame_timings_ = {};
  }
  if (stats.attempts && (stats.over_20 > 0 || stats.failures > 0 ||
                        stats.queue_max_ms >= 50))
    LogRenderSample(stats.worst, "worst");
  if (stats.queue_max_ms >= 50 &&
      stats.longest_queue.sequence != stats.worst.sequence)
    LogRenderSample(stats.longest_queue, "queue_worst");
  if (stats.worst_skip.elapsed_ms >= 50)
    LogRenderSample(stats.worst_skip, "skip_worst");
  if (stats.skip_queue_max_ms >= 50 &&
      (stats.worst_skip.elapsed_ms < 50 ||
       stats.longest_skip_queue.sequence != stats.worst_skip.sequence))
    LogRenderSample(stats.longest_skip_queue, "skip_queue_worst");
  if (stats.over_50 > 0 || stats.failures > 0 || stats.queue_max_ms >= 50 ||
      stats.worst_skip.elapsed_ms >= 50 || stats.skip_queue_max_ms >= 50)
    last_slow_report_ = finished;
  statistics_since_ = finished;
  render_statistics_ = {};
  d3d11_superseded_ = 0;
  d3d11_expired_ = 0;
}

void VideoOutput::RenderNativeTarget(ID3D11Texture2D* target) {
  int block_for_target_time = 0;
  mpv_d3d11_fbo fbo{target};
  mpv_render_param params[]{
      {MPV_RENDER_PARAM_D3D11_FBO, &fbo},
      {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block_for_target_time},
      {MPV_RENDER_PARAM_INVALID, nullptr},
  };
  if (mpv_render_context_render(render_context_, params) < 0)
    throw std::runtime_error("Unable to render the native D3D11 frame.");
}

void VideoOutput::StoreGpuFrame(PlaybackRenderSample* sample) {
  if (surface_manager_ || d3d11_surface_manager_) {
    ScopedPlaybackTiming frame_timing(sample, PlaybackRenderStage::frame_store);
    const auto ready = PlaybackRenderClock::now();
    auto frame = std::make_shared<PlaybackGpuFrame>();
    if (frame_timings_) frame->timing.ready = ready;
    frame->resource = d3d11_surface_manager_
                          ? d3d11_surface_manager_->texture()
                          : surface_manager_->texture();
    auto& descriptor = frame->descriptor;
    descriptor.struct_size = sizeof(FlutterDesktopGpuSurfaceDescriptor);
    descriptor.handle = d3d11_surface_manager_
                            ? d3d11_surface_manager_->handle()
                            : surface_manager_->handle();
    descriptor.width = descriptor.visible_width = width();
    descriptor.height = descriptor.visible_height = height();
    descriptor.format = kFlutterDesktopPixelFormatBGRA8888;
    descriptor.release_context = frame->resource.Get();
    descriptor.release_callback = [](void* context) {
      static_cast<ID3D11Texture2D*>(context)->Release();
    };
    std::lock_guard<std::mutex> lock(texture_store_->mutex);
    texture_store_->gpu.at(texture_id_)->frame = std::move(frame);
  }
}

bool VideoOutput::Render(PlaybackRenderSample* sample) {
  if (destroyed_ || !texture_id_) return false;
  // Do not wait for the core's presentation signal while holding a surface
  // mutex. D3D11 normal timed frames are handled by the deadline publisher;
  // ANGLE and software retain the original zero-lead timing.
  int block_for_target_time = 0;
  if (surface_manager_) {
    surface_manager_->Draw(
        [&]() {
          mpv_opengl_fbo fbo{0, surface_manager_->width(),
                             surface_manager_->height(), 0};
          mpv_render_param params[]{
              {MPV_RENDER_PARAM_OPENGL_FBO, &fbo},
              {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block_for_target_time},
              {MPV_RENDER_PARAM_INVALID, nullptr},
          };
          if (mpv_render_context_render(render_context_, params) < 0) {
            throw std::runtime_error("Unable to render the video frame.");
          }
        },
        sample);
    // Copy and wait on this worker, never in Flutter's raster callback.
    surface_manager_->Read(sample);
  }
  if (d3d11_surface_manager_) {
    d3d11_surface_manager_->Draw(
        [this](ID3D11Texture2D* target) { RenderNativeTarget(target); }, sample);
  }
  if (surface_manager_ || d3d11_surface_manager_) StoreGpuFrame(sample);
  if (pixel_buffer_) {
    int32_t size[]{static_cast<int32_t>(width()),
                   static_cast<int32_t>(height())};
    size_t pitch = 4 * static_cast<size_t>(size[0]);
    mpv_render_param params[]{
        {MPV_RENDER_PARAM_SW_SIZE, size},
        {MPV_RENDER_PARAM_SW_FORMAT, "rgb0"},
        {MPV_RENDER_PARAM_SW_STRIDE, &pitch},
        {MPV_RENDER_PARAM_SW_POINTER, pixel_buffer_.get()},
        {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block_for_target_time},
        {MPV_RENDER_PARAM_INVALID, nullptr},
    };
    ScopedPlaybackTiming timing(sample, PlaybackRenderStage::mpv_render);
    if (mpv_render_context_render(render_context_, params) < 0) {
      throw std::runtime_error("Unable to render the software video frame.");
    }
  }
  return PublishFrame(sample);
}

bool VideoOutput::PublishFrame(PlaybackRenderSample* sample) {
  ScopedPlaybackTiming timing(sample, PlaybackRenderStage::publish);
  PublishTexture();
  return registrar_->texture_registrar()->MarkTextureFrameAvailable(texture_id_);
}

void VideoOutput::SetTextureUpdateCallback(
    std::function<void(int64_t, int64_t, int64_t)> callback) {
  thread_pool_ref_
      ->Post([this, callback = std::move(callback)]() {
        texture_update_callback_ = callback;
        // Bootstrap the controller before playback starts. A zero-size
        // rectangle keeps the initial 1x1 allocation out of the displayed
        // video.
        const bool ready = !texture_update_pending_ && GetVideoWidth() > 0 &&
                           GetVideoHeight() > 0;
        texture_update_callback_(texture_id_, ready ? width() : 0,
                                 ready ? height() : 0);
      })
      .wait();
}

void VideoOutput::SetSize(std::optional<int64_t> width,
                          std::optional<int64_t> height) {
  const auto requested = PlaybackRenderClock::now();
  thread_pool_ref_->Post([this, width, height, requested]() {
    if (destroyed_) return;
    if (width_ != width || height_ != height) {
      if (d3d11_surface_manager_) {
        ++d3d11_generation_;
        frame_scheduler_.Invalidate();
        d3d11_async_policy_.Reset();
        d3d11_barrier_ = true;
        InvalidateD3D11Ready();
        d3d11_surface_manager_->DiscardPending();
      }
      char message[512]{};
      _snprintf_s(
          message, sizeof(message), _TRUNCATE,
          "VideoOutput size request handle=%p size_request=%llu "
          "old_requested=%lldx%lld new_requested=%lldx%lld "
          "output=%lldx%lld queue_ms=%.2f",
          handle_, ++size_request_, width_.value_or(0), height_.value_or(0),
          width.value_or(0), height.value_or(0), this->width(), this->height(),
          PlaybackRenderMilliseconds(PlaybackRenderClock::now() - requested));
      BangumiNativeLog(message);
    }
    width_ = width;
    height_ = height;
    if (pixel_buffer_) {
      if (width_)
        width_ =
            std::clamp(*width_, int64_t{0}, int64_t{SW_RENDERING_MAX_WIDTH});
      if (height_)
        height_ =
            std::clamp(*height_, int64_t{0}, int64_t{SW_RENDERING_MAX_HEIGHT});
    }
    render_queue_.Request(true);
  });
}

void VideoOutput::CheckAndResize(PlaybackRenderSample* sample) {
  const auto required_width = GetVideoWidth();
  const auto required_height = GetVideoHeight();
  if (required_width < 1 || required_height < 1) return;
  if (required_width == width() && required_height == height()) return;
  Resize(required_width, required_height, sample);
}

void VideoOutput::Resize(int64_t required_width, int64_t required_height,
                         PlaybackRenderSample* sample) {
  if (texture_id_ && frame_timings_)
    FlushRenderStatistics(PlaybackRenderClock::now());
  const auto started = PlaybackRenderClock::now();
  char message[512]{};
  _snprintf_s(message, sizeof(message), _TRUNCATE,
              "VideoOutput resize begin handle=%p size_request=%llu "
              "sequence=%llu old_texture=%lld old_size=%lldx%lld "
              "new_size=%lldx%lld",
              handle_, size_request_, sample ? sample->sequence : uint64_t{0},
              texture_id_, width(), height(), required_width, required_height);
  BangumiNativeLog(message);
  {
    // Old IDs retain their last immutable frame until the new ID is sampled.
    std::lock_guard<std::mutex> lock(texture_store_->mutex);
    texture_store_->active_id = 0;
    if (texture_id_) retired_texture_ids_.push_back(texture_id_);
    texture_id_ = 0;
  }
  std::weak_ptr<PlaybackTextureStore> weak_store = texture_store_;
  if (surface_manager_ || d3d11_surface_manager_) {
    if (d3d11_surface_manager_) {
      InvalidateD3D11Ready();
      d3d11_surface_manager_->SetSize(static_cast<int32_t>(required_width),
                                     static_cast<int32_t>(required_height),
                                     sample);
    } else
      surface_manager_->SetSize(static_cast<int32_t>(required_width),
                                static_cast<int32_t>(required_height), sample);
    auto texture = std::make_shared<PlaybackGpuTexture>();
    texture->width = required_width;
    texture->height = required_height;
    auto variant =
        std::make_unique<flutter::TextureVariant>(flutter::GpuSurfaceTexture(
            kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle,
            [this, weak_store, texture](
                auto, auto) -> const FlutterDesktopGpuSurfaceDescriptor* {
              auto store = weak_store.lock();
              if (!store) return nullptr;
              std::lock_guard<std::mutex> lock(store->mutex);
              if (store->closed || !texture->frame) return nullptr;
              if (store->active_id == texture->id) {
                if (store->first_import)
                  texture->frame->timing.Sample(*store->first_import,
                                                PlaybackRenderClock::now());
                if (store->sampled_id != texture->id) {
                  store->sampled_id = texture->id;
                  render_queue_.Request();
                }
              }
              // Flutter releases this reference after opening the shared
              // handle.
              texture->sampled_frame = texture->frame;
              texture->sampled_frame->resource->AddRef();
              return &texture->sampled_frame->descriptor;
            }));
    const auto id =
        registrar_->texture_registrar()->RegisterTexture(variant.get());
    std::lock_guard<std::mutex> lock(texture_store_->mutex);
    texture->id = id;
    texture_store_->gpu.emplace(id, texture);
    texture_store_->variants.emplace(id, std::move(variant));
    texture_store_->active_id = texture_id_ = id;
  }
  if (pixel_buffer_) {
    auto texture = std::make_shared<FlutterDesktopPixelBuffer>();
    texture->buffer = pixel_buffer_.get();
    texture->width = required_width;
    texture->height = required_height;
    texture->release_callback = [](void*) {};
    auto id = std::make_shared<int64_t>(0);
    auto variant =
        std::make_unique<flutter::TextureVariant>(flutter::PixelBufferTexture(
            [this, weak_store, texture, id](
                auto, auto) -> const FlutterDesktopPixelBuffer* {
              auto store = weak_store.lock();
              if (!store) return nullptr;
              std::lock_guard<std::mutex> lock(store->mutex);
              if (store->closed) return nullptr;
              if (store->active_id == *id && store->sampled_id != *id) {
                store->sampled_id = *id;
                render_queue_.Request();
              }
              return texture.get();
            }));
    const auto registered =
        registrar_->texture_registrar()->RegisterTexture(variant.get());
    std::lock_guard<std::mutex> lock(texture_store_->mutex);
    *id = registered;
    texture_store_->pixels.emplace(registered, texture);
    texture_store_->variants.emplace(registered, std::move(variant));
    texture_store_->active_id = texture_id_ = registered;
  }
  texture_update_pending_ = true;
  _snprintf_s(message, sizeof(message), _TRUNCATE,
              "VideoOutput resize completed handle=%p size_request=%llu "
              "sequence=%llu texture=%lld size=%lldx%lld elapsed_ms=%.2f "
              "first_frame_pending=1",
              handle_, size_request_, sample ? sample->sequence : uint64_t{0},
              texture_id_, width(), height(),
              PlaybackRenderMilliseconds(PlaybackRenderClock::now() - started));
  BangumiNativeLog(message);
}

void VideoOutput::PublishTexture() {
  if (!texture_update_pending_) return;
  texture_update_pending_ = false;
  const bool has_video_size = GetVideoWidth() > 0 && GetVideoHeight() > 0;
  texture_update_callback_(texture_id_, has_video_size ? width() : 0,
                           has_video_size ? height() : 0);
  if (has_video_size) {
    char message[384]{};
    _snprintf_s(message, sizeof(message), _TRUNCATE,
                "VideoOutput first frame ready handle=%p size_request=%llu "
                "sequence=%llu texture=%lld size=%lldx%lld",
                handle_, size_request_, render_sequence_, texture_id_, width(),
                height());
    BangumiNativeLog(message);
  }
}

void VideoOutput::RetireSampledTextures() {
  {
    std::lock_guard<std::mutex> lock(texture_store_->mutex);
    if (texture_store_->sampled_id != texture_id_) return;
  }
  auto retired = std::move(retired_texture_ids_);
  retired_texture_ids_.clear();
  for (auto id : retired) UnregisterTexture(id);
}

std::shared_future<void> VideoOutput::UnregisterTexture(int64_t id) {
  auto store = texture_store_;
  auto promise = std::make_shared<std::promise<void>>();
  auto future = promise->get_future().share();
  {
    std::lock_guard<std::mutex> lock(store->mutex);
    auto existing = store->unregistering.find(id);
    if (existing != store->unregistering.end()) return existing->second;
    store->unregistering.emplace(id, future);
  }
  registrar_->texture_registrar()->UnregisterTexture(
      id, [store, id, promise]() {
        {
          std::lock_guard<std::mutex> lock(store->mutex);
          store->variants.erase(id);
          store->gpu.erase(id);
          store->pixels.erase(id);
          store->unregistering.erase(id);
        }
        promise->set_value();
      });
  return future;
}

int64_t VideoOutput::GetVideoWidth() {
  // NativeVideoController forwards observed source dimensions through SetSize.
  // Synchronous mpv_get_property here can wait on the core that is waiting for
  // this render thread, especially during stop/open or a resolution change.
  return width_.value_or(0);
}

int64_t VideoOutput::GetVideoHeight() { return height_.value_or(0); }
