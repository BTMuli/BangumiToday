#pragma once

#include <d3d11.h>
#include <dxgi1_4.h>
#include <psapi.h>
#include <wrl/client.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <atomic>
#include <cstring>
#include <stdexcept>

#include "video_export_stats.h"

namespace bangumi::video_export {

// Query the device behind this EGL display, including on hybrid-GPU systems.
// Memory figures cover the entire player process, including paused playback.
struct Resources {
  Microsoft::WRL::ComPtr<IDXGIAdapter3> adapter;
  LUID luid{};
  std::atomic<bool> attached{false};
  bool have_vram = false;
  uint64_t local_peak = 0, working_set_peak = 0;
  Time next_sample{};
  uint64_t cpu_start = CpuTicks();

  static uint64_t CpuTicks() {
    FILETIME created{}, exited{}, kernel{}, user{};
    if (!GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user))
      return 0;
    const auto ticks = [](FILETIME t) {
      return (static_cast<uint64_t>(t.dwHighDateTime) << 32) | t.dwLowDateTime;
    };
    return ticks(kernel) + ticks(user);
  }

  void Attach() {
    const auto display = reinterpret_cast<PFNEGLQUERYDISPLAYATTRIBEXTPROC>(
        eglGetProcAddress("eglQueryDisplayAttribEXT"));
    const auto device = reinterpret_cast<PFNEGLQUERYDEVICEATTRIBEXTPROC>(
        eglGetProcAddress("eglQueryDeviceAttribEXT"));
    EGLAttrib egl_device = 0, d3d = 0;
    if (!display || !device ||
        !display(eglGetCurrentDisplay(), EGL_DEVICE_EXT, &egl_device) ||
        !device(reinterpret_cast<EGLDeviceEXT>(egl_device),
                EGL_D3D11_DEVICE_ANGLE, &d3d) || !d3d) return;
    Microsoft::WRL::ComPtr<IDXGIDevice> dxgi;
    Microsoft::WRL::ComPtr<IDXGIAdapter> gpu;
    DXGI_ADAPTER_DESC desc{};
    if (FAILED(reinterpret_cast<ID3D11Device*>(d3d)->QueryInterface(
            IID_PPV_ARGS(&dxgi))) ||
        FAILED(dxgi->GetAdapter(&gpu)) || FAILED(gpu->GetDesc(&desc))) return;
    luid = desc.AdapterLuid;
    gpu.As(&adapter);
    attached = true;  // Publish the immutable adapter to the encoder thread.
  }

  void Sample() {
    const auto now = Clock::now();
    if (now < next_sample) return;
    next_sample = now + std::chrono::milliseconds(500);
    PROCESS_MEMORY_COUNTERS memory{};
    if (K32GetProcessMemoryInfo(GetCurrentProcess(), &memory, sizeof(memory)))
      working_set_peak = (std::max<uint64_t>)(working_set_peak, memory.WorkingSetSize);
    DXGI_QUERY_VIDEO_MEMORY_INFO info{};
    if (attached && adapter && SUCCEEDED(adapter->QueryVideoMemoryInfo(
                       0, DXGI_MEMORY_SEGMENT_GROUP_LOCAL, &info))) {
      have_vram = true;
      local_peak = (std::max)(local_peak, info.CurrentUsage);
    }
  }

  void Write(std::ostream& out) const {
    const auto cpu = CpuTicks();
    if (cpu >= cpu_start && cpu_start)
      out << " processCpuMs=" << static_cast<double>(cpu - cpu_start) / 10000;
    if (working_set_peak) out << " processSampledPeakBytes=" << working_set_peak;
    if (attached)
      out << " renderLuid=" << static_cast<DWORD>(luid.HighPart) << ':' << luid.LowPart;
    if (have_vram) out << " processLocalGpuSampledPeakBytes=" << local_peak;
  }
};

// Sparse timestamp pairs avoid nesting elapsed-time queries with mpv's own
// queries. Skip unsupported, disjoint or still-pending samples, never wait.
class RenderTimestamps {
 public:
  RenderTimestamps() {
    const auto extensions = reinterpret_cast<const char*>(glGetString(GL_EXTENSIONS));
    if (!extensions || !std::strstr(extensions, "GL_EXT_disjoint_timer_query"))
      return;
    const auto bits = reinterpret_cast<PFNGLGETQUERYIVEXTPROC>(
        eglGetProcAddress("glGetQueryivEXT"));
    const auto generate = reinterpret_cast<PFNGLGENQUERIESEXTPROC>(
        eglGetProcAddress("glGenQueriesEXT"));
    remove_ = reinterpret_cast<PFNGLDELETEQUERIESEXTPROC>(
        eglGetProcAddress("glDeleteQueriesEXT"));
    stamp_ = reinterpret_cast<PFNGLQUERYCOUNTEREXTPROC>(
        eglGetProcAddress("glQueryCounterEXT"));
    available_ = reinterpret_cast<PFNGLGETQUERYOBJECTUIVEXTPROC>(
        eglGetProcAddress("glGetQueryObjectuivEXT"));
    result_ = reinterpret_cast<PFNGLGETQUERYOBJECTUI64VEXTPROC>(
        eglGetProcAddress("glGetQueryObjectui64vEXT"));
    if (!bits || !generate || !remove_ || !stamp_ || !available_ || !result_)
      return;
    GLint width = 0;
    bits(GL_TIMESTAMP_EXT, GL_QUERY_COUNTER_BITS_EXT, &width);
    if (glGetError() != GL_NO_ERROR || width <= 0) return;
    generate(2, ids_);
    enabled_ = glGetError() == GL_NO_ERROR && ids_[0] && ids_[1];
  }
  ~RenderTimestamps() {
    if (ids_[0]) remove_(2, ids_);
  }
  void Begin(Samples& samples) {
    if (!enabled_ || frame_++ % 30 != 0) return;
    Collect(samples);
    if (pending_ || !enabled_) return;
    stamp_(ids_[0], GL_TIMESTAMP_EXT);
    active_ = enabled_ = glGetError() == GL_NO_ERROR;
  }
  void End() {
    if (!active_) return;
    active_ = false;
    // Keep a render failure distinct from an optional timer failure.
    if (glGetError() != GL_NO_ERROR)
      throw std::runtime_error("GPU frame rendering failed");
    stamp_(ids_[1], GL_TIMESTAMP_EXT);
    pending_ = enabled_ = glGetError() == GL_NO_ERROR;
  }
  void Collect(Samples& samples) {
    if (!pending_) return;
    for (auto id : ids_) {
      GLuint ready = 0;
      available_(id, GL_QUERY_RESULT_AVAILABLE_EXT, &ready);
      if (glGetError() != GL_NO_ERROR) {
        pending_ = enabled_ = false;
        return;
      }
      if (!ready) return;
    }
    GLuint64 first = 0, last = 0;
    result_(ids_[0], GL_QUERY_RESULT_EXT, &first);
    result_(ids_[1], GL_QUERY_RESULT_EXT, &last);
    GLint disjoint = 0;
    glGetIntegerv(GL_GPU_DISJOINT_EXT, &disjoint);
    pending_ = false;
    enabled_ = glGetError() == GL_NO_ERROR;
    if (enabled_ && !disjoint && last > first)
      samples.Add(static_cast<double>(last - first) / 1e6);
  }

 private:
  GLuint ids_[2]{};
  PFNGLDELETEQUERIESEXTPROC remove_ = nullptr;
  PFNGLQUERYCOUNTEREXTPROC stamp_ = nullptr;
  PFNGLGETQUERYOBJECTUIVEXTPROC available_ = nullptr;
  PFNGLGETQUERYOBJECTUI64VEXTPROC result_ = nullptr;
  bool active_ = false, pending_ = false, enabled_ = false;
  uint64_t frame_ = 0;
};
}  // namespace bangumi::video_export
