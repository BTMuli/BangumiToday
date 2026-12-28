#pragma once

#include "../video_export_stats.h"
#include "frame_pipeline.h"
#include "stats_writer.h"
#include "trt_engine_cache.h"

namespace bangumi::inference {

// CPU timings describe the current submission. GPU timings may stay unchanged
// across several submissions while the D3D and CUDA measurements retire.
struct ExportStats {
  video_export::Samples context_wait, context_hold, map, unmap, submit,
      input, inference, output, total;
  uint64_t last_gpu_frame = 0;

  uint64_t frames = 0, failed = 0, config_errors = 0;
  uint64_t memory = 0, disk = 0, compile = 0, prepare_failed = 0;
  double prepare_ms = 0, compile_ms = 0, load_warmup_ms = 0;
  bool preparing = false;

  // Construct under the context mutex, before argument validation. Any
  // early return or exception is a failure unless explicitly marked OK.
  enum class Call { kInfer, kConfigure };
  class Attempt {
   public:
    Attempt(ExportStats* stats, Call call) : stats_(stats), call_(call) {}
    Attempt(const Attempt&) = delete;
    Attempt& operator=(const Attempt&) = delete;
    void Success() { success_ = true; }
    ~Attempt() {
      if (!stats_) return;
      if (call_ == Call::kConfigure) {
        if (!success_) ++stats_->config_errors;
      } else if (success_) {
        ++stats_->frames;
      } else {
        ++stats_->failed;
      }
    }

   private:
    ExportStats* stats_;
    Call call_;
    bool success_ = false;
  };

  void BeginPreparation() { preparing = true; }

  // Reconfiguring the same slot and shape may read the same snapshot again.
  void RecordPreparation(const TrtEngineBuild::Result& result) {
    if (!preparing || result.phase == TrtEngineBuild::Phase::kPreparing) return;
    preparing = false;
    prepare_ms += result.prepare_ms;
    compile_ms += result.compile_ms;
    load_warmup_ms += result.load_warmup_ms;
    if (result.phase == TrtEngineBuild::Phase::kFailed) ++prepare_failed;
    else if (result.reused_session) ++memory;
    else if (result.build_required) ++compile;
    else ++disk;
  }

  const char* Cache() const {
    if ((memory != 0) + (disk != 0) + (compile != 0) + (prepare_failed != 0) > 1)
      return "mixed";
    if (memory) return "memory";
    if (disk) return "disk";
    if (compile) return "compile";
    return prepare_failed ? "failed" : "unavailable";
  }

  void Record(const FramePipeline::Timing& timing) {
    context_wait.Add(timing.context_wait_ms);
    context_hold.Add(timing.context_hold_ms);
    map.Add(timing.cuda_map_ms);
    unmap.Add(timing.cuda_unmap_ms);
    submit.Add(timing.to_frame_ms);
    RecordGpu(timing);
  }

  void RecordGpu(const FramePipeline::Timing& timing) {
    if (!timing.gpu_measured || timing.gpu_frame <= last_gpu_frame) return;
    last_gpu_frame = timing.gpu_frame;
    input.Add(timing.gpu_input_copy_ms);
    inference.Add(timing.gpu_inference_ms);
    output.Add(timing.gpu_output_copy_ms);
    total.Add(timing.gpu_total_ms);
  }

  void Write(std::ostream& out) const {
    out << " janaiAttempts=" << frames + failed << " janaiFrames=" << frames
        << " janaiFailed=" << failed << " janaiConfigErrors=" << config_errors
        << " trtCache=" << Cache() << " trtMemoryCount=" << memory
        << " trtDiskCount=" << disk << " trtCompileCount=" << compile
        << " trtFailedCount=" << prepare_failed
        << " trtPrepareMs=" << prepare_ms << " trtCompileMs=" << compile_ms
        << " trtLoadWarmupMs=" << load_warmup_ms;
    context_wait.Write(out, "contextWait");
    context_hold.Write(out, "contextHold");
    map.Write(out, "cudaMap");
    unmap.Write(out, "cudaUnmap");
    submit.Write(out, "frameSubmit");
    input.Write(out, "gpuInput");
    inference.Write(out, "gpuInference");
    output.Write(out, "gpuOutput");
    total.Write(out, "gpuTotal");
  }
};

// Select the sink only after parsing the shim configuration. An offline
// context must never start (or have to join) a file writer.
struct InferenceDiagnostics {
  std::unique_ptr<ExportStats> summary;
  std::unique_ptr<PlaybackStatsWriter> writer;

  static InferenceDiagnostics Create(bool offline) {
    if (offline) return {std::make_unique<ExportStats>(), nullptr};
    return {nullptr, std::make_unique<PlaybackStatsWriter>()};
  }
};
}  // namespace bangumi::inference
