#pragma once

#include <atomic>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <exception>
#include <functional>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string_view>
#include <utility>
#include <vector>

#include "video_export_stats.h"

namespace bangumi::video_export {
using Bytes = std::vector<uint8_t>;
using Frame = std::shared_ptr<Bytes>;

// mpv reports a missing optional external audio track at error level, even
// when the source is a valid silent video. Keep all actual I/O errors fatal.
class OptionalAudioLogs {
 public:
  bool Consume(std::string_view prefix, std::string_view text,
               std::string_view source) {
    const bool followup = std::exchange(missing_, false);
    if (prefix != "cplayer" || source.empty()) return false;
    constexpr std::string_view missing = "No audio streams in file ";
    constexpr std::string_view external = "Can not open external file ";
    const bool first = text.substr(0, missing.size()) == missing;
    if (!first && (!followup || text.substr(0, external.size()) != external))
      return false;
    text.remove_prefix(first ? missing.size() : external.size());
    if (text.substr(0, source.size()) != source) return false;
    text.remove_prefix(source.size());
    if (text != "." && text != ".\n" && text != ".\r\n") return false;
    missing_ = first;
    return true;
  }

 private:
  bool missing_ = false;
};

// One producer and one rawvideo reader. No callback ever calls an mpv API.
class FrameStream {
 public:
  FrameStream(Stats& stats, size_t frame_bytes, Clock::duration startup,
              std::function<void()> interrupt,
              Clock::duration stall = std::chrono::seconds(120))
      : stats_(stats), frame_bytes_(frame_bytes), stall_(stall),
        deadline_(Clock::now() + startup), interrupt_(std::move(interrupt)) {}

  // First terminal cause wins. A null exception denotes explicit cancellation.
  void Abort(std::exception_ptr failure = {}) { Stop(failure, false); }

  // An interrupted producer cannot diagnose why mpv stopped reading.
  void AbortProducer(std::exception_ptr failure) { Stop(failure, true); }

  const std::atomic<bool>& producer_stopped() const { return producer_stopped_; }
  const std::atomic<bool>& stopped() const { return stopped_; }
  std::exception_ptr failure() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return failure_;
  }

  // mpv can cancel its read callback during normal unloading too. Let the
  // encoder event supply the real error instead of treating this as user cancel.
  void CancelRead() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (producer_stopped_ || (eof_ && frames_.empty())) return;
      producer_stopped_ = true;
      deadline_ = (std::min)(deadline_, Clock::now() + std::chrono::seconds(5));
    }
    changed_.notify_all();
    interrupt_();
  }

  void CheckEncoder(Time now = Clock::now()) const {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!stopped_ && now >= deadline_) {
      if (producer_stopped_)
        throw std::runtime_error("Encoder stopped reading before stream EOF");
      if (eof_ && frames_.empty())
        throw std::runtime_error("Video encoder timed out finalizing output");
      throw std::runtime_error("Video export timed out waiting for stream progress");
    }
  }

  bool Drained() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return eof_ && frames_.empty();
  }

  void Source(double pts) {
    auto lock = Lock(stats_.source_lock);
    CheckRunning();
    stats_.Source(pts);
    // VFR may deliver several timestamps before the first output is due.
    deadline_ = Clock::now() + stall_;
  }

  Frame Acquire() {
    return AcquireWith([](size_t size) { return std::make_shared<Bytes>(size); });
  }

  template <typename Allocate>
  Frame AcquireWith(Allocate allocate) {
    auto lock = Lock(stats_.acquire_lock);
    for (;;) {
      CheckRunning();
      for (auto& frame : buffers_) {
        if (!frame) {
          // Only the producer adds pool entries. Never hold up cancellation
          // or the reader while allocating/zeroing an entire RGBA frame.
          lock.unlock();
          const auto start = Clock::now();
          auto buffer = allocate(frame_bytes_);
          stats_.allocation.Record(start);
          lock = Lock(stats_.acquire_lock);
          CheckRunning();
          frame = std::move(buffer);
        }
        if (frame.use_count() == 1) return frame;
      }
      Wait(lock, stats_.acquire_wait);
    }
  }

  void Push(const Frame& frame, bool boundary = false) {
    auto lock = Lock(stats_.push_lock);
    while (!producer_stopped_ && frames_.size() >= 2) Wait(lock, stats_.push_wait);
    CheckRunning();
    frames_.push_back(frame);
    const auto now = Clock::now();
    if (boundary) ++stats_.boundary;
    else stats_.Output(now);
    stats_.depth_sum += frames_.size();
    stats_.peak_depth = (std::max)(stats_.peak_depth, frames_.size());
    deadline_ = now + stall_;
    changed_.notify_all();
  }

  void Finish() {
    auto lock = Lock(stats_.finish_lock);
    CheckRunning();
    eof_ = true;
    stats_.input_end = Clock::now();
    deadline_ = stats_.input_end + stall_;
    changed_.notify_all();
  }

  int64_t Read(char* data, uint64_t size) noexcept {
    return ReadWith(data, size, std::memcpy);
  }

  template <typename Copy>
  int64_t ReadWith(char* data, uint64_t size, Copy copy) noexcept try {
    auto lock = Lock(stats_.read_lock);
    while (!producer_stopped_ && !eof_ && frames_.empty())
      Wait(lock, stats_.read_wait);
    if (producer_stopped_) return -1;
    if (frames_.empty() || !size) return 0;
    // Single reader. Keep the immutable frame queued until the copy commits:
    // neither EOF nor pool reuse can race an in-flight read.
    const auto& frame = *frames_.front();
    const size_t count =
        static_cast<size_t>((std::min<uint64_t>)(size, frame.size() - offset_));
    const auto* source = frame.data() + offset_;
    lock.unlock();
    const auto start = Clock::now();
    copy(data, source, count);
    const auto now = Clock::now();
    lock = Lock(stats_.read_lock);
    stats_.copy.Record(start, now);
    if (producer_stopped_) return -1;
    stats_.bytes += count;
    deadline_ = Clock::now() + stall_;
    offset_ += count;
    if (offset_ == frame.size()) {
      frames_.pop_front();
      offset_ = 0;
      changed_.notify_all();
    }
    return static_cast<int64_t>(count);
  } catch (...) {
    Abort(std::current_exception());
    return -1;
  }

 private:
  void Stop(std::exception_ptr failure, bool producer) {
    bool interrupt;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (stopped_ || (producer && producer_stopped_)) return;
      failure_ = failure;
      stopped_ = true;
      interrupt = !producer_stopped_.exchange(true);
    }
    changed_.notify_all();
    if (interrupt) interrupt_();
  }

  std::unique_lock<std::mutex> Lock(Timer& timer) {
    const auto start = Clock::now();
    std::unique_lock<std::mutex> lock(mutex_);
    timer.Record(start);
    return lock;
  }

  void CheckRunning() const {
    if (producer_stopped_) throw std::runtime_error("Export interrupted");
  }
  void Wait(std::unique_lock<std::mutex>& lock, Timer& timer) {
    const auto start = Clock::now();
    const auto deadline = deadline_;
    changed_.wait_until(lock, deadline);
    const auto now = Clock::now();
    timer.Record(start, now);
    if (!producer_stopped_ && now >= deadline_)
      throw std::runtime_error("Video export timed out waiting for frame stream");
  }

  Stats& stats_;
  const size_t frame_bytes_;
  const Clock::duration stall_;
  Time deadline_;
  const std::function<void()> interrupt_;
  mutable std::mutex mutex_;
  std::condition_variable changed_;
  std::exception_ptr failure_;
  std::atomic<bool> stopped_{false}, producer_stopped_{false};
  // Two queued frames plus the renderer's current and previous frame. VFR
  // duplicates share immutable storage until the final reader releases it.
  std::array<Frame, 4> buffers_;
  std::deque<Frame> frames_;
  size_t offset_ = 0;
  bool eof_ = false;
};
}  // namespace bangumi::video_export
