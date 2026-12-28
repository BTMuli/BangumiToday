#pragma once

#include <exception>

namespace bangumi::video_export {
// A unique_ptr deleter cannot propagate EGL errors. Always try all three
// steps, including releasing mpv's reference when the device is already lost.
template <typename Bind, typename Release>
std::exception_ptr ReleaseRenderContext(Bind bind, Release release) noexcept {
  std::exception_ptr failure;
  const auto attempt = [&](auto operation) noexcept {
    try {
      operation();
    } catch (...) {
      if (!failure) failure = std::current_exception();
    }
  };
  attempt([&] { bind(true); });
  attempt([&] { release(); });
  attempt([&] { bind(false); });
  return failure;
}
}  // namespace bangumi::video_export
