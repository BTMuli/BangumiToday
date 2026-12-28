#pragma once

#include <Windows.h>

#include <cstring>
#include <string>

namespace bangumi::video_export {

// The renderer and the JaNai shim live in different DLLs. The export owns
// this page-file-backed slot until the decoder and its filter have exited.
// No file writer, polling or wait is needed, even on the error path.
class InferenceSummary {
 public:
  explicit InferenceSummary(const wchar_t* event_name) noexcept {
    if (!event_name || !*event_name) return;
    try {
      const auto name = Name(event_name);
      // A view alone does not keep the name open for the shim.
      mapping_ = CreateFileMappingW(INVALID_HANDLE_VALUE, nullptr,
          PAGE_READWRITE, 0, sizeof(Slot), name.c_str());
      if (!mapping_) return;
      if (GetLastError() != ERROR_ALREADY_EXISTS) slot_ = Map(mapping_);
    } catch (...) {
      // Diagnostics are optional.
    }
  }
  ~InferenceSummary() {
    if (slot_) UnmapViewOfFile(slot_);
    if (mapping_) CloseHandle(mapping_);
  }
  InferenceSummary(const InferenceSummary&) = delete;
  InferenceSummary& operator=(const InferenceSummary&) = delete;

  static void Publish(const std::wstring& event_name,
                      const std::string& text) noexcept try {
    if (event_name.empty()) return;
    HANDLE mapping = OpenFileMappingW(FILE_MAP_WRITE, FALSE,
                                      Name(event_name).c_str());
    if (!mapping) return;
    Slot* slot = Map(mapping);
    CloseHandle(mapping);
    if (!slot) return;
    // An extra filter instance must not silently replace an earlier summary.
    if (InterlockedCompareExchange(&slot->length, -1, 0) == 0 &&
        !text.empty() && text.size() <= sizeof(slot->text)) {
      std::memcpy(slot->text, text.data(), text.size());
      InterlockedCompareExchange(&slot->length, static_cast<LONG>(text.size()), -1);
    } else {
      InterlockedExchange(&slot->length, -2);
    }
    UnmapViewOfFile(slot);
  } catch (...) {
  }

  std::string Read() const {
    const LONG length = slot_ ? InterlockedCompareExchange(&slot_->length, 0, 0) : 0;
    if (length <= 0 || static_cast<size_t>(length) > sizeof(slot_->text))
      return "janaiStats=unavailable";
    return std::string(slot_->text, static_cast<size_t>(length));
  }

 private:
  struct Slot {
    LONG length;
    char text[4096 - sizeof(LONG)];
  };
  static Slot* Map(HANDLE mapping) {
    return static_cast<Slot*>(
        MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(Slot)));
  }
  static std::wstring Name(const std::wstring& event_name) {
    return event_name + L".InferenceSummary";
  }
  HANDLE mapping_ = nullptr;
  Slot* slot_ = nullptr;
};
}  // namespace bangumi::video_export
