#pragma once

#include <windows.h>

// The runner and renderer live in different modules. The property is only a
// marker on this engine's HWND, never a pointer into the runner's lifetime.
inline constexpr wchar_t kPlaybackFullscreen[] =
    L"BangumiToday.PlaybackFullscreen";

enum class PlaybackPresentation { windowed, active, inactive, hidden };

inline PlaybackPresentation ReadPlaybackPresentation(HWND window) {
  if (!window || GetPropW(window, kPlaybackFullscreen) != window)
    return PlaybackPresentation::windowed;
  if (IsIconic(window) || !IsWindowVisible(window))
    return PlaybackPresentation::hidden;
  return GetForegroundWindow() == window ? PlaybackPresentation::active
                                         : PlaybackPresentation::inactive;
}

inline const char* PresentationName(PlaybackPresentation state) {
  switch (state) {
    case PlaybackPresentation::active: return "fullscreen_active";
    case PlaybackPresentation::inactive: return "fullscreen_inactive";
    case PlaybackPresentation::hidden: return "fullscreen_hidden";
    default: return "windowed";
  }
}

// One slow frame while switching windows is common. Only request a modest
// relative DXGI priority after sustained GPU waits in visible background
// playback. Skipped frames don't submit GPU work and are not observations.
class PlaybackGpuScheduling {
 public:
  void ObserveWait(double milliseconds) {
    if (state_ != PlaybackPresentation::inactive || backed_off_) return;
    slow_ = milliseconds >= 33.0 ? slow_ + 1 : 0;
    if (!boost_ && slow_ >= 3) {
      boost_ = true;
      slow_ = 0;
    } else if (boost_ && slow_ >= 12) {
      // A driver cap or saturated GPU may not respond to priority. Don't
      // compete with the foreground indefinitely if waits stay excessive.
      boost_ = false;
      backed_off_ = true;
    }
  }

  bool Update(PlaybackPresentation state) {
    if (state != state_) {
      state_ = state;
      slow_ = 0;
      boost_ = backed_off_ = false;
    }
    return boost_;
  }

  PlaybackPresentation state() const { return state_; }

 private:
  PlaybackPresentation state_ = PlaybackPresentation::windowed;
  unsigned slow_ = 0;
  bool boost_ = false;
  bool backed_off_ = false;
};
