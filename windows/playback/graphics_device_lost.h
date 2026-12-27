#ifndef BANGUMI_PLAYBACK_GRAPHICS_DEVICE_LOST_H_
#define BANGUMI_PLAYBACK_GRAPHICS_DEVICE_LOST_H_

#include <stdexcept>

class PlaybackGraphicsDeviceLost : public std::runtime_error {
 public:
  using std::runtime_error::runtime_error;
};

#endif
