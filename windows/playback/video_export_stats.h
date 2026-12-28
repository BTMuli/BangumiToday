#pragma once

#include <algorithm>
#include "timing_samples.h"
#include <chrono>
#include <cmath>
#include <cstdint>
#include <iomanip>
#include <locale>
#include <sstream>

namespace bangumi::video_export {
using Clock = std::chrono::steady_clock;
using Time = Clock::time_point;

inline double Milliseconds(Clock::duration elapsed) {
  return std::chrono::duration<double, std::milli>(elapsed).count();
}

using Samples = TimingSamples;

struct Timer {
  uint64_t count = 0;
  Clock::duration total{};
  Clock::duration longest{};
  void Record(Time start, Time end = Clock::now()) {
    ++count;
    total += end - start;
    longest = (std::max)(longest, end - start);
  }
  void Write(std::ostream& out, const char* name) const {
    out << ' ' << name << "Count=" << count << ' ' << name
        << "Ms=" << Milliseconds(total) << ' ' << name
        << "MaxMs=" << Milliseconds(longest);
  }
};

// Each counter has a single writer (render, encoder, or serialized stream
// callback). Only summarize after both cores have released their callbacks.
struct Stats {
  Time start = Clock::now(), first{}, last{}, input_end{}, encoded{};
  Timer supply, render, readback, pts_reply, acquire_wait, push_wait,
      read_wait, copy, encoder, acquire_lock, push_lock, read_lock, source_lock,
      finish_lock, allocation;
  Samples gpu_render;
  uint64_t source = 0, output = 0, duplicates = 0, skipped = 0, boundary = 0;
  uint64_t bytes = 0, depth_sum = 0;
  size_t peak_depth = 0;
  double first_pts = 0, last_pts = 0;
  bool emitted = false;
  const char* render_stage = "init";
  const char* encoder_stage = "init";

  void Source(double pts) {
    if (!source) first_pts = pts;
    last_pts = pts;
    ++source;
    emitted = false;
  }

  // A fixed, half-open window after the first second of output. Short or
  // interrupted runs never extrapolate a full window from a partial count.
  static constexpr auto kWarmup = std::chrono::seconds(1);
  static constexpr auto kWindow = std::chrono::seconds(5);
  uint64_t window_frames = 0;
  void Output(Time now) {
    if (!output) first = now;
    last = now;
    if (now >= first + kWarmup && now < first + kWarmup + kWindow)
      ++window_frames;
    if (emitted) ++duplicates;
    emitted = true;
    ++output;
  }
  void EndSource() {
    if (!emitted) ++skipped;
  }

  bool Consistent(size_t frame_bytes) const {
    return source >= skipped && source - skipped + duplicates == output &&
           bytes == (output + boundary) * frame_bytes;
  }

  void Write(std::ostream& out, size_t frame_bytes, double fps) const {
    out << "renderStage=" << render_stage << " encoderStage=" << encoder_stage
        << " nativeMs=" << Milliseconds(Clock::now() - start)
        << " sourceFrames=" << source << " outputFrames=" << output
        << " duplicates=" << duplicates << " skipped=" << skipped
        << " boundary=" << boundary << " bytes=" << bytes
        << " expectedBytes=" << (output + boundary) * frame_bytes
        << " queuePeak=" << peak_depth;
    if (output + boundary)
      out << " queueMeanAtPush=" << static_cast<double>(depth_sum) /
          static_cast<double>(output + boundary);
    if (source) out << " firstPts=" << first_pts << " lastPts=" << last_pts;
    if (output) {
      out << " firstPushMs=" << Milliseconds(first - start)
          << " lastPushMs=" << Milliseconds(last - start)
          << " videoSeconds=" << static_cast<double>(output) / fps;
      if (last >= first + kWarmup + kWindow)
        out << " windowStartMs=" << Milliseconds(first + kWarmup - start)
            << " windowEndMs=" << Milliseconds(first + kWarmup + kWindow - start)
            << " windowFps=" << static_cast<double>(window_frames) / kWindow.count();
    }
    if (input_end != Time{}) out << " inputEndMs=" << Milliseconds(input_end - start);
    if (encoded != Time{}) {
      out << " encodedMs=" << Milliseconds(encoded - start);
      if (input_end != Time{}) out << " drainMs=" << Milliseconds(encoded - input_end);
    }
    supply.Write(out, "stepToFrame");
    render.Write(out, "render");
    gpu_render.Write(out, "gpuRender");
    readback.Write(out, "readback");
    pts_reply.Write(out, "ptsReply");
    acquire_lock.Write(out, "acquireLock");
    push_lock.Write(out, "pushLock");
    read_lock.Write(out, "readLock");
    source_lock.Write(out, "sourceLock");
    finish_lock.Write(out, "finishLock");
    allocation.Write(out, "bufferAlloc");
    acquire_wait.Write(out, "acquireWait");
    push_wait.Write(out, "pushWait");
    read_wait.Write(out, "readWait");
    copy.Write(out, "streamCopy");
    encoder.Write(out, "encoderThread");
  }
};
}  // namespace bangumi::video_export
