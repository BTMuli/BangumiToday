#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <ostream>

namespace bangumi {
// Bounded even for long playback sessions and exports. Percentiles use the upper edge of 2%
// logarithmic bins on (1 + microseconds). Means use the original samples.
class TimingSamples {
 public:
  void Add(double ms) {
    if (!std::isfinite(ms) || ms < 0) return;
    ++count_;
    total_ += ms;
    maximum_ = (std::max)(maximum_, ms);
    const auto index = std::ceil(std::log1p(ms * 1000) / std::log(1.02));
    ++bins_[static_cast<size_t>((std::min)(
        index, static_cast<double>(bins_.size() - 1)))];
  }

  uint64_t count() const { return count_; }
  double maximum() const { return maximum_; }

  void Write(std::ostream& out, const char* name) const {
    out << ' ' << name << "Count=" << count_;
    if (count_) {
      out << ' ' << name << "MeanMs=" << total_ / static_cast<double>(count_)
          << ' ' << name << "P50Ms=" << Percentile(50)
          << ' ' << name << "P95Ms=" << Percentile(95)
          << ' ' << name << "P99Ms=" << Percentile(99)
          << ' ' << name << "MaxMs=" << maximum_;
    }
  }

  double Percentile(uint64_t p) const {
    if (!count_ || p == 0 || p > 100) return 0;
    const auto rank = (count_ * p + 99) / 100;
    uint64_t n = 0;
    for (size_t i = 0; i < bins_.size(); ++i) {
      n += bins_[i];
      if (n >= rank) {
        // The upper bin edge is an approximation, never exceed a measured max.
        if (i == bins_.size() - 1) return maximum_;
        return (std::min)(maximum_,
                          (std::pow(1.02, static_cast<double>(i)) - 1) / 1000);
      }
    }
    return 0;
  }
 private:
  double maximum_ = 0;
  std::array<uint64_t, 1280> bins_{};
  uint64_t count_ = 0;
  double total_ = 0;
};
}  // namespace bangumi
