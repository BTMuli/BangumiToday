#ifndef BANGUMI_PLAYBACK_RENDER_DIAGNOSTICS_H_
#define BANGUMI_PLAYBACK_RENDER_DIAGNOSTICS_H_

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <exception>
#include "timing_samples.h"

enum class PlaybackRenderStage {
  retire,
  update,
  resize,
  surface_lock,
  context,
  surface_create,
  mpv_render,
  swap,
  snapshot,
  share,
  copy_submit,
  prior_copy,
  copy_wait,
  frame_store,
  publish,
  count
};

inline const char* PlaybackRenderStageName(PlaybackRenderStage stage) {
  static constexpr const char* names[]{
      "retire",         "update",     "resize",    "surface_lock", "context",
      "surface_create", "mpv_render", "swap",      "snapshot",     "share",
      "copy_submit",    "prior_copy", "copy_wait", "frame_store", "publish"};
  return names[static_cast<size_t>(stage)];
}

using PlaybackRenderClock = std::chrono::steady_clock;
inline double PlaybackRenderMilliseconds(PlaybackRenderClock::duration value) {
  return std::chrono::duration<double, std::milli>(value).count();
}

struct PlaybackRenderSample {
  static constexpr size_t stage_count =
      static_cast<size_t>(PlaybackRenderStage::count);
  std::array<double, stage_count> stages{};
  std::array<bool, stage_count> measured{};
  PlaybackRenderClock::time_point finished{};
  PlaybackRenderClock::time_point gpu_wait_started{};
  uint64_t sequence = 0;
  uint64_t size_request = 0;
  uint64_t requests = 0;
  uint64_t gpu_polls = 0;
  int64_t texture = 0;
  int64_t width = 0;
  int64_t height = 0;
  int64_t target_time_ns = 0;
  int64_t interval_ns = 0;
  uint64_t scheduler_generation = 0;
  bool gpu_timeout = false;
  bool device_lost = false;
  uint64_t frame_flags = 0;
  double elapsed_ms = 0;
  double queue_ms = 0;
  double lateness_ms = 0;
  double output_lateness_ms = 0;
  const char* failed_stage = nullptr;
  bool force = false;
  bool protect_publication = false;
};

// Records partial work during exception unwinding as well as successful calls.
// Nested stages (resize/surface_create, update/context) overlap intentionally.
class ScopedPlaybackTiming {
 public:
  ScopedPlaybackTiming(PlaybackRenderSample* sample, PlaybackRenderStage stage)
      : sample_(sample),
        stage_(stage),
        started_(PlaybackRenderClock::now()),
        exceptions_(std::uncaught_exceptions()) {}
  ~ScopedPlaybackTiming() { Finish(); }
  ScopedPlaybackTiming(const ScopedPlaybackTiming&) = delete;
  ScopedPlaybackTiming& operator=(const ScopedPlaybackTiming&) = delete;
  void Finish() noexcept {
    if (!sample_) return;
    sample_->measured[static_cast<size_t>(stage_)] = true;
    if (stage_ == PlaybackRenderStage::copy_wait)
      sample_->gpu_wait_started = started_;
    sample_->stages[static_cast<size_t>(stage_)] +=
        PlaybackRenderMilliseconds(PlaybackRenderClock::now() - started_);
    if (std::uncaught_exceptions() > exceptions_ && !sample_->failed_stage) {
      sample_->failed_stage = PlaybackRenderStageName(stage_);
    }
    sample_ = nullptr;
  }

 private:
  PlaybackRenderSample* sample_;
  PlaybackRenderStage stage_;
  PlaybackRenderClock::time_point started_;
  int exceptions_;
};

// One timestamp per immutable GPU frame, protected by the texture-store
// mutex. A repeated Flutter import must not count as another video frame.
struct PlaybackTextureTiming {
  PlaybackRenderClock::time_point ready{};
  void Sample(bangumi::TimingSamples& samples,
              PlaybackRenderClock::time_point now) {
    if (ready == PlaybackRenderClock::time_point{}) return;
    samples.Add(PlaybackRenderMilliseconds(now - ready));
    ready = {};
  }
};

// Only the render worker accesses these distributions. Keep failures and
// scheduler skips out of successful-frame timings. No per-frame allocations.
struct PlaybackFrameTimings {
  bangumi::TimingSamples queue, render, wait, publish, elapsed, prefetch, late;
  uint64_t polls = 0, max_polls = 0, timeouts = 0, device_losses = 0;
  uint64_t past_interval = 0;

  void Record(const PlaybackRenderSample& sample, bool success) {
    polls += sample.gpu_polls;
    max_polls = (std::max)(max_polls, sample.gpu_polls);
    if (sample.gpu_timeout) ++timeouts;
    if (sample.device_lost) ++device_losses;
    if (!success) return;
    queue.Add(sample.queue_ms);
    elapsed.Add(sample.elapsed_ms);
    const auto add = [&](PlaybackRenderStage stage, bangumi::TimingSamples& dest) {
      const auto index = static_cast<size_t>(stage);
      if (sample.measured[index]) dest.Add(sample.stages[index]);
    };
    add(PlaybackRenderStage::mpv_render, render);
    add(PlaybackRenderStage::copy_wait, wait);
    add(PlaybackRenderStage::publish, publish);
    if (sample.interval_ns > 0) {
      late.Add(sample.output_lateness_ms);
      if (sample.output_lateness_ms >= sample.interval_ns / 1'000'000.0)
        ++past_interval;
    }
  }

  void Write(std::ostream& out) const {
    queue.Write(out, "queue");
    render.Write(out, "mpvRender");
    wait.Write(out, "gpuWait");
    prefetch.Write(out, "prefetch");
    publish.Write(out, "publish");
    elapsed.Write(out, "frame");
    late.Write(out, "producerLate");
    out << " pastInterval=" << past_interval << " gpuPolls=" << polls
        << " gpuMaxPolls=" << max_polls << " gpuTimeouts=" << timeouts
        << " deviceLosses=" << device_losses;
  }
};

struct PlaybackRenderStatistics {
  uint64_t attempts = 0;
  uint64_t frames = 0;
  uint64_t failures = 0;
  uint64_t deadline_skips = 0;
  uint64_t prefetches = 0;
  double prefetch_total_ms = 0;
  double prefetch_max_ms = 0;
  double skip_total_ms = 0;
  double skip_queue_max_ms = 0;
  double skip_lateness_max_ms = 0;
  double lateness_max_ms = 0;
  double output_lateness_max_ms = 0;
  uint64_t over_20 = 0;
  uint64_t over_33 = 0;
  uint64_t over_50 = 0;
  double total_ms = 0;
  double queue_total_ms = 0;
  double queue_max_ms = 0;
  std::array<double, PlaybackRenderSample::stage_count> totals{};
  std::array<double, PlaybackRenderSample::stage_count> maxima{};
  PlaybackRenderSample worst{};
  PlaybackRenderSample longest_queue{};
  PlaybackRenderSample worst_skip{};
  PlaybackRenderSample longest_skip_queue{};

  void RecordSkip(const PlaybackRenderSample& sample) {
    ++deadline_skips;
    skip_total_ms += sample.elapsed_ms;
    skip_queue_max_ms = (std::max)(skip_queue_max_ms, sample.queue_ms);
    skip_lateness_max_ms = (std::max)(skip_lateness_max_ms, sample.lateness_ms);
    if (deadline_skips == 1 || sample.elapsed_ms > worst_skip.elapsed_ms)
      worst_skip = sample;
    if (deadline_skips == 1 || sample.queue_ms > longest_skip_queue.queue_ms)
      longest_skip_queue = sample;
  }

  void RecordPrefetch(double elapsed_ms) {
    ++prefetches;
    prefetch_total_ms += elapsed_ms;
    prefetch_max_ms = (std::max)(prefetch_max_ms, elapsed_ms);
  }

  void Record(const PlaybackRenderSample& sample, bool success) {
    ++attempts;
    if (success)
      ++frames;
    else
      ++failures;
    if (sample.elapsed_ms >= 20) ++over_20;
    if (sample.elapsed_ms >= 33) ++over_33;
    if (sample.elapsed_ms >= 50) ++over_50;
    total_ms += sample.elapsed_ms;
    queue_total_ms += sample.queue_ms;
    queue_max_ms = (std::max)(queue_max_ms, sample.queue_ms);
    lateness_max_ms = (std::max)(lateness_max_ms, sample.lateness_ms);
    output_lateness_max_ms =
        (std::max)(output_lateness_max_ms, sample.output_lateness_ms);
    for (size_t i = 0; i < totals.size(); ++i) {
      totals[i] += sample.stages[i];
      maxima[i] = (std::max)(maxima[i], sample.stages[i]);
    }
    if (attempts == 1 || sample.elapsed_ms > worst.elapsed_ms) worst = sample;
    if (attempts == 1 || sample.queue_ms > longest_queue.queue_ms)
      longest_queue = sample;
  }
};

#endif  // BANGUMI_PLAYBACK_RENDER_DIAGNOSTICS_H_
