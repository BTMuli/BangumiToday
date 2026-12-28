#pragma once

#include <cstdint>

// Paths and options are UTF-8 and copied by start. The job owns its two private mpv
// cores; no playback handle or Flutter texture is used by the export worker.
struct PlaybackExportRequest {
  const char* source;
  const char* target;
  const char* shaders;
  const char* filter;
  const char* format;
  int32_t width;
  int32_t height;
  double fps;
  // Borrowed Windows event. The caller keeps it alive until close returns.
  void* build_cancel_event;
  // Optional UTF-16 event name, consumed synchronously by start.
  const wchar_t* build_cancel_name;
};

extern "C" {
__declspec(dllexport) void* bt_video_export_start(
    const PlaybackExportRequest* request);
// 0 running, 1 complete, 2 cancelled, 3 failed. Progress is processed seconds.
__declspec(dllexport) int bt_video_export_state(void* job);
__declspec(dllexport) double bt_video_export_progress(void* job);
__declspec(dllexport) const char* bt_video_export_error(void* job);
// Immutable terminal summary, valid until close.
__declspec(dllexport) const char* bt_video_export_stats(void* job);
__declspec(dllexport) void bt_video_export_cancel(void* job);
__declspec(dllexport) void bt_video_export_close(void* job);
}
