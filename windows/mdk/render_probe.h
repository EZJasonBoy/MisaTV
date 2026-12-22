#pragma once
#include <chrono>
#include <cstdint>
#include <mutex>
#include <string>
#include <unordered_map>

// Shared by the two translation units of fvp.dll. The decoder can open
// before CreateRT, so observe it on FVP's existing, lifetime-guarded callback.
namespace misa {
inline std::mutex decoderLock;
inline std::unordered_map<int64_t, std::string> decoders;

inline void decoderOpened(int64_t handle, const std::string& name) {
  if (name == "size") return;
  std::string safe = "other";
  for (const char* known : {"MFT", "D3D11", "DXVA", "CUDA", "FFmpeg",
                            "dav1d", "hap", "NVDEC", "D3D12"}) {
    if (name == known || name.find(std::string(known) + ":") == 0) {
      safe = known;
      break;
    }
  }
  std::lock_guard<std::mutex> guard(decoderLock);
  decoders[handle] = safe;
}

inline void forgetDecoder(int64_t handle) {
  std::lock_guard<std::mutex> guard(decoderLock);
  decoders.erase(handle);
}

inline std::string decoderName(int64_t handle) {
  std::lock_guard<std::mutex> guard(decoderLock);
  const auto it = decoders.find(handle);
  return it == decoders.end() ? "unknown" : it->second;
}

// All access is serialized by TexturePlayer::mtx. Never use PTS to decide
// whether a texture changed: a redraw can change subtitles at identical PTS.
struct RenderProbe {
  using Clock = std::chrono::steady_clock;
  using Time = Clock::time_point;
  static int64_t us(Time start) {
    return std::chrono::duration_cast<std::chrono::microseconds>(
        Clock::now() - start).count();
  }

  int64_t handle = 0;
  bool reuse = false;
  bool copied = false;
  bool dirty = false;
  bool saved = false, draining = false;
  Time latestAt{}, savedAt{};
  // One outstanding pair at most. Never build a queue when minimized or
  // permanently slower than the source. Prefer fresh frames after a stall.
  static constexpr auto maxAge = std::chrono::milliseconds(50);
  int64_t recovered = 0, fastOverlaps = 0;
  int64_t renders = 0, noFrame = 0, repeatedPts = 0, superseded = 0;
  int64_t copies = 0, reused = 0, renderUs = 0, submitUs = 0;
  double previous = -1;
  const Time start = Clock::now();

  bool canSave(Time now) const {
    return copied && dirty && !draining && previous >= 0 &&
           now - latestAt < maxAge;
  }

  void rendered(double pts, Time begin, bool preserved = false) {
    renderUs += us(begin);
    if (saved) ++superseded;
    // MDK returns seconds. Seeks, invalid frames and same-PTS redraws
    // (including subtitle changes) must replace the pending image.
    saved = preserved && canSave(begin) && pts > previous &&
            pts - previous <= 0.1;
    if (dirty) {
      if (begin - latestAt < std::chrono::milliseconds(16)) ++fastOverlaps;
      if (!saved) ++superseded;
      draining = true;
    }
    savedAt = latestAt;
    latestAt = begin;
    if (pts < 0) {
      ++noFrame;
    } else {
      ++renders;
      if (previous == pts) ++repeatedPts;
    }
    previous = pts;
    dirty = true;
  }

  template <typename Submit>
  bool present(Submit submit, Time begin = Clock::now()) {
    if (reuse && copied && !dirty) {
      ++reused;
      return false;
    }
    const bool older = saved && begin - savedAt < maxAge;
    if (saved && !older) ++superseded;
    submit(older);
    submitUs += us(begin);
    ++copies;
    if (older) ++recovered;
    copied = true;
    saved = false;
    dirty = draining = older;
    return older;  // Flutter needs another notification for the latest frame.
  }
};
}  // namespace misa
