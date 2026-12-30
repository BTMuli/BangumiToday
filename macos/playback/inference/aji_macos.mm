// Copyright (c) BangumiToday contributors. Licensed under the project MIT license.
#include "aji_macos.h"
#include "frame_shaders.h"

#import <CommonCrypto/CommonDigest.h>
#import <CoreML/CoreML.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <exception>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <sys/file.h>
#include <fcntl.h>
#include <unistd.h>

namespace {

thread_local char g_error[512] = {};

template <typename T>
class CFHandle {
 public:
  CFHandle() = default;
  explicit CFHandle(T value) : value_(value) {}
  ~CFHandle() { reset(); }
  CFHandle(const CFHandle&) = delete;
  CFHandle& operator=(const CFHandle&) = delete;
  T get() const { return value_; }
  void reset(T value = nullptr) {
    if (value_) CFRelease(value_);
    value_ = value;
  }
  T* put() {
    reset();
    return &value_;
  }
  T release() {
    T result = value_;
    value_ = nullptr;
    return result;
  }

 private:
  T value_ = nullptr;
};

class FileLock {
 public:
  explicit FileLock(NSString* path) {
    fd_ = open(path.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd_ >= 0 && flock(fd_, LOCK_EX) != 0) {
      close(fd_);
      fd_ = -1;
    }
  }
  ~FileLock() {
    if (fd_ >= 0) {
      flock(fd_, LOCK_UN);
      close(fd_);
    }
  }
  bool valid() const { return fd_ >= 0; }

 private:
  int fd_ = -1;
};

struct FrameParams {
  uint32_t width;
  uint32_t height;
  uint32_t ten_bit;
  uint32_t phase_pitch = 0;
  float chroma_x = 0;
  float chroma_y = 0.5f;
};
static_assert(sizeof(FrameParams) == 24);

NSString* ErrorText(NSError* error, NSString* fallback) {
  return error.localizedDescription ?: fallback;
}

void CopyText(char* target, size_t size, const char* source) {
  if (size) std::snprintf(target, size, "%s", source ?: "Unknown error");
}

void CopyError(NSString* error) {
  CopyText(g_error, sizeof(g_error), error.UTF8String);
}

bool ValidHash(const char* value) {
  if (!value || std::strlen(value) != 64) return false;
  for (size_t i = 0; i < 64; ++i) {
    if (!((value[i] >= '0' && value[i] <= '9') ||
          (value[i] >= 'a' && value[i] <= 'f'))) return false;
  }
  return true;
}

NSArray<NSNumber*>* Shape(uint32_t width, uint32_t height) {
  return @[@1, @3, @(height), @(width)];
}

bool ShapeMatches(NSArray<NSNumber*>* actual, NSArray<NSNumber*>* expected) {
  return [actual isEqualToArray:expected];
}

bool AttachmentEquals(CVPixelBufferRef frame, CFStringRef key,
                      CFStringRef value) {
  CFHandle<CFTypeRef> attachment(CVBufferCopyAttachment(frame, key, nullptr));
  return attachment.get() && CFEqual(attachment.get(), value);
}

NSString* PathHash(NSString* value) {
  NSData* data = [value dataUsingEncoding:NSUTF8StringEncoding];
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(data.bytes, static_cast<CC_LONG>(data.length), digest);
  char hex[33] = {};
  for (size_t i = 0; i < 16; ++i) std::snprintf(hex + i * 2, 3, "%02x", digest[i]);
  return [NSString stringWithUTF8String:hex];
}

NSURL* CompiledModelURL(const bt_aji_macos_config& config, NSString** failure) {
  NSString* path = [NSString stringWithUTF8String:config.model_path];
  if (!path || !path.isAbsolutePath) {
    *failure = @"Core ML model path must be absolute UTF-8";
    return nil;
  }
  NSURL* source = [NSURL fileURLWithPath:path];
  NSString* extension = path.pathExtension.lowercaseString;
  if ([extension isEqualToString:@"mlmodelc"]) return source;
  if (![extension isEqualToString:@"mlpackage"] &&
      ![extension isEqualToString:@"mlmodel"]) {
    *failure = @"Expected a compiled Core ML model or model package";
    return nil;
  }
  NSString* cache = config.cache_directory
      ? [NSString stringWithUTF8String:config.cache_directory] : nil;
  if (!cache || !cache.isAbsolutePath) {
    *failure = @"An absolute writable model cache directory is required";
    return nil;
  }
  NSString* identity = [NSString stringWithFormat:@"v1-%s-%@-%@-%ux%u",
      config.manifest_sha256, PathHash(path),
      PathHash(NSProcessInfo.processInfo.operatingSystemVersionString),
      config.input_width, config.input_height];
  NSURL* directory = [NSURL fileURLWithPath:cache isDirectory:YES];
  NSFileManager* files = NSFileManager.defaultManager;
  NSError* error = nil;
  if (![files createDirectoryAtURL:directory withIntermediateDirectories:YES
                        attributes:@{NSFilePosixPermissions: @0700}
                             error:&error]) {
    *failure = ErrorText(error, @"Cannot create the Core ML cache");
    return nil;
  }
  FileLock lock([cache stringByAppendingPathComponent:
      [identity stringByAppendingString:@".lock"]]);
  if (!lock.valid()) {
    *failure = @"Cannot lock the compiled model cache";
    return nil;
  }
  NSURL* destination = [directory URLByAppendingPathComponent:
      [identity stringByAppendingString:@".mlmodelc"] isDirectory:YES];
  if ([files fileExistsAtPath:destination.path]) return destination;
  NSURL* compiled = [MLModel compileModelAtURL:source error:&error];
  if (!compiled) {
    *failure = ErrorText(error, @"Core ML model compilation failed");
    return nil;
  }
  NSURL* staging = [directory URLByAppendingPathComponent:
      [NSString stringWithFormat:@"%@-%@.partial", identity, NSUUID.UUID.UUIDString]
      isDirectory:YES];
  bool copied = [files copyItemAtURL:compiled toURL:staging error:&error];
  if (copied) copied = [files moveItemAtURL:staging toURL:destination error:&error];
  [files removeItemAtURL:compiled error:nil];
  if (!copied) {
    [files removeItemAtURL:staging error:nil];
    *failure = ErrorText(error, @"Cannot publish the compiled Core ML cache");
    return nil;
  }
  return destination;
}

double ElapsedMs(std::chrono::steady_clock::time_point begin) {
  return std::chrono::duration<double, std::milli>(
      std::chrono::steady_clock::now() - begin).count();
}

struct PreparedModel {
  std::mutex mutex;
  MLModel* model;
  std::string path, manifest, input_name, output_name;
  uint32_t width = 0, height = 0;

  bool Matches(const bt_aji_macos_config& config) const {
    return path == config.model_path && manifest == config.manifest_sha256 &&
        input_name == (config.input_name ?: "input") &&
        output_name == (config.output_name ?: "output") &&
        width == config.input_width && height == config.input_height;
  }
};

std::mutex g_prepared_mutex;
struct PreparationSlot {
  std::mutex mutex;
  std::shared_ptr<PreparedModel> model;
};
std::unordered_map<uint64_t, std::shared_ptr<PreparationSlot>> g_prepared;
uint64_t g_next_prepared_id = 0;

int ValidateConfig(const bt_aji_macos_config* config) {
  if (!config || config->struct_size != sizeof(*config) ||
      config->abi_version != BT_AJI_MACOS_ABI_VERSION ||
      !config->model_path || !ValidHash(config->manifest_sha256) ||
      config->reserved != 0 || config->output_pool_limit > 12 ||
      !((config->input_width == 1280 && config->input_height == 720) ||
        (config->input_width == 1920 && config->input_height == 1080))) {
    CopyError(@"Invalid AnimeJaNai macOS ABI configuration or input size");
    return BT_AJI_MACOS_INVALID_ARGUMENT;
  }
  if (![NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:
          (NSOperatingSystemVersion){15, 0, 0}]) {
    CopyError(@"The pinned AnimeJaNai Core ML models require macOS 15 or later");
    return BT_AJI_MACOS_UNSUPPORTED;
  }
  return BT_AJI_MACOS_OK;
}

}  // namespace

struct bt_aji_macos_context {
  std::mutex mutex;
  bt_aji_macos_status status = {};
  uint32_t width = 0;
  uint32_t height = 0;
  uint32_t pool_limit = 6;
  uint64_t slot_bytes = 0;
  struct OutputPool {
    OSType format = 0;
    CFHandle<CVPixelBufferPoolRef> pixel_buffers;
  };
  std::shared_ptr<OutputPool> pool;
  id<MTLDevice> device;
  id<MTLCommandQueue> queue;
  id<MTLComputePipelineState> input_pipeline;
  id<MTLComputePipelineState> output_pipeline;
  id<MTLComputePipelineState> staging_output_pipeline;
  // NCHW [1,3,H,W] occupies three vertical bands in an R16Float W x (3*H)
  // IOSurface. Handles own the original +1 references; MLMultiArray retains
  // its backing separately. Tensor storage is never locked or accessed by CPU.
  CFHandle<CVPixelBufferRef> input_tensor;
  CFHandle<CVPixelBufferRef> output_tensor;
  CFHandle<CVMetalTextureRef> input_tensor_texture;
  CFHandle<CVMetalTextureRef> output_tensor_texture;
  // A 48-plane output exceeds the Metal texture height limit. Access its
  // IOSurface through a shared buffer, retaining the pixel buffer above.
  bool crd4 = false;
  uint32_t output_cols = 0, output_rows = 0, output_channels = 0;
  id<MTLBuffer> phase_buffer;
  // Used if the model or Metal declines the shared backing.
  id<MTLBuffer> output_buffer;
  MLMultiArray* input_array;
  MLMultiArray* output_array;
  MLDictionaryFeatureProvider* features;
  MLPredictionOptions* prediction_options;
  std::shared_ptr<PreparedModel> prepared;
  NSString* input_name;
  NSString* output_name;
  CFHandle<CVMetalTextureCacheRef> texture_cache;


  int Fail(int result, NSString* message) {
    status.last_result = result;
    CopyError(message);
    CopyText(status.error, sizeof(status.error), g_error);
    return result;
  }

  int Initialize(const bt_aji_macos_config& config,
                 std::shared_ptr<PreparedModel> reuse = nullptr,
                 bool fast_prediction = false,
                 const bt_aji_macos_context* sibling = nullptr) {
    status.struct_size = sizeof(status);
    width = config.input_width;
    height = config.input_height;
    pool_limit = config.output_pool_limit ?: 6;
    status.input_width = width;
    status.input_height = height;
    status.output_width = width * 2;
    status.output_height = height * 2;
    input_name = [NSString stringWithUTF8String:config.input_name ?: "input"];
    output_name = [NSString stringWithUTF8String:config.output_name ?: "output"];
    if (!input_name.length || !output_name.length)
      return Fail(BT_AJI_MACOS_INVALID_ARGUMENT, @"Invalid model feature names");
    pool = sibling ? sibling->pool : std::make_shared<OutputPool>();
    device = sibling ? sibling->device : MTLCreateSystemDefaultDevice();
    if (!device || !device.hasUnifiedMemory)
      return Fail(BT_AJI_MACOS_UNSUPPORTED,
                  @"An Apple Silicon unified-memory Metal device is required");
    CopyText(status.gpu_name, sizeof(status.gpu_name), device.name.UTF8String);
    NSError* error = nil;
    prepared = std::move(reuse);
    if (!prepared) {
      NSString* failure = nil;
      NSURL* url = CompiledModelURL(config, &failure);
      if (!url) return Fail(BT_AJI_MACOS_MODEL_ERROR, failure);
      MLModelConfiguration* model_config = [MLModelConfiguration new];
      model_config.computeUnits = MLComputeUnitsAll;
      model_config.preferredMetalDevice = device;
      // Keep the verified numerical precision and device selection.
      model_config.allowLowPrecisionAccumulationOnGPU = NO;
      if (fast_prediction) {
        model_config.optimizationHints.specializationStrategy =
            MLSpecializationStrategyFastPrediction;
        model_config.optimizationHints.reshapeFrequency =
            MLReshapeFrequencyHintInfrequent;
      }
      model_config.modelDisplayName = @"BangumiToday AnimeJaNai";
      prepared = std::make_shared<PreparedModel>();
      prepared->model = [MLModel modelWithContentsOfURL:url
          configuration:model_config error:&error];
      if (!prepared->model)
        return Fail(BT_AJI_MACOS_MODEL_ERROR,
                    ErrorText(error, @"Cannot load the Core ML model"));
      prepared->path = config.model_path;
      prepared->manifest = config.manifest_sha256;
      prepared->input_name = input_name.UTF8String;
      prepared->output_name = output_name.UTF8String;
      prepared->width = width;
      prepared->height = height;
    }
    // MLModel is used on one thread at a time, including description access.
    MLModelDescription* description;
    {
      std::lock_guard<std::mutex> model_lock(prepared->mutex);
      description = prepared->model.modelDescription;
    }
    MLFeatureDescription* input = description.inputDescriptionsByName[input_name];
    MLFeatureDescription* output = description.outputDescriptionsByName[output_name];
    NSArray<NSNumber*>* phases = @[@1, @48, @(height / 2), @(width / 2)];
    crd4 = ShapeMatches(output.multiArrayConstraint.shape, phases);
    output_cols = crd4 ? width / 2 : width * 2;
    output_rows = crd4 ? height / 2 : height * 2;
    output_channels = crd4 ? 48 : 3;
    NSArray<NSNumber*>* output_shape = crd4 ? phases : Shape(output_cols, output_rows);
    if (description.inputDescriptionsByName.count != 1 ||
        description.outputDescriptionsByName.count != 1 ||
        input.type != MLFeatureTypeMultiArray ||
        output.type != MLFeatureTypeMultiArray ||
        input.multiArrayConstraint.dataType != MLMultiArrayDataTypeFloat16 ||
        output.multiArrayConstraint.dataType != MLMultiArrayDataTypeFloat16 ||
        !ShapeMatches(input.multiArrayConstraint.shape, Shape(width, height)) ||
        !ShapeMatches(output.multiArrayConstraint.shape, output_shape))
      return Fail(BT_AJI_MACOS_MODEL_ERROR,
                  @"Model must have exact FP16 NCHW input and fixed 2x output");
    if (sibling) {
      queue = sibling->queue;
      input_pipeline = sibling->input_pipeline;
      output_pipeline = sibling->output_pipeline;
      staging_output_pipeline = sibling->staging_output_pipeline;
    } else {
      queue = [device newCommandQueue];
      if (!queue) return Fail(BT_AJI_MACOS_GPU_ERROR, @"Cannot create Metal queue");
      MTLCompileOptions* options = [MTLCompileOptions new];
      options.languageVersion = MTLLanguageVersion2_4;
      id<MTLLibrary> library = [device newLibraryWithSource:
          [NSString stringWithUTF8String:kBtAjiFrameShaders]
                                                  options:options error:&error];
      if (!library)
        return Fail(BT_AJI_MACOS_GPU_ERROR,
                    ErrorText(error, @"Cannot compile Metal frame converters"));
      input_pipeline = [device newComputePipelineStateWithFunction:
          [library newFunctionWithName:@"bt_yuv_to_rgb"] error:&error];
      NSString* kernel = crd4 ? @"bt_crd4_to_yuv" : @"bt_rgb_to_yuv";
      output_pipeline = [device newComputePipelineStateWithFunction:
          [library newFunctionWithName:kernel] error:&error];
      staging_output_pipeline = [device newComputePipelineStateWithFunction:
          [library newFunctionWithName:@"bt_rgb_to_yuv_staging"] error:&error];
      if (!input_pipeline || !output_pipeline || !staging_output_pipeline)
        return Fail(BT_AJI_MACOS_GPU_ERROR,
                    ErrorText(error, @"Cannot create Metal conversion pipelines"));
    }
    if (CVMetalTextureCacheCreate(kCFAllocatorDefault, nullptr, device, nullptr,
                                 texture_cache.put()) != kCVReturnSuccess)
      return Fail(BT_AJI_MACOS_GPU_ERROR, @"Cannot create Core Video Metal cache");
    const size_t input_bytes = static_cast<size_t>(width) * height * 3 * 2;
    const size_t output_bytes = input_bytes * 4;
    // Reserve room for a possible shared output fallback and P010 output pool,
    // even when Core ML writes directly to the output tensor IOSurface.
    const uint64_t pool_bytes =
        static_cast<uint64_t>(width) * height * 4 * 3 * pool_limit;
    const uint64_t budget = input_bytes + output_bytes * 2 + pool_bytes;
    if (budget + (sibling ? sibling->slot_bytes : 0) > device.recommendedMaxWorkingSetSize / 2)
      return Fail(BT_AJI_MACOS_RESOURCE_LIMIT, @"Frame buffers exceed Metal budget");
    int tensor_result = MakeTensor(width, height, true, &input_tensor,
                                   &input_tensor_texture);
    if (tensor_result != BT_AJI_MACOS_OK) return tensor_result;
    tensor_result = MakeTensor(output_cols, output_rows, false, &output_tensor,
                               crd4 ? nullptr : &output_tensor_texture);
    if (tensor_result != BT_AJI_MACOS_OK) return tensor_result;
    slot_bytes =
        static_cast<uint64_t>(CVPixelBufferGetDataSize(input_tensor.get())) +
        CVPixelBufferGetDataSize(output_tensor.get()) + output_bytes;
    const uint64_t actual_budget = slot_bytes + pool_bytes + (sibling ? sibling->slot_bytes : 0);
    if (actual_budget > device.recommendedMaxWorkingSetSize / 2)
      return Fail(BT_AJI_MACOS_RESOURCE_LIMIT, @"Padded tensor storage exceeds Metal budget");
    if (crd4) {
      IOSurfaceRef surface = CVPixelBufferGetIOSurface(output_tensor.get());
      void* base = IOSurfaceGetBaseAddress(surface);
      size_t length = IOSurfaceGetAllocSize(surface);
      size_t page = getpagesize();
      if (base && reinterpret_cast<uintptr_t>(base) % page == 0 &&
          length % page == 0 && length >= CVPixelBufferGetDataSize(output_tensor.get())) {
        phase_buffer = [device newBufferWithBytesNoCopy:base length:length
                             options:MTLResourceStorageModeShared deallocator:nil];
      }
    }
    input_array = [[MLMultiArray alloc] initWithPixelBuffer:input_tensor.get()
                                                   shape:Shape(width, height)];
    output_array = [[MLMultiArray alloc] initWithPixelBuffer:output_tensor.get()
                                                    shape:output_shape];
    if (!input_array || !output_array ||
        input_array.dataType != MLMultiArrayDataTypeFloat16 ||
        output_array.dataType != MLMultiArrayDataTypeFloat16 ||
        !ShapeMatches(input_array.shape, Shape(width, height)) ||
        !ShapeMatches(output_array.shape, output_shape) ||
        !ShapeMatches(input_array.strides, TensorStrides(input_tensor.get(), height)) ||
        !ShapeMatches(output_array.strides,
                      TensorStrides(output_tensor.get(), output_rows, output_channels)))
      return Fail(BT_AJI_MACOS_MODEL_ERROR, @"Invalid IOSurface FP16 tensor layout");
    features = [[MLDictionaryFeatureProvider alloc]
        initWithDictionary:@{input_name: [MLFeatureValue featureValueWithMultiArray:input_array]}
                     error:&error];
    if (!features)
      return Fail(BT_AJI_MACOS_MODEL_ERROR,
                  ErrorText(error, @"Cannot create model feature provider"));
    prediction_options = [MLPredictionOptions new];
    prediction_options.outputBackings = @{output_name: output_array};
    return BT_AJI_MACOS_OK;
  }

  int Validate(CVPixelBufferRef frame, FrameParams* params) {
    OSType format = CVPixelBufferGetPixelFormatType(frame);
    if ((format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
         format != kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) ||
        CVPixelBufferGetWidth(frame) != width ||
        CVPixelBufferGetHeight(frame) != height ||
        CVPixelBufferGetPlaneCount(frame) != 2 ||
        CVPixelBufferGetWidthOfPlane(frame, 0) != width ||
        CVPixelBufferGetHeightOfPlane(frame, 0) != height ||
        CVPixelBufferGetWidthOfPlane(frame, 1) != width / 2 ||
        CVPixelBufferGetHeightOfPlane(frame, 1) != height / 2)
      return Fail(BT_AJI_MACOS_UNSUPPORTED,
                  @"Expected configured video-range NV12/P010 decoder dimensions");
    if (!CVPixelBufferGetIOSurface(frame))
      return Fail(BT_AJI_MACOS_UNSUPPORTED, @"Input frame is not IOSurface-backed");
    if (!AttachmentEquals(frame, kCVImageBufferYCbCrMatrixKey,
                           kCVImageBufferYCbCrMatrix_ITU_R_709_2) ||
        !AttachmentEquals(frame, kCVImageBufferColorPrimariesKey,
                           kCVImageBufferColorPrimaries_ITU_R_709_2) ||
        !AttachmentEquals(frame, kCVImageBufferTransferFunctionKey,
                           kCVImageBufferTransferFunction_ITU_R_709_2))
      return Fail(BT_AJI_MACOS_UNSUPPORTED,
                  @"Input color attachments must confirm BT.709 SDR");
    CFHandle<CFTypeRef> fields(CVBufferCopyAttachment(
        frame, kCVImageBufferFieldCountKey, nullptr));
    if (fields.get() && (!CFEqual(fields.get(), (__bridge CFTypeRef)@1)))
      return Fail(BT_AJI_MACOS_UNSUPPORTED, @"Interlaced frames are unsupported");
    params->width = width;
    params->height = height;
    params->ten_bit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    CFHandle<CFTypeRef> chroma_attachment(CVBufferCopyAttachment(frame,
        kCVImageBufferChromaLocationTopFieldKey, nullptr));
    CFTypeRef chroma = chroma_attachment.get();
    if (!chroma || CFEqual(chroma, kCVImageBufferChromaLocation_Left)) {
      params->chroma_x = 0;
      params->chroma_y = 0.5f;
    } else if (CFEqual(chroma, kCVImageBufferChromaLocation_Center)) {
      params->chroma_x = params->chroma_y = 0.5f;
    } else if (CFEqual(chroma, kCVImageBufferChromaLocation_TopLeft)) {
      params->chroma_x = params->chroma_y = 0;
    } else if (CFEqual(chroma, kCVImageBufferChromaLocation_Top)) {
      params->chroma_x = 0.5f;
      params->chroma_y = 0;
    } else {
      return Fail(BT_AJI_MACOS_UNSUPPORTED, @"Unsupported chroma sample location");
    }
    return BT_AJI_MACOS_OK;
  }

  int Plane(CVPixelBufferRef frame, int index, bool write,
            CFHandle<CVMetalTextureRef>* texture) {
    bool ten = CVPixelBufferGetPixelFormatType(frame) ==
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    MTLPixelFormat format = index ? (ten ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm)
                                 : (ten ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm);
    NSDictionary* attributes = @{(__bridge NSString*)kCVMetalTextureUsage:
        @(write ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead)};
    CVReturn result = CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault, texture_cache.get(), frame,
        (__bridge CFDictionaryRef)attributes, format,
        CVPixelBufferGetWidthOfPlane(frame, index),
        CVPixelBufferGetHeightOfPlane(frame, index), index, texture->put());
    if (result != kCVReturnSuccess || !CVMetalTextureGetTexture(texture->get()))
      return Fail(BT_AJI_MACOS_GPU_ERROR, @"Cannot map a CVPixelBuffer Metal plane");
    return BT_AJI_MACOS_OK;
  }

  static NSArray<NSNumber*>* TensorStrides(CVPixelBufferRef pixel, uint32_t h,
                                          uint32_t channels = 3) {
    // CVPixelBuffer row bytes can include padding. CoreVideo's texture view
    // hides that pitch, while MLMultiArray must describe the same storage.
    const uint64_t row = CVPixelBufferGetBytesPerRow(pixel) / sizeof(uint16_t);
    return @[@(channels * row * h), @(row * h), @(row), @1];
  }

  int MakeTensor(uint32_t w, uint32_t h, bool write,
                 CFHandle<CVPixelBufferRef>* pixel,
                 CFHandle<CVMetalTextureRef>* texture) {
    NSDictionary* attributes = @{
      (__bridge NSString*)kCVPixelBufferMetalCompatibilityKey: @YES,
      (__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    const size_t rows = h * (write ? 3 : output_channels);
    CVReturn result = CVPixelBufferCreate(kCFAllocatorDefault, w, rows,
        kCVPixelFormatType_OneComponent16Half,
        (__bridge CFDictionaryRef)attributes, pixel->put());
    if (result != kCVReturnSuccess || !pixel->get() ||
        !CVPixelBufferGetIOSurface(pixel->get()) ||
        CVPixelBufferIsPlanar(pixel->get()) ||
        CVPixelBufferGetWidth(pixel->get()) != w ||
        CVPixelBufferGetHeight(pixel->get()) != rows ||
        CVPixelBufferGetBytesPerRow(pixel->get()) < static_cast<size_t>(w) * 2 ||
        CVPixelBufferGetBytesPerRow(pixel->get()) % sizeof(uint16_t) ||
        CVPixelBufferGetDataSize(pixel->get()) <
            CVPixelBufferGetBytesPerRow(pixel->get()) * rows)
      return Fail(BT_AJI_MACOS_RESOURCE_LIMIT, @"Cannot allocate FP16 tensor IOSurface");
    if (!texture) return BT_AJI_MACOS_OK;
    NSDictionary* usage = @{(__bridge NSString*)kCVMetalTextureUsage:
        @(write ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead)};
    result = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
        texture_cache.get(), pixel->get(), (__bridge CFDictionaryRef)usage,
        MTLPixelFormatR16Float, w, rows, 0, texture->put());
    if (result != kCVReturnSuccess || !texture->get() ||
        !CVMetalTextureGetTexture(texture->get()))
      return Fail(BT_AJI_MACOS_GPU_ERROR, @"Cannot map FP16 tensor IOSurface");
    return BT_AJI_MACOS_OK;
  }

  int RunConversion(CVPixelBufferRef frame, const FrameParams& params, bool input) {
    CFHandle<CVMetalTextureRef> y;
    CFHandle<CVMetalTextureRef> uv;
    int code = Plane(frame, 0, !input, &y);
    if (code != BT_AJI_MACOS_OK) return code;
    code = Plane(frame, 1, !input, &uv);
    if (code != BT_AJI_MACOS_OK) return code;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    if (!commands || !encoder)
      return Fail(BT_AJI_MACOS_GPU_ERROR, @"Cannot encode Metal frame conversion");
    const bool phases = !input && crd4;
    const bool staging = !input && !phases && !status.output_backing_used;
    FrameParams args = params;
    [encoder setComputePipelineState:input ? input_pipeline :
        (staging ? staging_output_pipeline : output_pipeline)];
    [encoder setTexture:CVMetalTextureGetTexture(y.get()) atIndex:0];
    [encoder setTexture:CVMetalTextureGetTexture(uv.get()) atIndex:1];
    if (phases) {
      bool direct = status.output_backing_used && phase_buffer;
      args.phase_pitch = direct ? CVPixelBufferGetBytesPerRow(output_tensor.get()) / 2
                                : output_cols;
      [encoder setBuffer:(direct ? phase_buffer : output_buffer) offset:0 atIndex:0];
    } else if (staging) {
      [encoder setBuffer:output_buffer offset:0 atIndex:0];
    } else {
      CVMetalTextureRef tensor = input ? input_tensor_texture.get()
                                       : output_tensor_texture.get();
      [encoder setTexture:CVMetalTextureGetTexture(tensor) atIndex:2];
    }
    [encoder setBytes:&args length:sizeof(args) atIndex:1];
    [encoder dispatchThreads:(phases ? MTLSizeMake(output_cols, output_rows, 1)
                                     : MTLSizeMake(width, height, 1))
       threadsPerThreadgroup:(phases ? MTLSizeMake(32, 2, 1) : MTLSizeMake(8, 8, 1))];
    [encoder endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.status != MTLCommandBufferStatusCompleted)
      return Fail(BT_AJI_MACOS_GPU_ERROR,
                  ErrorText(commands.error, @"Metal conversion did not complete"));
    double elapsed = std::max(0.0, commands.GPUEndTime - commands.GPUStartTime) * 1000.0;
    if (input) status.last_input_gpu_ms = elapsed;
    else status.last_output_gpu_ms = elapsed;
    return BT_AJI_MACOS_OK;
  }

  int MakeOutput(OSType format, CFHandle<CVPixelBufferRef>* frame) {
    // Both slots use this pool only on the serial Metal queue.
    auto& output_pool = pool->pixel_buffers;
    if (!output_pool.get() || pool->format != format) {
      output_pool.reset();
      CVMetalTextureCacheFlush(texture_cache.get(), 0);
      NSDictionary* attributes = @{
        (__bridge NSString*)kCVPixelBufferWidthKey: @(width * 2),
        (__bridge NSString*)kCVPixelBufferHeightKey: @(height * 2),
        (__bridge NSString*)kCVPixelBufferPixelFormatTypeKey: @(format),
        (__bridge NSString*)kCVPixelBufferMetalCompatibilityKey: @YES,
        (__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey: @{},
      };
      CVReturn result = CVPixelBufferPoolCreate(kCFAllocatorDefault, nullptr,
          (__bridge CFDictionaryRef)attributes, output_pool.put());
      if (result != kCVReturnSuccess)
        return Fail(BT_AJI_MACOS_RESOURCE_LIMIT, @"Cannot create IOSurface output pool");
      pool->format = format;
    }
    NSDictionary* limits = @{(__bridge NSString*)kCVPixelBufferPoolAllocationThresholdKey:
        @(pool_limit)};
    CVReturn result = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
        kCFAllocatorDefault, output_pool.get(), (__bridge CFDictionaryRef)limits,
        frame->put());
    if (result != kCVReturnSuccess)
      return Fail(BT_AJI_MACOS_RESOURCE_LIMIT,
                  @"Output pool exhausted; release older video frames");
    CVBufferSetAttachment(frame->get(), kCVImageBufferYCbCrMatrixKey,
        kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(frame->get(), kCVImageBufferColorPrimariesKey,
        kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(frame->get(), kCVImageBufferTransferFunctionKey,
        kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(frame->get(), kCVImageBufferChromaLocationTopFieldKey,
        kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
    return BT_AJI_MACOS_OK;
  }

  int Predict() {
    std::lock_guard<std::mutex> model_lock(prepared->mutex);
    NSError* error = nil;
    auto begin = std::chrono::steady_clock::now();
    id<MLFeatureProvider> prediction = [prepared->model predictionFromFeatures:features
        options:prediction_options error:&error];
    status.last_prediction_ms = ElapsedMs(begin);
    MLMultiArray* result = [prediction featureValueForName:output_name].multiArrayValue;
    if (!prediction || !result)
      return Fail(BT_AJI_MACOS_MODEL_ERROR,
                  ErrorText(error, @"Core ML prediction did not produce an output"));
    if (result.dataType != MLMultiArrayDataTypeFloat16 ||
        !ShapeMatches(result.shape, output_array.shape))
      return Fail(BT_AJI_MACOS_MODEL_ERROR, @"Core ML returned an invalid output tensor");
    status.output_backing_used = result == output_array;
    if (status.output_backing_used && (!crd4 || phase_buffer)) return BT_AJI_MACOS_OK;
    // Core ML may ignore outputBackings. Copy using the actual element strides,
    // within the documented scoped pointer lifetime, before Metal consumes it.
    NSArray<NSNumber*>* strides = result.strides;
    if (strides.count != 4 || strides[1].longLongValue <= 0 ||
        strides[2].longLongValue <= 0 || strides[3].longLongValue <= 0)
      return Fail(BT_AJI_MACOS_MODEL_ERROR, @"Invalid model output strides");
    const uint64_t sc = strides[1].unsignedLongLongValue;
    const uint64_t sy = strides[2].unsignedLongLongValue;
    const uint64_t sx = strides[3].unsignedLongLongValue;
    const uint64_t ow = output_cols;
    const uint64_t oh = output_rows;
    const uint64_t channels = output_channels;
    const size_t copy_bytes = static_cast<size_t>(ow) * oh * channels * sizeof(uint16_t);
    // Bound each stride before computing the final byte offset to avoid overflow.
    if (sc > copy_bytes || sy > copy_bytes || sx > copy_bytes)
      return Fail(BT_AJI_MACOS_MODEL_ERROR, @"Model output strides exceed the budget");
    const uint64_t needed = ((channels - 1) * sc + (oh - 1) * sy + (ow - 1) * sx + 1) * 2;
    if (!output_buffer) {
      output_buffer = [device newBufferWithLength:copy_bytes
                                         options:MTLResourceStorageModeShared];
      if (!output_buffer || output_buffer.length < copy_bytes || !output_buffer.contents)
        return Fail(BT_AJI_MACOS_RESOURCE_LIMIT, @"Cannot allocate fallback RGB buffer");
    }
    __block bool copied = false;
    [result getBytesWithHandler:^(const void* bytes, NSInteger size) {
      if (!bytes || size < 0 || static_cast<uint64_t>(size) < needed) return;
      auto source = static_cast<const uint16_t*>(bytes);
      auto target = static_cast<uint16_t*>(output_buffer.contents);
      for (uint64_t channel = 0; channel < channels; ++channel) {
        for (uint64_t y = 0; y < oh; ++y) {
          uint16_t* row = target + (channel * oh + y) * ow;
          const uint16_t* input = source + channel * sc + y * sy;
          if (sx == 1) std::memcpy(row, input, ow * 2);
          else for (uint64_t x = 0; x < ow; ++x) row[x] = input[x * sx];
        }
      }
      copied = true;
    }];
    if (!copied)
      return Fail(BT_AJI_MACOS_MODEL_ERROR, @"Model output storage is incomplete");
    status.output_copy_bytes += copy_bytes;
    return BT_AJI_MACOS_OK;
  }

  int Warmup() {
    // Only background preparation touches the tensor's CPU address. The real
    // frame path still uses Metal/IOSurface exclusively. A defined zero tensor
    // avoids warming prediction with uninitialized or non-finite FP16 values.
    if (CVPixelBufferLockBaseAddress(input_tensor.get(), 0) != kCVReturnSuccess)
      return Fail(BT_AJI_MACOS_RESOURCE_LIMIT, @"Cannot initialize warmup tensor");
    void* bytes = CVPixelBufferGetBaseAddress(input_tensor.get());
    if (bytes) std::memset(bytes, 0, CVPixelBufferGetDataSize(input_tensor.get()));
    CVPixelBufferUnlockBaseAddress(input_tensor.get(), 0);
    if (!bytes)
      return Fail(BT_AJI_MACOS_RESOURCE_LIMIT, @"Warmup tensor has no storage");
    return Predict();
  }

  int Process(CVPixelBufferRef input, CVPixelBufferRef* output) {
    FrameParams params = {};
    int code = Validate(input, &params);
    if (code != BT_AJI_MACOS_OK) return code;
    CFHandle<CVPixelBufferRef> retained_input(CVPixelBufferRetain(input));
    CFHandle<CVPixelBufferRef> result;
    // Check backpressure before doing expensive inference.
    code = MakeOutput(CVPixelBufferGetPixelFormatType(input), &result);
    if (code != BT_AJI_MACOS_OK) return code;
    code = RunConversion(input, params, true);
    if (code != BT_AJI_MACOS_OK) return code;
    code = Predict();
    if (code != BT_AJI_MACOS_OK) return code;
    code = RunConversion(result.get(), params, false);
    if (code != BT_AJI_MACOS_OK) return code;
    ++status.processed_frames;
    status.last_result = BT_AJI_MACOS_OK;
    status.error[0] = g_error[0] = 0;
    *output = result.release();
    return BT_AJI_MACOS_OK;
  }
};

namespace {

template <typename Operation>
int GuardModelOperation(Operation operation) {
  @autoreleasepool {
    @try {
      try {
        int result = operation();
        if (result == BT_AJI_MACOS_OK) g_error[0] = 0;
        return result;
      } catch (const std::exception& error) {
        CopyText(g_error, sizeof(g_error), error.what());
      } catch (...) {
        CopyError(@"Unexpected native exception while preparing inference context");
      }
    } @catch (NSException* exception) {
      CopyError(exception.reason ?: @"Core ML initialization exception");
    }
  }
  return BT_AJI_MACOS_INTERNAL_ERROR;
}

}  // namespace

// The owner alone changes the ring indices. Workers hand off each slot in
// order, including errors, so the wakeup never has to carry frame metadata.
struct bt_aji_macos_pipeline {
  using Clock = std::chrono::steady_clock;
  struct Slot {
    std::unique_ptr<bt_aji_macos_context> context;
    CFHandle<CVPixelBufferRef> input, output;
    FrameParams params = {};
    Clock::time_point submitted, predicted;
    double processing_ms = 0;
    int result = BT_AJI_MACOS_OK;
    std::atomic<bool> ready{false};

    template <typename Operation>
    void Run(Operation operation) {
      if (result != BT_AJI_MACOS_OK) return;
      result = GuardModelOperation(operation);
      if (result != BT_AJI_MACOS_OK) {
        context->status.last_result = result;
        CopyText(context->status.error, sizeof(context->status.error), g_error);
      }
    }
  } slots[2];

  dispatch_queue_t metal = dispatch_queue_create("bt.aji.metal", DISPATCH_QUEUE_SERIAL);
  dispatch_queue_t prediction = dispatch_queue_create("bt.aji.predict", DISPATCH_QUEUE_SERIAL);
  dispatch_group_t work = dispatch_group_create();
  void (*wakeup)(void*) = nullptr;
  void* opaque = nullptr;
  int head = 0, count = 0;
  uint64_t delivered = 0, copied = 0;
  Clock::time_point last_prediction{}, last_output{};

  void Enqueue(Slot* slot) {
    auto* c = slot->context.get();
    dispatch_group_async(work, metal, ^{
      slot->Run([&]() -> int {
        auto input = slot->input.get();
        int code = c->Validate(input, &slot->params);
        if (code != BT_AJI_MACOS_OK) return code;
        code = c->MakeOutput(CVPixelBufferGetPixelFormatType(input), &slot->output);
        if (code != BT_AJI_MACOS_OK) return code;
        return c->RunConversion(input, slot->params, true);
      });
      slot->input.reset();
      dispatch_group_async(work, prediction, ^{
        slot->Run([&] { return c->Predict(); });
        slot->predicted = Clock::now();
        dispatch_group_async(work, metal, ^{
          slot->Run([&] {
            return c->RunConversion(slot->output.get(), slot->params, false);
          });
          auto now = Clock::now();
          // A second frame queued before the previous prediction finished
          // samples pipeline throughput. Sparse inputs have no such interval.
          slot->processing_ms = slot->submitted <= last_prediction
              ? std::chrono::duration<double, std::milli>(now - last_output).count()
              : std::max(c->status.last_prediction_ms,
                         c->status.last_input_gpu_ms + c->status.last_output_gpu_ms);
          last_prediction = slot->predicted;
          last_output = now;
          slot->ready.store(true, std::memory_order_release);
          wakeup(opaque);
        });
      });
    });
  }
};

extern "C" {

int bt_aji_macos_create(const bt_aji_macos_config* config,
                        bt_aji_macos_context** context) {
  if (context) *context = nullptr;
  return GuardModelOperation([&]() -> int {
    if (!context) return BT_AJI_MACOS_INVALID_ARGUMENT;
    int code = ValidateConfig(config);
    if (code != BT_AJI_MACOS_OK) return code;
    auto created = std::make_unique<bt_aji_macos_context>();
    code = created->Initialize(*config);
    if (code != BT_AJI_MACOS_OK) return code;
    *context = created.release();
    return BT_AJI_MACOS_OK;
  });
}

int bt_aji_macos_prepare(const bt_aji_macos_config* config,
                         uint64_t* prepared_model) {
  if (prepared_model) *prepared_model = 0;
  return GuardModelOperation([&]() -> int {
    if (!prepared_model) return BT_AJI_MACOS_INVALID_ARGUMENT;
    int code = ValidateConfig(config);
    if (code != BT_AJI_MACOS_OK) return code;
    uint64_t id = 0;
    code = bt_aji_macos_reserve_prepared(&id);
    if (code != BT_AJI_MACOS_OK) return code;
    code = bt_aji_macos_prepare_reserved(config, id);
    if (code != BT_AJI_MACOS_OK) {
      // Preserve the thread-local preparation error across cleanup.
      char error[sizeof(g_error)];
      std::memcpy(error, g_error, sizeof(error));
      bt_aji_macos_release_prepared(id);
      std::memcpy(g_error, error, sizeof(error));
      return code;
    }
    *prepared_model = id;
    return BT_AJI_MACOS_OK;
  });
}

int bt_aji_macos_reserve_prepared(uint64_t* prepared_model) {
  if (prepared_model) *prepared_model = 0;
  return GuardModelOperation([&]() -> int {
    if (!prepared_model) return BT_AJI_MACOS_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(g_prepared_mutex);
    // Never wrap an ID into an existing or released handle.
    if (g_next_prepared_id == UINT64_MAX) {
      CopyError(@"Core ML prepared model IDs exhausted");
      return BT_AJI_MACOS_RESOURCE_LIMIT;
    }
    uint64_t id = ++g_next_prepared_id;
    g_prepared.emplace(id, std::make_shared<PreparationSlot>());
    *prepared_model = id;
    return BT_AJI_MACOS_OK;
  });
}

int bt_aji_macos_prepare_reserved(const bt_aji_macos_config* config,
                                  uint64_t prepared_model) {
  return GuardModelOperation([&]() -> int {
    int code = ValidateConfig(config);
    if (code != BT_AJI_MACOS_OK) return code;
    std::shared_ptr<PreparationSlot> slot;
    {
      std::lock_guard<std::mutex> lock(g_prepared_mutex);
      auto found = g_prepared.find(prepared_model);
      if (found != g_prepared.end()) slot = found->second;
    }
    if (!slot) {
      CopyError(@"Core ML model preparation was cancelled");
      return BT_AJI_MACOS_MODEL_ERROR;
    }
    // Only the worker holds the slot lock during specialization. Cancellation
    // erases the registry entry without waiting for this lock or Core ML.
    std::lock_guard<std::mutex> lock(slot->mutex);
    if (slot->model) {
      CopyError(@"Core ML model preparation was already completed");
      return BT_AJI_MACOS_INVALID_ARGUMENT;
    }
    auto warmup = std::make_unique<bt_aji_macos_context>();
    code = warmup->Initialize(*config, nullptr, true);
    if (code != BT_AJI_MACOS_OK) return code;
    code = warmup->Warmup();
    if (code != BT_AJI_MACOS_OK) return code;
    slot->model = warmup->prepared;
    return BT_AJI_MACOS_OK;
  });
}

int bt_aji_macos_create_prepared(const bt_aji_macos_config* config,
                                 uint64_t prepared_model,
                                 bt_aji_macos_context** context) {
  if (context) *context = nullptr;
  return GuardModelOperation([&]() -> int {
    if (!context) return BT_AJI_MACOS_INVALID_ARGUMENT;
    int code = ValidateConfig(config);
    if (code != BT_AJI_MACOS_OK) return code;
    std::shared_ptr<PreparationSlot> slot;
    {
      std::lock_guard<std::mutex> lock(g_prepared_mutex);
      auto found = g_prepared.find(prepared_model);
      if (found != g_prepared.end()) slot = found->second;
    }
    std::shared_ptr<PreparedModel> prepared;
    if (slot) {
      // Never wait for a pending preparation on the playback thread.
      std::unique_lock<std::mutex> lock(slot->mutex, std::try_to_lock);
      if (lock.owns_lock()) prepared = slot->model;
    }
    if (!prepared || !prepared->Matches(*config)) {
      CopyError(@"Prepared Core ML model is missing or does not match the frame contract");
      return BT_AJI_MACOS_MODEL_ERROR;
    }
    auto created = std::make_unique<bt_aji_macos_context>();
    code = created->Initialize(*config, std::move(prepared));
    if (code != BT_AJI_MACOS_OK) return code;
    *context = created.release();
    return BT_AJI_MACOS_OK;
  });
}

int bt_aji_macos_pipeline_create(const bt_aji_macos_config* config,
                                 uint64_t prepared_model, void (*wakeup)(void*),
                                 void* opaque, bt_aji_macos_pipeline** pipeline) {
  if (!pipeline || !wakeup) return BT_AJI_MACOS_INVALID_ARGUMENT;
  *pipeline = nullptr;
  return GuardModelOperation([&]() -> int {
    auto p = std::make_unique<bt_aji_macos_pipeline>();
    bt_aji_macos_context* first = nullptr;
    int code = bt_aji_macos_create_prepared(config, prepared_model, &first);
    if (code != BT_AJI_MACOS_OK) return code;
    p->slots[0].context.reset(first);
    auto second = std::make_unique<bt_aji_macos_context>();
    code = second->Initialize(*config, first->prepared, false, first);
    if (code != BT_AJI_MACOS_OK) return code;
    p->slots[1].context = std::move(second);
    p->wakeup = wakeup;
    p->opaque = opaque;
    *pipeline = p.release();
    return BT_AJI_MACOS_OK;
  });
}

int bt_aji_macos_pipeline_submit(bt_aji_macos_pipeline* p, CVPixelBufferRef input) {
  if (!p || !input) return BT_AJI_MACOS_INVALID_ARGUMENT;
  if (p->count == 2) return BT_AJI_MACOS_PENDING;
  auto& slot = p->slots[(p->head + p->count) % 2];
  slot.input.reset(CVPixelBufferRetain(input));
  slot.submitted = bt_aji_macos_pipeline::Clock::now();
  slot.result = BT_AJI_MACOS_OK;
  slot.context->status.output_copy_bytes = 0;
  slot.context->status.error[0] = 0;
  slot.context->status.last_result = BT_AJI_MACOS_OK;
  ++p->count;
  p->Enqueue(&slot);
  return BT_AJI_MACOS_OK;
}

int bt_aji_macos_pipeline_receive(bt_aji_macos_pipeline* p, CVPixelBufferRef* output,
                                  bt_aji_macos_status* status, double* processing_ms) {
  if (output) *output = nullptr;
  if (!p || !output || !status || status->struct_size != sizeof(*status) || !processing_ms)
    return BT_AJI_MACOS_INVALID_ARGUMENT;
  auto& slot = p->slots[p->head];
  if (!p->count || !slot.ready.load(std::memory_order_acquire))
    return BT_AJI_MACOS_PENDING;
  *status = slot.context->status;
  *processing_ms = slot.processing_ms;
  if (slot.result == BT_AJI_MACOS_OK) {
    *output = slot.output.release();
    ++p->delivered;
  } else {
    slot.output.reset();
  }
  p->copied += status->output_copy_bytes;
  status->output_copy_bytes = p->copied;
  status->processed_frames = p->delivered;
  slot.ready.store(false, std::memory_order_relaxed);
  --p->count;
  p->head ^= 1;
  return slot.result;
}

void bt_aji_macos_pipeline_reset(bt_aji_macos_pipeline* p) {
  if (!p) return;
  dispatch_group_wait(p->work, DISPATCH_TIME_FOREVER);
  for (auto& slot : p->slots) {
    slot.output.reset();
    slot.ready.store(false, std::memory_order_relaxed);
    bt_aji_macos_reset(slot.context.get());
  }
  p->head = p->count = 0;
  p->last_prediction = p->last_output = {};
}

void bt_aji_macos_pipeline_close(bt_aji_macos_pipeline* p) {
  if (!p) return;
  dispatch_group_wait(p->work, DISPATCH_TIME_FOREVER);
  GuardModelOperation([&] { delete p; return BT_AJI_MACOS_OK; });
}

void bt_aji_macos_release_prepared(uint64_t prepared_model) {
  GuardModelOperation([&]() -> int {
    std::shared_ptr<PreparationSlot> released;
    {
      std::lock_guard<std::mutex> lock(g_prepared_mutex);
      auto found = g_prepared.find(prepared_model);
      if (found != g_prepared.end()) {
        released = std::move(found->second);
        g_prepared.erase(found);
      }
    }
    // Model destruction can be expensive. Do not hold the registry lock here.
    return BT_AJI_MACOS_OK;
  });
}

int bt_aji_macos_process(bt_aji_macos_context* context, CVPixelBufferRef input,
                         CVPixelBufferRef* output) {
  if (output) *output = nullptr;
  if (!context || !input || !output) return BT_AJI_MACOS_INVALID_ARGUMENT;
  std::lock_guard<std::mutex> lock(context->mutex);
  @autoreleasepool {
    @try {
      try {
        return context->Process(input, output);
      } catch (const std::exception& error) {
        return context->Fail(BT_AJI_MACOS_INTERNAL_ERROR,
                              [NSString stringWithUTF8String:error.what()]);
      } catch (...) {
        return context->Fail(BT_AJI_MACOS_INTERNAL_ERROR, @"Unexpected native exception");
      }
    } @catch (NSException* exception) {
      return context->Fail(BT_AJI_MACOS_INTERNAL_ERROR,
                            exception.reason ?: @"Core ML prediction exception");
    }
  }
}

int bt_aji_macos_reset(bt_aji_macos_context* context) {
  if (!context) return BT_AJI_MACOS_INVALID_ARGUMENT;
  std::lock_guard<std::mutex> lock(context->mutex);
  @autoreleasepool {
    @try {
      CVMetalTextureCacheFlush(context->texture_cache.get(), 0);
      if (context->pool->pixel_buffers.get())
        CVPixelBufferPoolFlush(context->pool->pixel_buffers.get(), kCVPixelBufferPoolFlushExcessBuffers);
      context->status.last_result = BT_AJI_MACOS_OK;
      context->status.error[0] = 0;
      return BT_AJI_MACOS_OK;
    } @catch (NSException* exception) {
      return context->Fail(BT_AJI_MACOS_INTERNAL_ERROR, exception.reason);
    }
  }
}

int bt_aji_macos_get_status(bt_aji_macos_context* context,
                            bt_aji_macos_status* status) {
  if (!context || !status || status->struct_size != sizeof(*status))
    return BT_AJI_MACOS_INVALID_ARGUMENT;
  std::lock_guard<std::mutex> lock(context->mutex);
  *status = context->status;
  return BT_AJI_MACOS_OK;
}

void bt_aji_macos_close(bt_aji_macos_context* context) {
  @autoreleasepool {
    @try {
      try { delete context; } catch (...) {}
    } @catch (NSException* exception) {
      CopyError(exception.reason ?: @"Core ML close exception");
    }
  }
}

void bt_aji_macos_last_error(char* error, size_t capacity) {
  if (error) CopyText(error, capacity, g_error);
}

}  // extern "C"
