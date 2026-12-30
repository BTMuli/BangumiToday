#include <cstdint>
#include <deque>
#include <functional>
#include <iostream>
#include <limits>
#include <stdexcept>

#include "frame_scheduler.h"
#include "playback_presentation.h"
#include "render_queue.h"

namespace {
constexpr int64_t k24Fps = 41'708'375;
constexpr int64_t k30Fps = 33'333'333;
constexpr int64_t k60Fps = 16'666'667;

void Require(bool condition, const char* message) {
  if (!condition) throw std::runtime_error(message);
}

PlaybackFrameInfo Frame(int64_t target) {
  return {PlaybackFrameInfo::kPresent, target};
}

struct Playback {
  PlaybackFrameScheduler scheduler;
  int64_t target = 1'000'000'000;

  bool Next(int64_t interval, int64_t late, double render_ms) {
    target += interval;
    const auto frame = Frame(target);
    const bool skipped =
        scheduler.ShouldSkip(frame, target + late, false, false);
    if (!skipped) scheduler.RecordRender(frame, render_ms);
    return skipped;
  }

  void Warm(int64_t interval, double render_ms) {
    for (int i = 0; i < 16; ++i)
      Require(!Next(interval, 100'000, render_ms), "Warm frames were skipped");
  }
};

void CheckOrdinaryPlayback() {
  Playback playback;
  playback.Warm(k30Fps, 3.6);
  // Observed ordinary 30 FPS playback: callbacks were late, but rendering was
  // cheap and there was still time to display the frame before its successor.
  for (const int64_t late : {12'050'000LL, 6'120'000LL, 9'280'000LL})
    Require(!playback.Next(k30Fps, late, 3.6),
            "Ordinary playback lost a useful, slightly late frame");
  Require(playback.Next(k30Fps, 30'000'000, 3.6),
          "A frame that cannot fit its render cost was retained");
  Require(playback.Next(k30Fps, k30Fps, 3.6),
          "A whole-frame-late image was retained");
  Require(!playback.Next(k30Fps, 0, 3.6),
          "Playback did not recover after skips");

  Playback fractional;
  fractional.Warm(k24Fps, 3.6);  // 24000/1001 FPS.
  Require(!fractional.Next(k24Fps, 20'000'000, 3.6),
          "Fractional cadence used the 30 FPS budget");
  Require(fractional.Next(k24Fps, k24Fps, 3.6),
          "Fractional cadence did not discard an expired frame");
}

void CheckRenderCostAndOverload() {
  Playback cheap;
  cheap.Warm(k60Fps, 3.6);
  Require(!cheap.Next(k60Fps, 12'000'000, 3.6),
          "A cheap 60 FPS frame was skipped too early");
  Require(cheap.Next(k60Fps, 14'000'000, 3.6),
          "The render cost was not reserved at 60 FPS");

  Playback expensive;
  expensive.Warm(k60Fps, 12);
  Require(expensive.Next(k60Fps, 9'000'000, 12),
          "A costly 60 FPS frame ignored its render budget");

  Playback overloaded;
  overloaded.Warm(k30Fps, 50);
  Require(!overloaded.Next(k30Fps, 6'000'000, 50),
          "Slow rendering starved every slightly late frame");
  for (int i = 0; i < 8; ++i)
    Require(overloaded.Next(k30Fps, 100'000'000, 50),
            "Severely overdue frames were not skipped");
  Require(!overloaded.Next(k30Fps, 100'000'000, 50),
          "The maximum skip burst stopped making progress");
  Require(overloaded.scheduler.requires_progress(),
          "A forced progress frame was not protected at publication");
  Require(overloaded.Next(k30Fps, 100'000'000, 50),
          "Skipping did not resume after the progress frame");

  Playback spike;
  spike.Warm(k30Fps, 3.6);
  Require(!spike.Next(k30Fps, 0, 200), "An on-time slow frame was skipped");
  Require(!spike.Next(k30Fps, 12'000'000, 3.6),
          "One render spike caused ordinary frames to be discarded");

  // Skipping a frame must not change the cadence learned from target times.
  Playback gap;
  gap.Warm(k30Fps, 3.6);
  Require(gap.Next(k30Fps, 100'000'000, 3.6),
          "An expired frame was retained");
  Require(!gap.Next(k30Fps, 12'000'000, 3.6),
          "A skipped frame changed the learned cadence");
}

void CheckCadenceChanges() {
  Playback playback;
  playback.Warm(k30Fps, 26);
  Require(!playback.Next(k60Fps, 12'000'000, 3.6),
          "A speed change retained the old expensive render estimate");
  Require(!playback.Next(k60Fps, 12'000'000, 3.6),
          "The faster cadence did not calibrate");
  Require(playback.Next(k60Fps, 14'000'000, 3.6),
          "A faster cadence retained the old, longer frame budget");
  Require(!playback.Next(k24Fps, 25'000'000, 3.6),
          "A slower cadence retained the short frame budget");

  // Triple-speed 24 FPS uses a 13.9 ms cadence. A frame 6 ms late still fits,
  // while a frame that leaves less than one render cost of headroom does not.
  Playback accelerated;
  accelerated.Warm(k24Fps, 3.6);
  const int64_t threeTimes = k24Fps / 3;
  Require(!accelerated.Next(threeTimes, 6'000'000, 3.6),
          "3x playback discarded a frame with enough remaining time");
  Require(accelerated.Next(threeTimes, 11'000'000, 3.6),
          "3x playback ignored its shorter frame budget");
  Require(!accelerated.Next(k24Fps, 12'000'000, 3.6),
          "Returning to 1x retained the 3x budget");

  playback.target += 10'000'000'000;
  auto frame = Frame(playback.target);
  Require(!playback.scheduler.ShouldSkip(frame, frame.target_time + 12'000'000,
                                          false, false),
          "Pause/resume retained a stale timing estimate");
  playback.scheduler.RecordRender(frame, 200);
  Require(!playback.Next(k30Fps, 12'000'000, 3.6),
          "Pause time was learned as render demand");

  playback.target = 500'000'000;
  frame = Frame(playback.target);
  Require(!playback.scheduler.ShouldSkip(frame, frame.target_time + 12'000'000,
                                         false, false),
          "A backwards clock retained the previous cadence");
  Require(!playback.Next(k30Fps, 12'000'000, 3.6),
          "Playback did not recalibrate after a backwards clock");
}

void CheckSelectedCadence() {
  for (const int divisor : {3, 5}) {
    PlaybackFrameScheduler scheduler;
    PlaybackAsyncPublicationPolicy policy;
    int64_t target = 1'000'000'000;
    unsigned burst = 0, longest = 0;
    uint64_t stable = 0;
    for (int i = 0; i < 80; ++i) {
      // 24 FPS at 1.5x and 2.5x, retaining original timestamps.
      const int steps = divisor / 2 + (i % 2);
      target += k24Fps * 2 * steps / divisor;
      const auto frame = Frame(target);
      const bool overloaded = i >= 20;
      const bool skipped = scheduler.ShouldSkip(
          frame, target + (overloaded ? 100'000'000 : 0), false, false);
      const auto generation = scheduler.generation();
      const auto interval = scheduler.IntervalFor(frame, false);
      if (i == 4) stable = generation;
      if (i > 4) {
        Require(generation == stable && interval >= k24Fps - 1 &&
                    interval <= k24Fps + 1,
                "Alternating PTS repeatedly invalidated the cadence");
      }
      if (skipped) {
        if (++burst > longest) longest = burst;
      } else {
        burst = 0;
        if (scheduler.RecordCompletedRender(frame, 30, interval, generation))
          policy.Observe(30, interval, generation);
      }
      if (i == 19)
        Require(policy.active(generation), "Selected cadence blocked async");
    }
    Require(longest == 8, "Selected cadence lost overload progress");
  }
  Playback changing;
  changing.Warm(k30Fps, 3);
  for (int i = 0; i < 9; ++i)
    Require(changing.Next(i % 3 == 0 ? k60Fps : k24Fps, 100'000'000, 3) ==
                (i < 8), "Cadence changes reset the skip limit");
}

void CheckInactiveGpuScheduling() {
  using State = PlaybackPresentation;
  PlaybackGpuScheduling policy;
  for (auto reset : {State::active, State::hidden, State::windowed}) {
    Require(!policy.Update(State::inactive), "Boost on focus loss alone");
    for (double wait : {70.0, 70.0, 2.0, 70.0, 70.0}) {
      policy.ObserveWait(wait);
      Require(!policy.Update(State::inactive), "Boost on transient waits");
    }
    policy.ObserveWait(70.0);
    Require(policy.Update(State::inactive), "Sustained GPU waits ignored");
    policy.ObserveWait(2.0);
    Require(policy.Update(State::inactive), "Priority oscillates after recovery");
    Require(!policy.Update(reset), "Priority leaked out of background playback");
    for (int i = 0; i < 4; ++i) policy.ObserveWait(90.0);
    Require(!policy.Update(reset), "Boost outside inactive fullscreen");
  }
  policy.Update(State::inactive);
  for (int i = 0; i < 15; ++i) policy.ObserveWait(70.0);
  Require(!policy.Update(State::inactive), "Ineffective boost was retained");
  for (int i = 0; i < 3; ++i) policy.ObserveWait(70.0);
  Require(!policy.Update(State::inactive), "Ineffective boost was retried");
  policy.Update(State::active);
  policy.Update(State::inactive);
  for (int i = 0; i < 3; ++i) policy.ObserveWait(70.0);
  Require(policy.Update(State::inactive), "Backoff survived reactivation");
}

void CheckProtectedFramesAndInvalidSamples() {
  Playback playback;
  playback.Warm(k30Fps, 3.6);
  for (const uint64_t flag :
       {PlaybackFrameInfo::kRedraw, PlaybackFrameInfo::kRepeat,
        PlaybackFrameInfo::kBlockVsync}) {
    auto frame = Frame(playback.target + 100'000'000);
    frame.flags |= flag;
    Require(!playback.scheduler.ShouldSkip(
                frame, frame.target_time + 500'000'000, false, false),
            "An untimed frame was skipped");
    playback.scheduler.RecordRender(frame, 500);
  }
  auto frame = Frame(0);
  Require(!playback.scheduler.ShouldSkip(frame, 1'000'000'000, false, false),
          "A frame without a target was skipped");
  frame = {0, playback.target};
  Require(!playback.scheduler.ShouldSkip(frame, frame.target_time + 500'000'000,
                                         false, false),
          "A frame without PRESENT was skipped");
  frame = Frame(playback.target);
  for (const double elapsed :
       {0.0, -1.0, std::numeric_limits<double>::infinity(),
        std::numeric_limits<double>::quiet_NaN()})
    playback.scheduler.RecordRender(frame, elapsed);
  Require(!playback.Next(k30Fps, 12'000'000, 3.6),
          "Invalid/untimed measurements changed the render estimate");

  playback.target += k30Fps;
  frame = Frame(playback.target);
  Require(!playback.scheduler.ShouldSkip(frame, frame.target_time + 500'000'000,
                                         true, false),
          "A forced frame was skipped");
  Require(!playback.scheduler.ShouldSkip(frame, frame.target_time + 500'000'000,
                                         false, true),
          "The first resized frame was skipped");
  Require(!playback.Next(k30Fps, 12'000'000, 3.6),
          "The first resized frame retained the old estimate");

  Playback unknown;
  Require(!unknown.scheduler.ShouldSkip(Frame(1'000'000'000), 2'000'000'000,
                                        false, false),
          "A scheduler without a known cadence discarded its first frame");
}
void CheckDeferredCompletions() {
  Playback playback;
  playback.Warm(k24Fps, 1.5);
  auto first = Frame(playback.target + k24Fps);
  auto second = Frame(first.target_time + k24Fps);
  Require(!playback.scheduler.ShouldSkip(first, first.target_time, false, false),
          "First deferred frame was skipped");
  const auto generation = playback.scheduler.generation();
  const auto interval = playback.scheduler.IntervalFor(first, false);
  Require(!playback.scheduler.ShouldSkip(second, second.target_time, false, false),
          "Second deferred frame was skipped");
  Require(playback.scheduler.RecordCompletedRender(first, 30, interval, generation),
          "Older in-flight completion was discarded from the estimate");
  const auto third = Frame(second.target_time + k24Fps);
  Require(playback.scheduler.ShouldSkip(third, third.target_time + 38'000'000,
                                        false, false),
          "Deferred completion did not update the render estimate");
  const auto faster = Frame(third.target_time + k60Fps);
  playback.scheduler.ShouldSkip(faster, faster.target_time, false, false);
  Require(!playback.scheduler.RecordCompletedRender(second, 200, interval, generation),
          "Stale cadence completion polluted the faster estimate");
  const auto newer_generation = playback.scheduler.generation();
  playback.scheduler.Invalidate();
  Require(!playback.scheduler.RecordCompletedRender(faster, 30, k60Fps,
                                                     newer_generation),
          "Seek accepted an old completion");
}

void CheckTimedPublication() {
  constexpr int64_t target = 1'000'000'000;
  PlaybackPublicationPolicy policy;
  Require(policy.WaitNs(target, target - 50'000'000) == 50'000'000,
          "Early GPU completion was not held to the target");
  Require(policy.WaitNs(target, target) == 0 &&
              policy.WaitNs(target, target + 1'000'000) == 0,
          "Due or late frames were held again");
  Require(!policy.ShouldDiscard(target, k24Fps, target + k24Fps - 1,
                                true, false),
          "A useful slightly late frame was discarded");
  Require(!policy.ShouldDiscard(target, k24Fps, target + 220'000'000,
                                false, false),
          "The only available final frame was discarded");
  Require(!policy.ShouldDiscard(target, k24Fps, target + 220'000'000,
                                true, true),
          "A first, redraw or forced progress frame was discarded");
  Require(!policy.ShouldDiscard(target, 0, target + 220'000'000, true, false),
          "Unknown cadence was treated as expired");
  for (int i = 0; i < 2; ++i)
    Require(policy.ShouldDiscard(target, k24Fps, target + 220'000'000,
                                 true, false),
            "A severely expired frame with a newer due frame was retained");
  Require(!policy.ShouldDiscard(target, k24Fps, target + 220'000'000,
                                true, false),
          "Completed-frame discards starved playback");
  Require(policy.ShouldDiscard(target, k24Fps, target + k24Fps, true, false),
          "Discarding did not resume after progress");
  policy.Reset();
  Require(policy.ShouldDiscard(target, k24Fps, target + k24Fps, true, false),
          "A discontinuity retained the old discard count");
}

void CheckAdaptivePublication() {
  PlaybackAsyncPublicationPolicy policy;
  const uint64_t generation = 3;
  for (int i = 0; i < 20; ++i) policy.Observe(2, k24Fps, generation);
  Require(!policy.active(generation), "Cheap playback entered asynchronous mode");
  policy.Observe(30, k24Fps, generation);
  policy.Observe(30, k24Fps, generation);
  Require(!policy.active(generation), "Transient slow frames enabled async");
  policy.Observe(2, k24Fps, generation);
  for (int i = 0; i < 3; ++i) policy.Observe(30, k24Fps, generation);
  Require(policy.active(generation), "Sustained waits failed to enable async");
  for (int i = 0; i < 11; ++i) policy.Observe(3, k24Fps, generation);
  Require(policy.active(generation), "Recovery hysteresis too short");
  policy.Observe(3, k24Fps, generation);
  Require(!policy.active(generation), "Stable recovery failed to return to sync");
  for (int i = 0; i < 3; ++i) policy.Observe(30, k24Fps, generation);
  Require(!policy.active(generation + 1), "Old mode leaked to a different cadence");
  policy.Observe(2, k60Fps, generation + 1);
  Require(!policy.active(generation + 1), "New cadence failed to start sync");
  policy.Reset();
  Require(!policy.active(generation), "Seek did not reset the async mode");
}

void CheckCompletionWakes() {
  std::deque<std::function<void()>> tasks;
  uint64_t calls = 0, requests = 0;
  bool forced = false;
  PlaybackRenderQueue queue(
      [&](std::function<void()> task) { tasks.push_back(std::move(task)); },
      [&](bool force, double, uint64_t count) {
        ++calls;
        requests += count;
        forced = forced || force;
      });
  auto run = [&]() {
    auto task = std::move(tasks.front());
    tasks.pop_front();
    task();
  };
  queue.RequestPoll();
  queue.RequestPoll();
  Require(tasks.size() == 1, "Completion wakes failed to coalesce");
  run();
  Require(calls == 1 && requests == 0, "Poll wake inflated real frame count");
  queue.RequestPoll();
  queue.Request();
  queue.Request(true);
  Require(tasks.size() == 1, "Frame wake raced with poll wake");
  run();
  Require(calls == 2 && requests == 2 && forced,
          "Poll coalescing lost a real or forced request");
  queue.Close();
  queue.RequestPoll();
  queue.Request();
  Require(tasks.empty(), "Closed render queue accepted a wake");
}
}  // namespace

int main() {
  try {
    CheckOrdinaryPlayback();
    CheckRenderCostAndOverload();
    CheckCadenceChanges();
    CheckSelectedCadence();
    CheckInactiveGpuScheduling();
    CheckProtectedFramesAndInvalidSamples();
    CheckDeferredCompletions();
    CheckTimedPublication();
    CheckAdaptivePublication();
    CheckCompletionWakes();
    std::cout << "PASS: ordinary playback jitter, render budgets, overload "
                 "progress, cadence changes and protected frames\n";
    return 0;
  } catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
