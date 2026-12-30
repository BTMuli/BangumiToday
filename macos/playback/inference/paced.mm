// Copyright (c) BangumiToday contributors. Licensed under the project MIT license.
#include "aji_macos.h"

#import <CommonCrypto/CommonDigest.h>
#import <Foundation/Foundation.h>
#include <mach/mach_time.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <vector>

namespace {

constexpr int kFPS = 24;
constexpr int kWarmup = 5;

struct Sample {
  uint64_t target = 0, wake = 0, submitted = 0, finished = 0;
  double prediction_ms = 0;
};

// Only the serial completion callback writes next and finished. The owner
// waits for one signal per output before reusing a slot or reading its time.
struct Completions {
  dispatch_semaphore_t ready = dispatch_semaphore_create(0);
  std::vector<Sample> samples;
  size_t next = 0;
};

void Completed(void* opaque) {
  auto* state = static_cast<Completions*>(opaque);
  state->samples[state->next++].finished = mach_absolute_time();
  dispatch_semaphore_signal(state->ready);
}

CVPixelBufferRef MakeNV12Pattern(int pattern) {
  NSDictionary* attrs = @{
    (__bridge NSString*)kCVPixelBufferMetalCompatibilityKey: @YES,
    (__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey: @{},
  };
  CVPixelBufferRef frame = nullptr;
  if (CVPixelBufferCreate(nullptr, 1920, 1080,
          kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
          (__bridge CFDictionaryRef)attrs, &frame) != kCVReturnSuccess)
    return nullptr;
  CVBufferSetAttachment(frame, kCVImageBufferYCbCrMatrixKey,
      kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
  CVBufferSetAttachment(frame, kCVImageBufferTransferFunctionKey,
      kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
  CVBufferSetAttachment(frame, kCVImageBufferColorPrimariesKey,
      kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
  CVBufferSetAttachment(frame, kCVImageBufferChromaLocationTopFieldKey,
      kCVImageBufferChromaLocation_Left, kCVAttachmentMode_ShouldPropagate);
  if (CVPixelBufferLockBaseAddress(frame, 0) != kCVReturnSuccess) {
    CVPixelBufferRelease(frame);
    return nullptr;
  }
  uint32_t seed = 12345;
  for (int p = 0; p < 2; ++p) {
    auto* base = static_cast<uint8_t*>(CVPixelBufferGetBaseAddressOfPlane(frame, p));
    for (int y = 0; y < (1080 >> p); ++y) {
      auto* row = base + y * CVPixelBufferGetBytesPerRowOfPlane(frame, p);
      for (int x = 0; x < 1920; ++x) {
        if (pattern == 0) {
          row[x] = p ? 80 + (x * 13 + y * 7) % 97
                     : 16 + (x * 17 + y * 29 + ((x / 4) ^ (y / 4)) * 37) % 220;
        } else if (pattern == 1) {
          row[x] = p ? 128 : 16 + x * 219 / 1919;
        } else {
          seed = 1664525 * seed + 1013904223;
          row[x] = 16 + (seed >> 16) % (p ? 225 : 220);
        }
      }
    }
  }
  CVPixelBufferUnlockBaseAddress(frame, 0);
  return frame;
}

bool Measure(bt_aji_macos_pipeline* pipeline, Completions& state,
             CVPixelBufferRef* frames, int count) {
  int received = 0;
  auto receive = [&] {
    dispatch_semaphore_wait(state.ready, DISPATCH_TIME_FOREVER);
    bt_aji_macos_status status = {};
    status.struct_size = sizeof(status);
    CVPixelBufferRef output = nullptr;
    double service = 0;
    int code = bt_aji_macos_pipeline_receive(pipeline, &output, &status, &service);
    if (code != BT_AJI_MACOS_OK || !output) {
      std::fprintf(stderr, "Receive failed (%d) %s\n", code, status.error);
      return false;
    }
    CVPixelBufferRelease(output);
    state.samples[received++].prediction_ms = status.last_prediction_ms;
    return true;
  };
  for (int i = 0; i < kWarmup; ++i) {
    if (bt_aji_macos_pipeline_submit(pipeline, frames[i % 3]) || !receive())
      return false;
  }

  mach_timebase_info_data_t timebase;
  mach_timebase_info(&timebase);
  const double ns = double(timebase.numer) / timebase.denom;
  const uint64_t start = mach_absolute_time() + uint64_t(20e6 / ns);
  auto tick = dispatch_semaphore_create(0);
  auto timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0,
      DISPATCH_TIMER_STRICT, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0));
  __weak dispatch_source_t weakTimer = timer;
  dispatch_source_set_event_handler(timer, ^{
    dispatch_source_t source = weakTimer;
    if (!source) return;
    // Preserve coalesced expirations. Late input must remain in the statistics.
    auto ticks = dispatch_source_get_data(source);
    for (unsigned long n = 0; n < ticks; ++n) dispatch_semaphore_signal(tick);
  });
  dispatch_source_set_timer(timer, start, (NSEC_PER_SEC + kFPS / 2) / kFPS, 0);
  dispatch_activate(timer);
  for (int i = 0; i < count; ++i) {
    auto& row = state.samples[i + kWarmup];
    row.target = start + uint64_t(i * 1e9 / (kFPS * ns));
    dispatch_semaphore_wait(tick, DISPATCH_TIME_FOREVER);
    while (mach_absolute_time() < row.target) mach_wait_until(row.target);
    row.wake = mach_absolute_time();
    if (i + kWarmup - received == 2 && !receive()) {
      dispatch_source_cancel(timer);
      return false;
    }
    row.submitted = mach_absolute_time();
    if (bt_aji_macos_pipeline_submit(pipeline, frames[i % 3])) {
      dispatch_source_cancel(timer);
      return false;
    }
  }
  dispatch_source_cancel(timer);
  while (received < count + kWarmup)
    if (!receive()) return false;

  std::puts("frame,wake_ms,submit_ms,prediction_ms,delivery_ms");
  std::vector<double> latency;
  double debt = 0, peak = 0;
  int late = 0;
  for (int i = 0; i < count; ++i) {
    const auto& row = state.samples[i + kWarmup];
    auto ms = [&](uint64_t t) { return (t - row.target) * ns / 1e6; };
    latency.push_back(ms(row.finished));
    late += latency.back() > 2000.0 / kFPS;
    debt = std::max(0.0, debt + row.prediction_ms - 1000.0 / kFPS);
    peak = std::max(peak, debt);
    std::printf("%d,%.4f,%.4f,%.4f,%.4f\n", i + 1, ms(row.wake),
                ms(row.submitted), row.prediction_ms, latency.back());
  }
  std::sort(latency.begin(), latency.end());
  std::fprintf(stderr, "frames=%d late=%d p95_ms=%.3f max_ms=%.3f peak_debt_ms=%.3f\n",
               count, late, latency[(count * 95 - 1) / 100], latency.back(), peak);
  return true;
}

}  // namespace

int main(int argc, char** argv) {
  @autoreleasepool {
    if (argc != 4) {
      std::fprintf(stderr, "Usage: bt_aji_paced MODELS CACHE FRAME_COUNT\n");
      return 2;
    }
    char* end = nullptr;
    long count = std::strtol(argv[3], &end, 10);
    if (*end || count < 1 || count > 1000000) return 2;
    NSString* models = [NSString stringWithUTF8String:argv[1]];
    NSData* manifest = [NSData dataWithContentsOfFile:
        [models stringByAppendingPathComponent:@"manifest.json"]];
    if (!manifest.length || manifest.length > UINT32_MAX) return 2;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(manifest.bytes, static_cast<CC_LONG>(manifest.length), digest);
    char hash[65] = {};
    for (int i = 0; i < 32; ++i) std::snprintf(hash + i * 2, 3, "%02x", digest[i]);
    NSString* path = [models stringByAppendingPathComponent:@"performance-1920x1080.mlpackage"];
    bt_aji_macos_config config = {sizeof(config), BT_AJI_MACOS_ABI_VERSION,
        path.fileSystemRepresentation, argv[2], hash, "input", "output", 1920, 1080, 6, 0};
    Completions state;
    state.samples.resize(count + kWarmup);
    bt_aji_macos_pipeline* pipeline = nullptr;
    uint64_t token = 0;
    int code = bt_aji_macos_prepare(&config, &token);
    if (!code)
      code = bt_aji_macos_pipeline_create(&config, token, Completed, &state, &pipeline);
    if (code) {
      char error[512] = {};
      bt_aji_macos_last_error(error, sizeof(error));
      std::fprintf(stderr, "Initialization failed (%d) %s\n", code, error);
    }
    if (token) bt_aji_macos_release_prepared(token);
    if (code) return 1;
    CVPixelBufferRef frames[] = {MakeNV12Pattern(0), MakeNV12Pattern(1), MakeNV12Pattern(2)};
    bool ok = frames[0] && frames[1] && frames[2] &&
              Measure(pipeline, state, frames, static_cast<int>(count));
    bt_aji_macos_pipeline_close(pipeline);
    for (auto frame : frames)
      if (frame) CVPixelBufferRelease(frame);
    return ok ? 0 : 1;
  }
}
