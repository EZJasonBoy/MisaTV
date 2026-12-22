#include "render_probe.h"

// No MDK session, graphics driver or Dart isolate required.
int main() {
  misa::RenderProbe p;
  int submissions = 0;
  const auto copy = [&](bool) { ++submissions; };
  p.present(copy);
  p.present(copy);
  if (submissions != 2 || p.reused != 0) return 1;

  misa::RenderProbe opt;
  opt.reuse = true;
  opt.present(copy);
  opt.present(copy);
  if (submissions != 3 || opt.reused != 1) return 2;
  for (int i = 0; i != 3; ++i) {
    opt.rendered(0.5, misa::RenderProbe::Clock::now());
    opt.present(copy);
  }
  // Even identical timestamps can represent new pixels.
  if (submissions != 6 || opt.repeatedPts != 2 || opt.superseded != 0) return 3;
  opt.rendered(-1, misa::RenderProbe::Clock::now());
  opt.rendered(1.0, misa::RenderProbe::Clock::now());
  opt.present(copy);
  if (opt.noFrame != 1 || opt.superseded != 1 || submissions != 7) return 4;

  misa::decoderOpened(1, "MFT:d3d=11");
  misa::decoderOpened(1, "size");
  misa::decoderOpened(2, "never export arbitrary event payload");
  if (misa::decoderName(1) != "MFT" || misa::decoderName(2) != "other") return 5;
  misa::forgetDecoder(1);
  if (misa::decoderName(1) != "unknown") return 6;

  using namespace std::chrono_literals;
  const auto now = misa::RenderProbe::Clock::now();
  for (const bool reuse : {false, true}) {
    misa::RenderProbe video;
    video.reuse = reuse;
    bool older = false;
    const auto pull = [&](bool saved) { older = saved; };
    video.rendered(0, now - 100ms);
    video.present(pull);
    video.rendered(0.04, now - 30ms);
    if (!video.canSave(now - 28ms)) return 7;
    video.rendered(0.08, now - 28ms, true);
    if (!video.present(pull, now - 20ms) || !older) return 8;
    if (video.canSave(now) || !video.dirty) return 9;
    if (video.present(pull, now) || older || video.dirty) return 10;
    if (video.copies != 3 || video.superseded != 0 ||
        video.recovered != 1 || video.fastOverlaps != 1) return 11;
  }
  for (const double next : {-1.0, 0.0, 1.0, 50.0}) {
    misa::RenderProbe video;
    video.present(copy);
    video.rendered(1.0, now - 6ms);
    video.rendered(next, now - 3ms, true);
    // A seek, same-PTS redraw or invalid frame supersedes even a fresh frame.
    if (video.saved) return 12;
    if (video.present(copy, now) || video.superseded != 1) return 13;
  }
  misa::RenderProbe burst;
  burst.present(copy);
  burst.rendered(1.0, now - 8ms);
  burst.rendered(1.04, now - 4ms, true);
  if (burst.canSave(now)) return 14;
  burst.rendered(1.08, now);
  if (burst.present(copy) || burst.superseded != 2) return 15;

  misa::RenderProbe stalled;
  stalled.present(copy);
  stalled.rendered(1.0, now - 60ms);
  if (stalled.canSave(now)) return 16;
  stalled.rendered(1.04, now - 57ms, true);
  if (!stalled.saved || stalled.present(copy, now) ||
      stalled.recovered != 0 || stalled.superseded != 1) return 17;
  // Failure to allocate a spare must leave the newest image available.
  stalled.rendered(1.08, now);
  stalled.rendered(1.12, now, false);
  if (stalled.present(copy) || stalled.superseded != 2 ||
      stalled.copies != 3) return 18;
  return 0;
}
