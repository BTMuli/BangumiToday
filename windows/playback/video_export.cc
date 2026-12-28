#include "video_export.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>

#include <client.h>
#include <render.h>
#include <render_gl.h>
#include <stream_cb.h>

#include "angle_surface_manager.h"
#include "video_export_cleanup.h"
#include "video_export_gpu.h"
#include "video_export_stream.h"
#include "video_export_summary.h"

namespace {
using namespace bangumi::video_export;

// Both mpv queues wake the same worker. Callbacks only signal; all core and GL
// work stays on the rendering thread, including advanced-control updates.
class RenderWakeup {
 public:
  static void Notify(void* context) {
    auto& wakeup = *static_cast<RenderWakeup*>(context);
    std::lock_guard<std::mutex> lock(wakeup.mutex_);
    wakeup.pending_ = true;
    wakeup.changed_.notify_one();
  }
  void Wait(const std::atomic<bool>& cancelled) {
    std::unique_lock<std::mutex> lock(mutex_);
    changed_.wait_for(lock, std::chrono::milliseconds(100),
                      [&] { return pending_ || cancelled; });
    pending_ = false;
  }

 private:
  std::mutex mutex_;
  std::condition_variable changed_;
  bool pending_ = false;
};

void Check(int code, const char* operation) {
  if (code < 0)
    throw std::runtime_error(std::string(operation) + ": " +
                             mpv_error_string(code));
}

struct Core {
  mpv_handle* handle = mpv_create();
  Core() {
    if (!handle) throw std::runtime_error("Cannot create export player");
  }
  ~Core() { mpv_terminate_destroy(handle); }
  void Set(const char* name, const std::string& value) {
    Check(mpv_set_option_string(handle, name, value.c_str()), name);
  }
  void Common() {
    Set("config", "no");
    Set("scripts", "");
    Set("load-scripts", "no");
    Set("idle", "yes");
    Set("terminal", "no");
    Set("input-default-bindings", "no");
    Set("osc", "no");
    Set("sub-auto", "no");
    Set("sid", "no");
    Set("audio-file-auto", "no");
  }
  void FileList(const char* name, const std::string& file) {
    mpv_node value{};
    value.format = MPV_FORMAT_STRING;
    value.u.string = const_cast<char*>(file.c_str());
    mpv_node_list list{1, &value, nullptr};
    mpv_node node{};
    node.format = MPV_FORMAT_NODE_ARRAY;
    node.u.list = &list;
    Check(mpv_set_option(handle, name, MPV_FORMAT_NODE, &node), name);
  }
  void Load(const std::string& file) {
    const char* args[] = {"loadfile", file.c_str(), nullptr};
    Check(mpv_command_async(handle, 0, args), "loadfile");
  }
};

int OpenStream(void* cookie, char*, mpv_stream_cb_info* info) {
  info->cookie = cookie;
  info->read_fn = [](void* p, char* data, uint64_t size) -> int64_t {
    return static_cast<FrameStream*>(p)->Read(data, size);
  };
  info->cancel_fn = [](void* p) { static_cast<FrameStream*>(p)->CancelRead(); };
  info->close_fn = info->cancel_fn;  // close need not be preceded by cancel.
  return 0;
}

struct Export {
  std::string source, target, shaders, filter, format;
  int width, height;
  double fps;
  const size_t frame_bytes;
  Stats stats;
  Resources resources;
  std::atomic<int> state{0};
  std::atomic<double> progress{0};
  RenderWakeup wakeup;
  InferenceSummary inference;
  FrameStream stream;
  std::string error, summary;
  std::thread worker;

  explicit Export(const PlaybackExportRequest& r)
      : source(r.source), target(r.target), shaders(r.shaders), filter(r.filter),
        format(r.format), width(r.width), height(r.height), fps(r.fps),
        frame_bytes(static_cast<size_t>(r.width) * r.height * 4),
        inference(r.build_cancel_name),
        stream(stats, frame_bytes, filter.empty() ? std::chrono::seconds(30)
                                                : std::chrono::seconds(1800),
               [this, event = r.build_cancel_event] {
                 if (event) SetEvent(event);
                 RenderWakeup::Notify(&wakeup);
               }) {}

  const char* Codec() const { return format == "webm" ? "libvpx-vp9" : "libx264"; }
  const char* Options() const {
    return format == "webm" ? "crf=24,b=0" : "crf=18,preset=medium";
  }
  const char* Audio() const {
    return format == "webm" ? "libopus" : format == "avi" ? "libmp3lame" : "aac";
  }

  void Encode(Core& encoder) {
    encoder.Common();
    encoder.Set("o", target);
    encoder.Set("of", format);
    encoder.Set("ovc", Codec());
    encoder.Set("ovcopts", Options());
    encoder.Set("oac", Audio());
    encoder.Set("oacopts", "b=192000");
    encoder.Set("vf", "format=fmt=yuv420p:colormatrix=bt.709:colorlevels=limited");
    encoder.Set("demuxer", "rawvideo");
    encoder.Set("demuxer-rawvideo-w", std::to_string(width));
    encoder.Set("demuxer-rawvideo-h", std::to_string(height));
    encoder.Set("demuxer-rawvideo-fps", std::to_string(fps));
    encoder.Set("demuxer-rawvideo-mp-format", "rgba");
    encoder.FileList("audio-files", source);
    encoder.Set("audio-demuxer", "lavf");
    encoder.Set("demuxer-readahead-secs", "0");
    encoder.Set("demuxer-max-bytes", "64MiB");
    Check(mpv_initialize(encoder.handle), "Initialize encoder");
    Check(mpv_request_log_messages(encoder.handle, "error"), "Read encoder errors");
    Check(mpv_stream_cb_add_ro(encoder.handle, "btexport", &stream,
                               OpenStream), "Register frame stream");
    stats.encoder_stage = "load";
    encoder.Load("btexport://frames");
    bool active = true;
    try {
      WaitForEncoder(encoder, active);
    } catch (...) {
      stream.Abort(std::current_exception());
    }
    if (!active) return;
    // A failed muxer can still own an active rawvideo demuxer. Destroying
    // that core directly can deadlock. Stop after waking read_fn, just as
    // for user cancellation, and drain events before terminating the core.
    const char* stop[] = {"stop", nullptr};
    mpv_command_async(encoder.handle, 0, stop);
    const auto deadline = Clock::now() + std::chrono::seconds(5);
    while (Clock::now() < deadline) {
      const auto id = mpv_wait_event(encoder.handle, 0.1)->event_id;
      if (id == MPV_EVENT_END_FILE || id == MPV_EVENT_SHUTDOWN) break;
    }
  }

  void WaitForEncoder(Core& encoder, bool& active) {
    OptionalAudioLogs audio_logs;
    while (!stream.stopped()) {
      resources.Sample();
      stream.CheckEncoder();
      auto* event = mpv_wait_event(encoder.handle, 0.1);
      if (event->event_id == MPV_EVENT_END_FILE ||
          event->event_id == MPV_EVENT_SHUTDOWN)
        active = false;
      if (event->event_id == MPV_EVENT_COMMAND_REPLY && !stream.stopped())
        Check(event->error, "Load export encoder");
      if (event->event_id == MPV_EVENT_FILE_LOADED) stats.encoder_stage = "encode";
      if (event->event_id == MPV_EVENT_QUEUE_OVERFLOW)
        throw std::runtime_error("Encoder event queue overflow");
      if (event->event_id == MPV_EVENT_LOG_MESSAGE && !stream.stopped()) {
        // Only error-level logs are subscribed. Waiting for END_FILE here
        // could leave a failing encoder waiting on the first TensorRT frame.
        auto* log = static_cast<mpv_event_log_message*>(event->data);
        if (audio_logs.Consume(log->prefix, log->text, source)) continue;
        throw std::runtime_error(std::string(log->prefix) + ": " + log->text);
      }
      if (event->event_id == MPV_EVENT_END_FILE) {
        const auto end = *static_cast<mpv_event_end_file*>(event->data);
        if (stream.stopped()) return;
        if (end.reason != MPV_END_FILE_REASON_EOF)
          throw std::runtime_error(std::string("Encoding failed: ") +
                                   mpv_error_string(end.error));
        if (!stream.Drained())
          throw std::runtime_error("Encoder ended before consuming all video frames");
        stats.encoded = Clock::now();
        stats.encoder_stage = "done";
        return;
      }
      if (event->event_id == MPV_EVENT_SHUTDOWN)
        throw std::runtime_error("Encoder stopped unexpectedly");
    }
  }

  void Render() {
    Core decoder;
    decoder.Common();
    decoder.Set("vo", "libmpv");
    decoder.Set("hwdec", "d3d11va");
    decoder.Set("hwdec-codecs", "all");
    decoder.Set("aid", "no");
    decoder.Set("pause", "yes");
    decoder.Set("keep-open", "yes");
    decoder.Set("framedrop", "no");
    decoder.Set("video-sync", "desync");
    // Frame-step briefly unpauses the core. Accelerate that private clock as
    // well as disabling presentation waits; output still uses source PTS/fps.
    decoder.Set("untimed", "yes");
    decoder.Set("speed", "100");
    decoder.Set("osd-level", "0");
    decoder.Set("gpu-dumb-mode", "no");
    decoder.Set("glsl-shaders", shaders);
    if (!filter.empty()) decoder.Set("vf", filter);
    Check(mpv_initialize(decoder.handle), "Initialize renderer");
    Check(mpv_request_log_messages(decoder.handle, "error"), "Read render errors");
    Check(mpv_observe_property(decoder.handle, 2, "eof-reached", MPV_FORMAT_FLAG),
          "Observe export EOF");
    mpv_set_wakeup_callback(decoder.handle, RenderWakeup::Notify, &wakeup);

    ANGLESurfaceManager surface(width, height);
    surface.MakeCurrent(true);
    mpv_opengl_init_params gl{
        [](void*, const char* name) -> void* {
          return reinterpret_cast<void*>(eglGetProcAddress(name));
        }, nullptr};
    int advanced = 1;
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_API_TYPE, const_cast<char*>(MPV_RENDER_API_TYPE_OPENGL)},
        {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl},
        {MPV_RENDER_PARAM_ADVANCED_CONTROL, &advanced},
        {MPV_RENDER_PARAM_INVALID, nullptr}};
    mpv_render_context* raw = nullptr;
    Check(mpv_render_context_create(&raw, decoder.handle, params),
          "Create GPU renderer");
    std::exception_ptr cleanup_error;
    auto destroy = [&](mpv_render_context* p) noexcept {
      mpv_render_context_set_update_callback(p, nullptr, nullptr);
      cleanup_error = ReleaseRenderContext(
          [&](bool current) { surface.MakeCurrent(current); },
          [&] { mpv_render_context_free(p); });
    };
    std::unique_ptr<mpv_render_context, decltype(destroy)> render(raw, destroy);
    mpv_render_context_set_update_callback(raw, RenderWakeup::Notify, &wakeup);
    // Signal before freeing the render context: a filter may be waiting
    // for the build cancellation event while the core tears down.
    try {
      resources.Attach();
      RenderFrames(decoder, raw);
    } catch (...) {
      stream.AbortProducer(std::current_exception());
    }
    render.reset();
    if (cleanup_error) stream.AbortProducer(cleanup_error);
  }

  void RenderFrames(Core& decoder, mpv_render_context* raw) {
    RenderTimestamps gpu;
    stats.render_stage = "load";
    decoder.Load(source);

    Frame current = stream.Acquire(), previous;
    bool have_frame = false, requested_pts = false, eof = false;
    Time step{}, request{};
    double previous_pts = 0;
    auto activity = Clock::now();
    auto write_until = [&](double end) {
      while (static_cast<double>(stats.output) / fps + 1e-7 < end) {
        stats.render_stage = "push";
        stream.Push(previous);
        progress = static_cast<double>(stats.output) / fps;
      }
      stats.EndSource();
    };
    while (!stream.producer_stopped()) {
      // Advanced render control must be pumped even while awaiting async core
      // replies. Never query the core synchronously on the rendering thread.
      const uint64_t updates = mpv_render_context_update(raw);
      if (updates & MPV_RENDER_UPDATE_FRAME) {
        mpv_render_frame_info info{};
        mpv_render_param next{MPV_RENDER_PARAM_NEXT_FRAME_INFO, &info};
        Check(mpv_render_context_get_info(raw, next), "Read frame info");
        if (info.flags & MPV_RENDER_FRAME_INFO_PRESENT) {
          const bool fresh = !(info.flags & MPV_RENDER_FRAME_INFO_REDRAW);
          if (fresh && step != Time{}) {
            stats.supply.Record(step);
            step = {};
          }
          // This private surface belongs to this worker for the entire export.
          // Keep its context current; no Flutter snapshot or cross-thread
          // surface publication is needed. ReadPixels synchronizes the draw.
          {
            mpv_opengl_fbo fbo{0, width, height, 0};
            // glReadPixels reads from the bottom row. mpv's default GL
            // orientation already compensates for this in raw readback.
            int block = 0;
            mpv_render_param draw[] = {
                {MPV_RENDER_PARAM_OPENGL_FBO, &fbo},
                {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block},
                {MPV_RENDER_PARAM_INVALID, nullptr}};
            stats.render_stage = "render";
            if (fresh) gpu.Begin(stats.gpu_render);
            const auto submitted = Clock::now();
            Check(mpv_render_context_render(raw, draw), "Render frame");
            stats.render.Record(submitted);
            if (fresh) gpu.End();
            if (fresh) {
              // Let the core answer while GPU readback completes. Pausing
              // keeps this PTS stable until we explicitly step the next frame.
              if (!requested_pts) {
                request = Clock::now();
                Check(mpv_get_property_async(decoder.handle, 1, "time-pos",
                                             MPV_FORMAT_DOUBLE),
                      "Read frame timestamp");
                requested_pts = true;
              }
              stats.render_stage = "readback";
              const auto reading = Clock::now();
              glReadPixels(0, 0, width, height, GL_RGBA, GL_UNSIGNED_BYTE,
                           current->data());
              stats.readback.Record(reading);
              if (glGetError() != GL_NO_ERROR)
                throw std::runtime_error("GPU frame readback failed");
              stats.render_stage = "pts";
            }
          }
          if (fresh) have_frame = true;
          activity = Clock::now();
        }
      }
      // Paused frame stepping keeps time-pos stable until that frame has been
      // copied. Resampling by PTS preserves VFR timing and the original audio.
      auto* event = mpv_wait_event(decoder.handle, 0);
      if (event->event_id == MPV_EVENT_GET_PROPERTY_REPLY &&
          event->reply_userdata == 1) {
        stats.pts_reply.Record(request);
        Check(event->error, "Read frame timestamp");
        auto* value = static_cast<mpv_event_property*>(event->data);
        if (!value->data) throw std::runtime_error("Missing frame timestamp");
        const double pts = *static_cast<double*>(value->data);
        if (!std::isfinite(pts)) throw std::runtime_error("Invalid frame timestamp");
        if (previous) write_until((std::max)(previous_pts, pts));
        stream.Source(pts);
        previous = std::move(current);
        stats.render_stage = "acquire";
        current = stream.Acquire();
        previous_pts = (std::max)(0.0, pts);
        have_frame = requested_pts = false;
        stats.render_stage = "step";
        step = Clock::now();
        const char* command[] = {"frame-step", nullptr};
        Check(mpv_command_async(decoder.handle, 0, command), "Step export frame");
        activity = Clock::now();
      } else if (event->event_id == MPV_EVENT_END_FILE) {
        auto* end = static_cast<mpv_event_end_file*>(event->data);
        if (end->reason != MPV_END_FILE_REASON_EOF)
          throw std::runtime_error(std::string("Decoding failed: ") +
                                   mpv_error_string(end->error));
        eof = true;
      } else if (event->event_id == MPV_EVENT_PROPERTY_CHANGE &&
                 event->reply_userdata == 2) {
        auto* property = static_cast<mpv_event_property*>(event->data);
        if (property->data) eof = *static_cast<int*>(property->data) != 0;
      } else if (event->event_id == MPV_EVENT_COMMAND_REPLY && event->error < 0) {
        Check(event->error, "Decode command");
      } else if (event->event_id == MPV_EVENT_SHUTDOWN ||
                 event->event_id == MPV_EVENT_QUEUE_OVERFLOW) {
        throw std::runtime_error("Decoder stopped or lost events");
      } else if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
        auto* log = static_cast<mpv_event_log_message*>(event->data);
        const std::string prefix = log->prefix;
        // mpv probes several hardware interop APIs before selecting one. An
        // unsuccessful alternative is expected, even when rendering succeeds.
        if (prefix.find("/dxva2-") == std::string::npos &&
            prefix.find("/d3d11-") == std::string::npos && prefix != "vd")
          throw std::runtime_error(prefix + ": " + log->text);
      }
      if (eof && !have_frame && !requested_pts) {
        if (!previous) throw std::runtime_error("No video frames decoded");
        // Do not stretch to container duration: the audio can outlast video.
        write_until(previous_pts + 1.0 / fps);
        // mpv's lavc VO does not forward AVFrame.duration. ISO BMFF muxers
        // consequently write a zero-duration last sample and an edit list
        // ending at that sample's PTS. A terminal duplicate establishes the
        // end boundary of the last real frame; the edit list excludes the
        // zero-duration boundary sample itself. Other muxers need no marker.
        if (format == "mp4" || format == "mov") stream.Push(previous, true);
        stream.Finish();
        stats.render_stage = "done";
        gpu.Collect(stats.gpu_render);
        return;
      }
      const auto timeout = !previous && !filter.empty()
                               ? std::chrono::seconds(1800)
                               : std::chrono::seconds(30);
      if (Clock::now() - activity > timeout)
        throw std::runtime_error("Video export timed out waiting for a frame");
      if (event->event_id == MPV_EVENT_NONE) wakeup.Wait(stream.producer_stopped());
    }
  }

  void RunEncoder() noexcept {
    const auto started = Clock::now();
    try {
      Core encoder;
      try {
        Encode(encoder);
      } catch (...) {
        // Unblock read_fn before mpv_terminate_destroy waits on its threads.
        stream.Abort(std::current_exception());
      }
    } catch (...) {
      stream.Abort(std::current_exception());
    }
    stats.encoder.Record(started);
  }

  void Run() noexcept {
    std::thread encoder;
    try {
      encoder = std::thread([this] { RunEncoder(); });
      if (!stream.producer_stopped()) Render();
    } catch (...) {
      stream.AbortProducer(std::current_exception());
    }
    if (encoder.joinable()) encoder.join();
    if (!stream.stopped() && !stats.Consistent(frame_bytes))
      stream.Abort(std::make_exception_ptr(
          std::runtime_error("Export frame or byte count mismatch")));
    try {
      std::ostringstream out;
      out.imbue(std::locale::classic());
      out << std::fixed << std::setprecision(3);
      stats.Write(out, frame_bytes, fps);
      resources.Write(out);
      out << " muxer=" << format << " codec=" << Codec() << " options=" << Options()
          << " audio=" << Audio() << " audioBitrate=192000"
          << " color=bt709-limited pixelFormat=yuv420p";
      if (!filter.empty()) out << ' ' << inference.Read();
      summary = out.str();
    } catch (...) {
      // Diagnostic serialization cannot invalidate a completed file.
    }
    if (const auto failure = stream.failure()) {
      try {
        std::rethrow_exception(failure);
      } catch (const std::exception& e) {
        error = e.what();
      } catch (...) {
        error = "Unexpected video export failure";
      }
      state = 3;
    } else {
      state = stream.stopped() ? 2 : 1;
    }
  }
};
}  // namespace

void* bt_video_export_start(const PlaybackExportRequest* request) try {
  if (!request || !request->source || !request->target || !request->shaders ||
      !request->filter || !request->format || request->width < 2 || request->height < 2 ||
      request->width > 4096 || request->height > 4096 ||
      static_cast<int64_t>(request->width) * request->height > 3840 * 2160 ||
      !std::isfinite(request->fps) || request->fps <= 0 || request->fps > 240)
    return nullptr;
  auto job = std::make_unique<Export>(*request);
  auto* pointer = job.get();
  job->worker = std::thread([pointer] { pointer->Run(); });
  return job.release();
} catch (...) { return nullptr; }

int bt_video_export_state(void* job) { return static_cast<Export*>(job)->state; }
double bt_video_export_progress(void* job) {
  return static_cast<Export*>(job)->progress;
}
const char* bt_video_export_error(void* job) {
  auto* export_job = static_cast<Export*>(job);
  return export_job->state == 0 ? "" : export_job->error.c_str();
}
const char* bt_video_export_stats(void* job) {
  auto* export_job = static_cast<Export*>(job);
  return export_job->state == 0 ? "" : export_job->summary.c_str();
}
void bt_video_export_cancel(void* job) {
  auto* export_job = static_cast<Export*>(job);
  if (export_job->state == 0) export_job->stream.Abort();
}
void bt_video_export_close(void* job) {
  auto* export_job = static_cast<Export*>(job);
  bt_video_export_cancel(job);
  if (export_job->worker.joinable()) export_job->worker.join();
  delete export_job;
}
