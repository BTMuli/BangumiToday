#ifndef BANGUMI_PLAYBACK_FRAME_SCHEDULER_H_
#define BANGUMI_PLAYBACK_FRAME_SCHEDULER_H_

#include <cmath>
#include <cstdint>

// Render-side copy of the next mpv frame deadline. Keeping the policy free of
// libmpv headers lets the scheduler be regression-tested without a player
// build; video_output.cc asserts these flags against the pinned runtime.
struct PlaybackFrameInfo {
  static constexpr uint64_t kPresent = 1ULL << 0;
  static constexpr uint64_t kRedraw = 1ULL << 1;
  static constexpr uint64_t kRepeat = 1ULL << 2;
  static constexpr uint64_t kBlockVsync = 1ULL << 3;

  uint64_t flags = 0;
  int64_t target_time = 0;
};

// Consume overdue video frames without submitting more work to a busy GPU.
// The pinned libmpv runtime reports target_time in nanoseconds (despite the
// stale microsecond comment in render.h); compare it with mpv_get_time_ns.
class PlaybackFrameScheduler {
 public:
  // Untimed redraws, repeats and forced changes are not deadline samples.
  int64_t IntervalFor(const PlaybackFrameInfo& frame, bool force) const {
    return !force && IsTimed(frame) && frame.target_time == last_target_ns_
               ? frame_interval_ns_
               : 0;
  }

  bool ShouldSkip(const PlaybackFrameInfo& frame, int64_t now_ns, bool force,
                  bool first_frame) {
    if (first_frame) Reset();
    requires_progress_ = false;
    if (!IsTimed(frame)) {
      consecutive_skips_ = 0;
      return false;
    }
    ObserveTarget(frame.target_time);
    // A slightly late frame can still be useful before the following frame.
    // Reserve the recent render cost, but allow at least half a frame of
    // scheduling jitter so slow rendering cannot starve every late frame.
    const double half_interval = frame_interval_ns_ / 2.0;
    const double render_cost =
        render_ns_ < half_interval ? render_ns_ : half_interval;
    const double tolerance = frame_interval_ns_ - render_cost;
    const bool overdue = frame_interval_ns_ > 0 && now_ns > frame.target_time &&
                         now_ns - frame.target_time >= tolerance;
    if (!force && !first_frame && overdue &&
        consecutive_skips_ < kMaxConsecutiveSkips) {
      ++consecutive_skips_;
      return true;
    }
    requires_progress_ = overdue && consecutive_skips_ >= kMaxConsecutiveSkips;
    // Always make progress even when every frame misses its deadline. Redraws,
    // first frames and forced output changes must still publish a real image.
    consecutive_skips_ = 0;
    return false;
  }

  uint64_t generation() const { return generation_; }
  bool requires_progress() const { return requires_progress_; }
  void Invalidate() { Reset(); }

  // Only completed, timed renders teach the estimate. The synchronous
  // caller still requires the latest target; the asynchronous caller retains
  // the cadence generation and interval recorded at submission.
  void RecordRender(const PlaybackFrameInfo& frame, double elapsed_ms) {
    if (frame.target_time != last_target_ns_) return;
    RecordCompletedRender(frame, elapsed_ms, frame_interval_ns_, generation_);
  }

  bool RecordCompletedRender(const PlaybackFrameInfo& frame, double elapsed_ms,
                             int64_t submitted_interval, uint64_t generation) {
    if (!IsTimed(frame) || generation != generation_ ||
        frame.target_time > last_target_ns_ || submitted_interval <= 0 ||
        frame_interval_ns_ == 0 ||
        submitted_interval < frame_interval_ns_ - frame_interval_ns_ / 4 ||
        submitted_interval > frame_interval_ns_ + frame_interval_ns_ / 4 ||
        !std::isfinite(elapsed_ms) || elapsed_ms <= 0)
      return false;
    const double elapsed_ns = elapsed_ms >= frame_interval_ns_ / 1'000'000.0
                                  ? static_cast<double>(frame_interval_ns_)
                                  : elapsed_ms * 1'000'000.0;
    render_ns_ = render_ns_ == 0 ? elapsed_ns
                                 : render_ns_ + (elapsed_ns - render_ns_) / 8;
    return true;
  }

 private:
  static bool IsTimed(const PlaybackFrameInfo& frame) {
    constexpr uint64_t untimed = PlaybackFrameInfo::kRedraw |
                                 PlaybackFrameInfo::kRepeat |
                                 PlaybackFrameInfo::kBlockVsync;
    return (frame.flags & PlaybackFrameInfo::kPresent) &&
           !(frame.flags & untimed) && frame.target_time > 0;
  }

  void Reset() {
    ++generation_;
    last_target_ns_ = frame_interval_ns_ = 0;
    previous_delta_ns_ = last_delta_ns_ = 0;
    render_ns_ = 0;
    consecutive_skips_ = 0;
    requires_progress_ = false;
  }

  static bool Similar(int64_t delta, int64_t reference) {
    return delta >= reference - reference / 4 &&
           delta <= reference + reference / 4;
  }

  void ObserveTarget(int64_t target_ns) {
    if (last_target_ns_ > 0 && target_ns > last_target_ns_) {
      const auto delta = target_ns - last_target_ns_;
      // Reject discontinuities and re-learn after pause/seek. Ordinary cadence
      // changes (including playback speed) immediately replace the old budget.
      if (delta < 1'000'000 || delta > 1'000'000'000) {
        Reset();
      } else {
        // At 1.5x/2.5x the selector retains alternating N and N+1 source
        // intervals. Once A,B,A is visible, budget the pair at its mean.
        const bool alternating = Similar(delta, previous_delta_ns_) &&
                                 !Similar(delta, last_delta_ns_);
        const auto interval = alternating ? (delta + last_delta_ns_) / 2 : delta;
        previous_delta_ns_ = last_delta_ns_;
        last_delta_ns_ = delta;
        if (frame_interval_ns_ > 0 && !Similar(interval, frame_interval_ns_)) {
          ++generation_;
          render_ns_ = 0;
          // A new cost estimate does not mean a picture was displayed.
        }
        frame_interval_ns_ = interval;
      }
    } else if (target_ns < last_target_ns_) {
      Reset();
    }
    last_target_ns_ = target_ns;
  }

  static constexpr unsigned kMaxConsecutiveSkips = 8;
  int64_t last_target_ns_ = 0;
  int64_t frame_interval_ns_ = 0;
  int64_t previous_delta_ns_ = 0;
  int64_t last_delta_ns_ = 0;
  double render_ns_ = 0;
  unsigned consecutive_skips_ = 0;
  bool requires_progress_ = false;
  uint64_t generation_ = 0;
};

// Completed frames use the same clock as mpv's audio-timed VO. A frame
// should never be exposed before its target; an expired frame can be dropped
// only when a newer due frame exists, with a progress guard against starvation.
class PlaybackPublicationPolicy {
 public:
  // Keep the wake bounded if a seek or rate change invalidates its target.
  static constexpr int64_t kMaxDeadlineWakeNs = 20'000'000;
  static int64_t WaitNs(int64_t target_ns, int64_t now_ns) {
    return target_ns > now_ns ? target_ns - now_ns : 0;
  }

  bool ShouldDiscard(int64_t target_ns, int64_t interval_ns, int64_t now_ns,
                     bool newer_due, bool protected_frame) {
    if (!protected_frame && newer_due && target_ns > 0 && interval_ns > 0 &&
        now_ns > target_ns && now_ns - target_ns >= interval_ns &&
        consecutive_discards_ < kMaxConsecutiveDiscards) {
      ++consecutive_discards_;
      return true;
    }
    Reset();
    return false;
  }

  void Reset() { consecutive_discards_ = 0; }

 private:
  static constexpr unsigned kMaxConsecutiveDiscards = 2;
  unsigned consecutive_discards_ = 0;
};

// Avoid multiple in-flight GPU frames on the cheap synchronous path. Enter only after
// sustained waits consume at least half a frame period (and at least 4 ms).
// Exit after a longer recovery streak; cadence changes start in sync mode.
class PlaybackAsyncPublicationPolicy {
 public:
  bool active(uint64_t generation) const {
    return active_ && generation == generation_;
  }

  void Reset() {
    active_ = false;
    slow_ = fast_ = 0;
    generation_ = 0;
  }

  void Observe(double wait_ms, int64_t interval_ns, uint64_t generation) {
    if (interval_ns <= 0 || !std::isfinite(wait_ms) || wait_ms < 0) return;
    if (generation != generation_) {
      Reset();
      generation_ = generation;
    }
    const double period_ms = interval_ns / 1'000'000.0;
    const double enter = period_ms / 2 > 4 ? period_ms / 2 : 4;
    const double exit = period_ms / 4 > 2 ? period_ms / 4 : 2;
    if (!active_) {
      slow_ = wait_ms >= enter ? slow_ + 1 : 0;
      if (slow_ >= 3) {
        active_ = true;
        slow_ = fast_ = 0;
      }
    } else {
      fast_ = wait_ms <= exit ? fast_ + 1 : 0;
      if (fast_ >= 12) {
        active_ = false;
        slow_ = fast_ = 0;
      }
    }
  }

 private:
  uint64_t generation_ = 0;
  unsigned slow_ = 0;
  unsigned fast_ = 0;
  bool active_ = false;
};

#endif  // BANGUMI_PLAYBACK_FRAME_SCHEDULER_H_
