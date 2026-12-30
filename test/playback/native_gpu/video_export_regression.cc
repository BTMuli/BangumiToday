// Pure frame-stream and timing checks. No player, media file, codec, or GPU.
#include <future>
#include <iostream>
#include <limits>
#include <string>
#include <thread>

#include "inference/export_stats.h"
#include "inference/inference_trace.h"
#include "render_diagnostics.h"
#include "video_export_cleanup.h"
#include "video_export_stream.h"
#include "video_export_summary.h"

namespace {
using namespace bangumi::video_export;
using namespace std::chrono_literals;

void Require(bool condition, const char* message) {
  if (!condition) throw std::runtime_error(message);
}

void CheckCounts(bool boundary) {
  Stats stats;
  FrameStream stream(stats, 4, 2s, [] {});
  auto source = stream.Acquire();
  *source = {1, 2, 3, 4};
  stream.Source(0);
  stream.Push(source);
  stream.Push(source);
  stats.EndSource();
  source.reset();
  auto next = stream.Acquire();
  *next = {5, 6, 7, 8};
  stream.Source(0.01);
  stats.EndSource();  // No output for this source timestamp.
  stream.Source(0.08);
  char data[16]{};
  Require(stream.Read(data, 3) == 3 && stream.Read(data + 3, 5) == 1,
          "Partial read crossed a frame");
  Require(stream.Read(data + 4, 4) == 4 && data[0] == 1 && data[4] == 1,
          "Queued duplicates were overwritten");
  stream.Push(next);
  stats.EndSource();
  if (boundary) stream.Push(next, true);
  stream.Finish();
  Require(!stream.Drained(), "Accepted premature encoder EOF");
  Require(stream.Read(data + 8, 4) == 4 && data[8] == 5, "Wrong final frame");
  if (boundary)
    Require(stream.Read(data + 12, 4) == 4 && data[12] == 5, "Missing boundary");
  Require(stream.Read(data, 4) == 0 && stream.Drained(), "Missing EOF");
  Require(stats.source == 3 && stats.output == 3 && stats.duplicates == 1 &&
              stats.skipped == 1 && stats.boundary == (boundary ? 1u : 0u) &&
              stats.peak_depth == 2 && stats.Consistent(4),
          "Wrong VFR totals");
  --stats.bytes;
  Require(!stats.Consistent(4), "Truncated stream counted as complete");
}

void CheckSilentSource() {
  const std::string source = "D:\\短片 测试.mp4";
  const auto message = "No audio streams in file " + source + ".\n";
  const auto followup = "Can not open external file " + source + ".\n";
  OptionalAudioLogs logs;
  Require(!logs.Consume("cplayer", followup, source) &&
              logs.Consume("cplayer", message, source) &&
              logs.Consume("cplayer", followup, source) &&
              !logs.Consume("cplayer", followup, source),
          "Silent source was rejected");
  Require(!logs.Consume("cplayer", message, "different.mp4") &&
              !logs.Consume("encode", message, source) &&
              !logs.Consume("cplayer", message + "I/O error", source) &&
              !logs.Consume("cplayer", "Failed to open " + source, source),
          "Suppressed an unrelated encoder failure");
}

void CheckInterruption() {
  Stats stats;
  unsigned notifications = 0;
  FrameStream stream(stats, 4, 2s, [&] { ++notifications; }, 2s);
  const auto frame = stream.Acquire();
  stream.Push(frame);
  stream.Push(frame);
  auto producer = std::async(std::launch::async, [&] {
    try {
      stream.Push(frame);
    } catch (const std::runtime_error&) {
      stream.Abort(std::current_exception());
    }
  });
  Require(producer.wait_for(20ms) == std::future_status::timeout,
          "A third frame entered the bounded queue");
  stream.Abort();
  producer.get();
  Require(notifications == 1 && !stream.failure() && stats.output == 2,
          "Cancellation did not win over secondary failures");

  Stats initial;
  FrameStream loading(initial, 4, 30min, [&] { ++notifications; });
  auto reader = std::async(std::launch::async, [&] {
    char data[4];
    return loading.Read(data, sizeof(data));
  });
  const auto failed = std::make_exception_ptr(std::runtime_error("load failed"));
  loading.Abort(failed);
  loading.Abort();
  Require(reader.get() == -1 && notifications == 2 && loading.failure() == failed,
          "Startup failure did not interrupt reading or retain the first cause");

  Stats unloading;
  FrameStream cancelled_read(unloading, 4, 2s, [] {});
  cancelled_read.CancelRead();
  char data[4];
  Require(cancelled_read.Read(data, 4) == -1 && !cancelled_read.stopped(),
          "mpv reader cancellation masked the encoder error");

  Stats pool_stats;
  FrameStream pool(pool_stats, 4, 2s, [] {});
  const Frame held[] = {pool.Acquire(), pool.Acquire(), pool.Acquire(), pool.Acquire()};
  auto blocked = std::async(std::launch::async, [&] {
    try {
      pool.Acquire();
      return false;
    } catch (const std::runtime_error&) {
      return true;
    }
  });
  Require(held[0] != held[3] && blocked.wait_for(20ms) == std::future_status::timeout,
          "Frame pool exceeded its limit");
  pool.Abort(failed);
  Require(blocked.get() && pool.failure() == failed, "Pool wait ignored failure");
}

void CheckTimeouts() {
  Stats stats;
  FrameStream stalled(stats, 4, 10ms, [] {});
  char data[4];
  Require(stalled.Read(data, 4) == -1 && stalled.failure() &&
              stats.read_wait.count > 0, "Read timeout escaped the callback");

  Stats finalizing;
  FrameStream drain(finalizing, 4, 30min, [] {}, 10ms);
  drain.Finish();
  try {
    drain.CheckEncoder(Clock::now() + 1s);
    throw std::logic_error("Finalization did not time out");
  } catch (const std::runtime_error& error) {
    Require(std::string(error.what()).find("finalizing") != std::string::npos,
            "Finalization was treated as model startup");
  }
}

void CheckRenderCleanup() {
  for (const int faults : {0, 1, 2, 4, 7}) {
    std::string order;
    const auto failure = ReleaseRenderContext(
        [&](bool current) {
          order += current ? '+' : '-';
          if (faults & (current ? 1 : 4))
            throw std::runtime_error(current ? "bind" : "unbind");
        },
        [&] {
          order += 'F';
          if (faults & 2) throw std::runtime_error("free");
        });
    Require(order == "+F-" && !!failure == (faults != 0),
            "Render cleanup skipped a step or lost a failure");
    if (!failure) continue;
    try {
      std::rethrow_exception(failure);
    } catch (const std::runtime_error& e) {
      const auto expected = faults & 1 ? "bind" : faults & 2 ? "free" : "unbind";
      Require(std::string(e.what()) == expected, "Cleanup masked first failure");
    }
    Stats stats;
    FrameStream stream(stats, 4, 2s, [] {});
    stream.Abort();
    stream.AbortProducer(failure);
    Require(!stream.failure(), "EGL cleanup replaced explicit cancellation");
  }
}

void CheckReaderStop() {
  for (bool wait_for_pool : {false, true}) {
    Stats stats;
    std::atomic<int> signals{0};
    FrameStream stream(stats, 4, 2s, [&] { ++signals; });
    const Frame held[] = {stream.Acquire(), stream.Acquire(),
                          stream.Acquire(), stream.Acquire()};
    stream.Push(held[0]);
    stream.Push(held[1]);
    auto producer = std::async(std::launch::async, [&] {
      try {
        if (wait_for_pool) stream.Acquire();
        else stream.Push(held[2]);
        return false;
      } catch (...) {
        stream.AbortProducer(std::current_exception());
        return true;
      }
    });
    Require(producer.wait_for(20ms) == std::future_status::timeout,
            "Producer did not block");
    stream.CancelRead();
    stream.CancelRead();
    Require(producer.wait_for(1s) == std::future_status::ready && producer.get() &&
                stream.producer_stopped() && !stream.stopped() && signals == 1,
            "Reader exit did not promptly stop producer and model preparation");
    const auto encoder = std::make_exception_ptr(std::runtime_error("encoder"));
    stream.Abort(encoder);
    stream.Abort();
    Require(stream.failure() == encoder && signals == 1,
            "Secondary interruption replaced encoder failure");
  }
  Stats stats;
  FrameStream drained(stats, 4, 2s, [] {});
  drained.Finish();
  drained.CancelRead();
  char data[4];
  Require(!drained.producer_stopped() && drained.Read(data, 4) == 0,
          "Normal unload became a failure");

  FrameStream pending(stats, 4, 30min, [] {});
  pending.Push(pending.Acquire());
  pending.Finish();  // EOF with unread data is not drained.
  pending.CancelRead();
  pending.CheckEncoder();
  try {
    pending.CheckEncoder(Clock::now() + 6s);
    throw std::logic_error("Missing encoder event left reader stop pending");
  } catch (const std::runtime_error& e) {
    Require(std::string(e.what()).find("stopped reading") != std::string::npos,
            "Reader stop misreported as generic timeout");
  }
}

void CheckConcurrentStop() {
  Stats stats;
  std::atomic<int> interrupts{0};
  FrameStream stream(stats, 4, 30min, [&] { ++interrupts; });
  const auto encoder = std::make_exception_ptr(std::runtime_error("encoder"));
  std::promise<void> start;
  auto gate = start.get_future().share();
  std::thread reader([&] { gate.wait(); stream.CancelRead(); });
  std::thread user([&] { gate.wait(); stream.Abort(); });
  std::thread failure([&] { gate.wait(); stream.Abort(encoder); });
  start.set_value();
  reader.join();
  user.join();
  failure.join();
  const auto first = stream.failure();
  stream.AbortProducer(std::make_exception_ptr(std::runtime_error("interrupted")));
  stream.Abort(first ? std::exception_ptr{} : encoder);
  Require(stream.stopped() && stream.producer_stopped() && interrupts == 1 &&
              (!first || first == encoder) && stream.failure() == first,
          "Concurrent stop sent duplicate interrupts or lost the first cause");
}

void CheckUnlockedWork(bool copying) {
  Stats stats;
  FrameStream stream(stats, 4, 2s, [] {});
  std::promise<void> entered, resume;
  auto gate = resume.get_future();
  const auto pause = [&] {
    entered.set_value();
    gate.wait();
  };
  if (copying) {
    stream.Push(stream.Acquire());
    stream.Finish();
  }
  auto work = std::async(std::launch::async, [&] {
    if (copying) {
      char data[4];
      return stream.ReadWith(data, 4, [&](char* dst, const uint8_t* src, size_t n) {
        pause();
        std::memcpy(dst, src, n);
      }) == -1;
    }
    try {
      stream.AcquireWith([&](size_t size) {
        pause();
        return std::make_shared<Bytes>(size);
      });
      return false;
    } catch (const std::runtime_error&) {
      return true;
    }
  });
  entered.get_future().wait();
  auto cancel = std::async(std::launch::async, [&] {
    stream.Abort();
    return !stream.Drained();
  });
  const bool prompt = cancel.wait_for(1s) == std::future_status::ready;
  resume.set_value();
  Require(prompt && cancel.get() && work.get() && stats.bytes == 0,
          "Allocation or copying blocked abort or committed cancelled bytes");
  Require(stats.allocation.count == 1 && stats.acquire_lock.count == 2 &&
              stats.read_lock.count == (copying ? 2u : 0u) &&
              stats.copy.count == (copying ? 1u : 0u) &&
              stats.push_lock.count == (copying ? 1u : 0u) &&
              stats.read_wait.count == 0 && stats.acquire_wait.count == 0,
          "Lock, allocation, copy and condition waits were conflated");
}

void CheckInferenceAccounting() {
  using bangumi::inference::ExportStats;
  using Build = bangumi::inference::TrtEngineBuild;
  ExportStats stats;
  auto invoke = [&](ExportStats::Call call, int result) {
    ExportStats::Attempt attempt(&stats, call);
    if (result < 0) return;
    if (result > 0) throw std::runtime_error("submit failed");
    attempt.Success();
  };
  invoke(ExportStats::Call::kConfigure, -1);
  invoke(ExportStats::Call::kConfigure, 0);
  invoke(ExportStats::Call::kInfer, -1);
  invoke(ExportStats::Call::kInfer, 0);
  try {
    invoke(ExportStats::Call::kInfer, 1);
  } catch (const std::runtime_error&) {
  }
  std::ostringstream out;
  stats.Write(out);
  Require(out.str().find("janaiAttempts=3 janaiFrames=1 janaiFailed=2 "
                         "janaiConfigErrors=1 trtCache=unavailable") != std::string::npos,
          "Configuration, rejected input and submit errors were mixed");

  Build::Result result;
  stats.BeginPreparation();
  stats.RecordPreparation(result);  // Still preparing.
  result.phase = Build::Phase::kReady;
  result.build_required = true;
  result.prepare_ms = 50;
  result.compile_ms = 30;
  result.load_warmup_ms = 10;
  stats.RecordPreparation(result);
  stats.RecordPreparation(result);  // Same generation, new color matrix.
  Require(std::string(stats.Cache()) == "compile" && stats.compile == 1,
          "Duplicate build snapshot counted twice");
  result.build_required = false;
  result.prepare_ms = 15;
  result.compile_ms = 0;
  for (int i = 0; i < 2; ++i) {
    stats.BeginPreparation();
    stats.RecordPreparation(result);
  }
  result.reused_session = true;
  result.prepare_ms = 1;
  result.load_warmup_ms = 0;
  stats.BeginPreparation();
  stats.RecordPreparation(result);
  Require(std::string(stats.Cache()) == "mixed" && stats.disk == 2 &&
              stats.memory == 1 && stats.prepare_ms == 81 &&
              stats.compile_ms == 30 && stats.load_warmup_ms == 30,
          "Reconfiguration lost a preparation or mislabeled a mixed run");
  result.phase = Build::Phase::kFailed;
  result.prepare_ms = 8;
  result.compile_ms = 5;
  stats.BeginPreparation();
  stats.RecordPreparation(result);
  Require(stats.prepare_failed == 1 && stats.memory == 1 &&
              stats.prepare_ms == 89 && stats.compile_ms == 35,
          "Failed preparation lost time or counted as a cache hit");
}

void CheckSummaryTransfer() {
  using bangumi::inference::InferenceDiagnostics;
  const auto offline = InferenceDiagnostics::Create(true);
  const auto playback = InferenceDiagnostics::Create(false);
  Require(offline.summary && !offline.writer && playback.writer && !playback.summary,
          "Offline contexts must never own a stats writer");
  const auto name = L"Local\\BangumiToday.SummaryTest." +
                    std::to_wstring(GetCurrentProcessId());
  const auto other = name + L".other";
  const std::string unavailable = "janaiStats=unavailable";
  {
    InferenceSummary previous(name.c_str());
    InferenceSummary::Publish(name, "janaiFrames=7");
    Require(previous.Read() == "janaiFrames=7", "Cannot open summary by name");
  }
  InferenceSummary first(name.c_str()), second(other.c_str()), missing(nullptr);
  Require(first.Read() == unavailable && missing.Read() == unavailable,
          "Missing filter reported success");
  std::thread shim([&] { InferenceSummary::Publish(name, "janaiFrames=9"); });
  shim.join();
  Require(first.Read() == "janaiFrames=9" && second.Read() == unavailable,
          "In-memory summary missing or leaked between tasks");
  InferenceSummary::Publish(other, std::string(4096, 'x'));
  InferenceSummary::Publish(name, "janaiFrames=1");
  Require(first.Read() == unavailable && second.Read() == unavailable,
          "Duplicate or oversized summary reported misleading totals");
}

void CheckSharedTimingDistributions() {
  Samples samples;
  samples.Add(-1);
  samples.Add(std::numeric_limits<double>::quiet_NaN());
  samples.Add(std::numeric_limits<double>::infinity());
  Require(samples.count() == 0 && samples.Percentile(95) == 0,
          "Invalid samples polluted timing distribution");
  for (int i = 1; i <= 100; ++i) samples.Add(i);
  Require(samples.count() == 100 && samples.maximum() == 100 &&
              samples.Percentile(50) >= 50 && samples.Percentile(50) <= 51.1 &&
              samples.Percentile(95) >= 95 && samples.Percentile(95) <= 97 &&
              samples.Percentile(99) >= 99 && samples.Percentile(99) <= 100 &&
              samples.Percentile(100) == 100,
          "Bounded timing percentile outside expected bin or measured maximum");
  Samples one;
  one.Add(0.003);
  Require(one.Percentile(99) == one.maximum(), "Percentile exceeded actual max");

  auto timings = std::make_unique<PlaybackFrameTimings>();
  PlaybackRenderSample frame{};
  const auto wait = static_cast<size_t>(PlaybackRenderStage::copy_wait);
  const auto before = PlaybackRenderClock::now();
  { ScopedPlaybackTiming timer(&frame, PlaybackRenderStage::copy_wait); }
  const auto after = PlaybackRenderClock::now();
  { ScopedPlaybackTiming timer(&frame, PlaybackRenderStage::prior_copy); }
  Require(frame.measured[wait] && frame.gpu_wait_started >= before &&
              frame.gpu_wait_started <= after,
          "GPU wait start does not identify the completion query");
  frame.stages[wait] = 7;
  frame.gpu_polls = 3;
  frame.interval_ns = 41'666'667;
  frame.output_lateness_ms = 42;
  timings->Record(frame, true);
  frame.gpu_polls = 5;
  frame.gpu_timeout = true;
  frame.device_lost = true;
  timings->Record(frame, false);
  Require(timings->elapsed.count() == 1 && timings->wait.count() == 1 &&
              timings->wait.maximum() == 7 && timings->render.count() == 0 &&
              timings->publish.count() == 0 && timings->past_interval == 1 &&
              timings->polls == 8 && timings->max_polls == 5 &&
              timings->timeouts == 1 && timings->device_losses == 1,
          "Failed or unavailable stages polluted successful-frame statistics");
  PlaybackTextureTiming texture;
  Samples imports;
  const auto ready = PlaybackRenderClock::now();
  texture.ready = ready;
  texture.Sample(imports, ready + 3ms);
  texture.Sample(imports, ready + 8ms);
  Require(imports.count() == 1 && imports.maximum() == 3,
          "Repeated import duplicated immutable-frame timing");
}

void CheckInferenceGenerations() {
  using bangumi::inference::InferenceDiagnostics;
  using bangumi::inference::FramePipeline;
  const auto disabled = InferenceDiagnostics::Create(false, false);
  Require(disabled.writer && !disabled.timings(),
          "Disabling playback histogram also disabled status writer");
  auto playback = InferenceDiagnostics::Create(false);
  auto offline = InferenceDiagnostics::Create(true, false);
  Require(playback.timings() && offline.timings() && !offline.writer,
          "Playback and offline diagnostic sinks are not isolated");
  FramePipeline::Timing sample{};
  sample.gpu_measured = true;
  sample.gpu_frame = 1;
  sample.gpu_inference_ms = 8;
  for (bool is_offline : {false, true}) {
    auto* times = is_offline ? offline.timings() : playback.timings();
    times->BeginPipeline(is_offline);
    sample.execution = FramePipeline::Timing::Execution::kCudaGraph;
    sample.skipped_pending_measurement = false;
    times->Record(sample);
    sample.execution = FramePipeline::Timing::Execution::kEnqueue;
    sample.skipped_pending_measurement = true;
    times->Record(sample);
    Require(times->submit.count() == 2 && times->inference.count() == 1 &&
                times->graph_frames == 1 && times->enqueue_frames == 1 &&
                times->pending_skips == 1,
            "Repeated GPU timing counted as another measured frame");
    times->BeginPipeline(is_offline);
    sample.execution = FramePipeline::Timing::Execution::kDirectML;
    sample.skipped_pending_measurement = false;
    times->Record(sample);
    Require(times->generation == 2 &&
                times->graph_frames == (is_offline ? 1u : 0u) &&
                times->enqueue_frames == (is_offline ? 1u : 0u) &&
                times->pending_skips == (is_offline ? 1u : 0u) &&
                times->submit.count() == (is_offline ? 3u : 1u) &&
                times->inference.count() == (is_offline ? 2u : 1u),
            "Pipeline generation reset or offline accumulation incorrect");
  }
}

void CheckInferenceTrace() {
  bangumi::inference::InferenceTrace trace;
  std::ostringstream out;
  trace.Write(out, 1, 1);
  Require(out.str().find("traceCompleted=0\ntraceMissed=0\ninferenceTrace=\n") !=
              std::string::npos, "An unresolved event produced a timing");
  // The next submission threw before recording its end event. The first
  // event is still pending and must not be counted as another miss.
  out.str("");
  trace.Write(out, 2, 1);
  Require(out.str() == "traceSubmitted=2\ntraceCompleted=0\ntraceMissed=1\n"
                       "inferenceTrace=\n",
          "An interrupted submission was left in flight");
  out.str("");
  trace.Write(out, 2, 0);
  Require(out.str().find("traceCompleted=0\ntraceMissed=2\n") !=
              std::string::npos, "Unrecoverable events were left in flight");
  for (uint64_t i = 1; i <= 100; ++i) {
    if (i != 70) trace.Add({i, 1000, 42000, 1.25f, 31.5f, i % 2 == 0});
  }
  out.str("");
  trace.Write(out, 101, 1);
  out << 1.5;
  const auto text = out.str();
  Require(text.find("traceSubmitted=101\ntraceCompleted=99\ntraceMissed=1\n"
                    "inferenceTrace=4,1000,42000,1.2500,31.5000,1;5,") == 0 &&
              text.find(";70,") == std::string::npos &&
              text.find(";99,1000,42000,1.2500,31.5000,0;100,1000,42000,"
                        "1.2500,31.5000,1\n1.5") != std::string::npos,
          "Trace lost submission identity, ordering or stream precision");

  bangumi::inference::FilterTrace filter;
  filter.Reset();
  for (int i = 0; i < 511; ++i) filter.Add({'P', i, i, i, 5, 0});
  filter.Add({'I', 520, 523, 650, 6, 62});
  filter.Add({'W', 651, 658, 670, 6, 42});
  out.str("");
  filter.Write(out);
  Require(out.str().find("filterCalls=513\n"
                         "filterTrace=2,P,1,1,1,5,0;") == 0 &&
              out.str().find(";512,I,520,523,650,6,62;513,W,651,658,670,6,42\n")
                  != std::string::npos,
          "Filter trace lost poll order or the older wait ticket");
  filter.Reset();
  out.str("");
  filter.Write(out);
  Require(out.str() == "filterCalls=0\nfilterTrace=\n",
          "Filter trace crossed a pipeline generation");
}

void CheckTiming() {
  Stats stats;
  const auto origin = Clock::now();
  for (auto delta : {0ms, 999ms, 1000ms, 5999ms, 6000ms})
    stats.Output(origin + delta);
  Require(stats.window_frames == 2, "Throughput window boundaries changed");
  bangumi::inference::ExportStats inference;
  bangumi::inference::FramePipeline::Timing t;
  inference.Record(t);
  std::ostringstream empty;
  inference.Write(empty);
  Require(empty.str().find("gpuInferenceCount=0 ") != std::string::npos &&
              empty.str().find("gpuInferenceMeanMs=") == std::string::npos,
          "Unavailable timings should not report a zero mean");
  t.gpu_measured = true;
  t.gpu_frame = 1;
  t.gpu_inference_ms = 3;
  inference.Record(t);
  inference.Record(t);
  t.gpu_frame = 4;
  t.gpu_inference_ms = 7;
  inference.RecordGpu(t);
  std::ostringstream out;
  inference.Write(out);
  const auto text = out.str();
  Require(text.find("gpuInferenceCount=2 gpuInferenceMeanMs=5 ") != std::string::npos &&
              text.find("frameSubmitCount=3 ") != std::string::npos,
          "Stale GPU timings or final poll counted as new submissions");
}
}  // namespace

int main() try {
  CheckCounts(false);
  CheckCounts(true);
  CheckSilentSource();
  CheckInterruption();
  CheckTimeouts();
  CheckRenderCleanup();
  CheckReaderStop();
  CheckConcurrentStop();
  CheckUnlockedWork(false);
  CheckUnlockedWork(true);
  CheckInferenceAccounting();
  CheckSummaryTransfer();
  CheckTiming();
  CheckSharedTimingDistributions();
  CheckInferenceGenerations();
  CheckInferenceTrace();
  std::cout << "PASS: frame stream, cleanup, cancellation, JaNai and TensorRT statistics\n";
  return 0;
} catch (const std::exception& e) {
  std::cerr << e.what() << '\n';
  return 1;
}
