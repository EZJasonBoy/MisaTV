#include "render_probe.h"

// No MDK session, graphics driver or Dart isolate required.
int main() {
  misa::RenderProbe p;
  int submissions = 0;
  const auto copy = [&] { ++submissions; };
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
  return 0;
}
