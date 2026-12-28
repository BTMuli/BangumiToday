// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.

#ifndef ANGLE_SURFACE_MANAGER_H_
#define ANGLE_SURFACE_MANAGER_H_

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <EGL/eglplatform.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <Windows.h>
#include <d3d.h>
#include <d3d11.h>
#include <d3d11_4.h>
#include <wrl.h>

#include <cstdint>
#include <functional>
#include <stdexcept>

#include "gpu_copy_wait.h"
#include "graphics_device_lost.h"
#include "render_diagnostics.h"
#include "utils.h"


// |ANGLESurfaceManager| provides an abstraction around ANGLE to easily draw
// OpenGL ES 2.0 content & read as D3D 11 texture using shared |HANDLE|.
// * |Draw|: Takes callback where OpenGL ES 2.0 calls can be made for rendering.
// * |Read|: Copies the drawn content to an immutable shared D3D 11 snapshot,
//           waits for rendering/copy completion and updates |texture|/|handle|.

// A large part of implementation is inspired from Flutter.
// https://github.com/flutter/engine/blob/master/shell/platform/windows/angle_surface_manager.h

class ANGLESurfaceManager {
 public:
  const int32_t width() const { return width_; }
  const int32_t height() const { return height_; }
  const HANDLE handle() const { return handle_; }
  Microsoft::WRL::ComPtr<ID3D11Texture2D> texture() const {
    return d3d_11_texture_2D_;
  }

  ANGLESurfaceManager(int32_t width, int32_t height);

  ~ANGLESurfaceManager();

  void SetSize(int32_t width, int32_t height,
               PlaybackRenderSample* sample = nullptr);

  void Draw(std::function<void()> callback,
            PlaybackRenderSample* sample = nullptr);

  void Read(PlaybackRenderSample* sample = nullptr);

  const LUID* adapter_luid() const { return have_luid_ ? &luid_ : nullptr; }

  void MakeCurrent(bool value, PlaybackRenderSample* sample = nullptr);

  // Allocate the immutable snapshot for the next published frame. Returns false
  // when a prepared snapshot already exists. Callers use this after publishing
  // a frame so allocation spikes do not extend the frame's deadline, and after
  // a resize so the first frame already has its snapshot.
  bool PrepareSnapshot(PlaybackRenderSample* sample = nullptr);

 private:
  LUID luid_{};
  bool have_luid_ = false;
  void SwapBuffers();

  // Initialize the copy/query path once while the player is still opening
  // media. The snapshot is left allocated for the first real frame.
  void WarmUp();

  void WaitForCopy(PlaybackRenderSample* sample = nullptr,
                   PlaybackRenderStage stage = PlaybackRenderStage::prior_copy);

  void Create(PlaybackRenderSample* sample = nullptr);

  void CleanUp(bool release_context);

  bool CreateD3DTexture();

  bool CreateD3DDevice();

  bool CreateDeviceDisplay();

  bool CreateEGLDisplay();

  bool CreateAndBindEGLSurface();

  int32_t width_ = 1;
  int32_t height_ = 1;
  HANDLE internal_handle_ = nullptr;
  HANDLE handle_ = nullptr;

  // Preserve the GL/D3D handoff, including the first read after a resize.
  HANDLE mutex_ = nullptr;
  bool frame_available_ = false;
  // D3D 11
  ID3D11Device* d3d_11_device_ = nullptr;
  ID3D11DeviceContext* d3d_11_device_context_ = nullptr;
  // Only copies/query submission take this lock, never GL calls or CPU waits.
  Microsoft::WRL::ComPtr<ID3D11Multithread> shared_context_lock_;
  bool uses_angle_device_ = false;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> internal_d3d_11_texture_2D_;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> d3d_11_texture_2D_;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> prepared_snapshot_;
  HANDLE prepared_handle_ = nullptr;
  Microsoft::WRL::ComPtr<ID3D11Query> copy_completion_;
  bool copy_pending_ = false;
  PlaybackGpuCopyWait copy_wait_;
  // ANGLE
  EGLSurface surface_ = EGL_NO_SURFACE;
  EGLDisplay display_ = EGL_NO_DISPLAY;
  EGLDeviceEXT egl_device_ = EGL_NO_DEVICE_EXT;
  PFNEGLRELEASEDEVICEANGLEPROC release_egl_device_ = nullptr;
  bool registered_default_display_ = false;
  EGLContext context_ = nullptr;
  EGLConfig config_ = nullptr;

  static constexpr EGLint kEGLConfigurationAttributes[] = {
      EGL_RED_SIZE,   8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE,    8,
      EGL_ALPHA_SIZE, 8, EGL_DEPTH_SIZE, 8, EGL_STENCIL_SIZE, 8,
      EGL_NONE,
  };
  static constexpr EGLint kEGLContextAttributes[] = {
      EGL_CONTEXT_CLIENT_VERSION,
      2,
      EGL_NONE,
  };
  static constexpr EGLint kD3D11DisplayAttributes[] = {
      EGL_PLATFORM_ANGLE_TYPE_ANGLE,
      EGL_PLATFORM_ANGLE_TYPE_D3D11_ANGLE,
      EGL_PLATFORM_ANGLE_ENABLE_AUTOMATIC_TRIM_ANGLE,
      EGL_TRUE,
      EGL_NONE,
  };
  static constexpr EGLint kD3D11_9_3DisplayAttributes[] = {
      EGL_PLATFORM_ANGLE_TYPE_ANGLE,
      EGL_PLATFORM_ANGLE_TYPE_D3D11_ANGLE,
      EGL_PLATFORM_ANGLE_MAX_VERSION_MAJOR_ANGLE,
      9,
      EGL_PLATFORM_ANGLE_MAX_VERSION_MINOR_ANGLE,
      3,
      EGL_PLATFORM_ANGLE_ENABLE_AUTOMATIC_TRIM_ANGLE,
      EGL_TRUE,
      EGL_NONE,
  };
  static constexpr EGLint kD3D9DisplayAttributes[] = {
      EGL_PLATFORM_ANGLE_TYPE_ANGLE,
      EGL_PLATFORM_ANGLE_TYPE_D3D9_ANGLE,
      EGL_PLATFORM_ANGLE_DEVICE_TYPE_ANGLE,
      EGL_PLATFORM_ANGLE_DEVICE_TYPE_HARDWARE_ANGLE,
      EGL_NONE,
  };
  static constexpr EGLint kWrapDisplayAttributes[] = {
      EGL_PLATFORM_ANGLE_TYPE_ANGLE,
      EGL_PLATFORM_ANGLE_TYPE_D3D11_ANGLE,
      EGL_PLATFORM_ANGLE_ENABLE_AUTOMATIC_TRIM_ANGLE,
      EGL_TRUE,
      EGL_NONE,
  };

  // Users of the legacy default display. Device-backed displays are private.
  static int32_t instance_count_;
};

#endif  // ANGLE_SURFACE_MANAGER_H_
