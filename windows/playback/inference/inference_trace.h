#pragma once

#include <array>
#include <chrono>
#include <cstdint>
#include <iomanip>
#include <ostream>

namespace bangumi::inference {

inline int64_t TraceTimeUs() {
  return std::chrono::duration_cast<std::chrono::microseconds>(
             std::chrono::steady_clock::now().time_since_epoch()).count();
}

// mpv may poll several times before it has both demand and input. One poll
// is not one decoded frame. Keep calls in order, including waits for older
// tickets, independent of delayed or missing GPU event samples.
class FilterTrace {
 public:
  struct Call {
    char kind;
    int64_t entered_us, locked_us, recorded_us;
    uint64_t frame, ticket;
  };

  void Reset() { count_ = 0; }

  void Add(Call call) {
    calls_[count_ % calls_.size()] = call;
    ++count_;
  }

  void Write(std::ostream& out) const {
    out << "filterCalls=" << count_ << "\nfilterTrace=";
    const auto first = count_ > calls_.size() ? count_ - calls_.size() : 0;
    for (auto i = first; i < count_; ++i) {
      const auto& c = calls_[i % calls_.size()];
      if (i != first) out << ';';
      out << i + 1 << ',' << c.kind << ',' << c.entered_us << ','
          << c.locked_us << ',' << c.recorded_us << ',' << c.frame << ','
          << c.ticket;
    }
    out << '\n';
  }

 private:
  std::array<Call, 512> calls_{};
  uint64_t count_ = 0;
};

// Submit and observation bound the CUDA interval on the host's steady clock.
// The GPU offset is relative to one reference event per attachment. An event
// pair may be unavailable under load, so keep the actual submission number.
class InferenceTrace {
 public:
  struct Sample {
    uint64_t frame;
    int64_t submit_us, observed_us;
    float offset_ms, duration_ms;
    bool measured;
  };

  void Add(Sample sample) {
    samples_[count_ % samples_.size()] = sample;
    ++count_;
  }

  void Write(std::ostream& out, uint64_t submitted, uint64_t pending) const {
    // Only a successfully recorded end event can still yield a sample.
    // A submission interrupted between Begin and End is already a miss.
    const auto missed = submitted - count_ - pending;
    out << "traceSubmitted=" << submitted << "\ntraceCompleted=" << count_
        << "\ntraceMissed=" << missed << "\ninferenceTrace=";
    const auto precision = out.precision();
    const auto flags = out.flags();
    out << std::fixed << std::setprecision(4);
    const auto first = count_ > samples_.size() ? count_ - samples_.size() : 0;
    for (auto i = first; i < count_; ++i) {
      const auto& s = samples_[i % samples_.size()];
      if (i != first) out << ';';
      out << s.frame << ',' << s.submit_us << ',' << s.observed_us << ','
          << s.offset_ms << ',' << s.duration_ms << ',' << s.measured;
    }
    out.flags(flags);
    out.precision(precision);
    out << '\n';
  }

 private:
  std::array<Sample, 96> samples_{};
  uint64_t count_ = 0;
};

}  // namespace bangumi::inference
