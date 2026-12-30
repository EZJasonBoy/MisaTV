import 'dart:typed_data';

/// 只看 MP4 顶层 box 边界，不在视频载荷里搜索可能碰巧出现的 "moov"。
/// 每次最多保留 64 KiB。mdat 后的索引只需另读一段，不扫描整部影片。
class Mp4IndexProbe {
  static const limit = 64 * 1024;
  int? moov;
  int? afterMedia;
  Mp4VideoCodec? codec;

  void inspect(Uint8List bytes, int offset, int total) {
    final data = ByteData.sublistView(bytes, 0, bytes.length.clamp(0, limit));
    void walk(int start, int end, int depth) {
      const path = ['moov', 'trak', 'mdia', 'minf', 'stbl', 'stsd'];
      var pos = start;
      while (pos + 8 <= end && pos + 8 <= data.lengthInBytes) {
        var length = data.getUint32(pos);
        final type = String.fromCharCodes(bytes, pos + 4, pos + 8);
        var header = 8;
        if (length == 1) {
          if (pos + 16 > data.lengthInBytes) return;
          length = data.getUint64(pos + 8);
          header = 16;
        } else if (length == 0) {
          length = end - pos;
        }
        if (length < header || length > end - pos) return;
        final next = pos + length;
        if (depth == 0 && type == 'mdat' && next < end) {
          afterMedia = offset + next;
        }
        if (type == path[depth]) {
          if (depth == 0) moov = offset + pos;
          if (depth + 1 == path.length) {
            // stsd 的 full-box 头和 entry_count 后是第一个 sample entry。
            final entry = pos + header + 8;
            if (entry + 8 <= next &&
                entry + 8 <= data.lengthInBytes &&
                data.getUint32(entry - 4) > 0 &&
                data.getUint32(entry) >= 8 &&
                data.getUint32(entry) <= next - entry) {
              codec ??= switch (String.fromCharCodes(
                bytes,
                entry + 4,
                entry + 8,
              )) {
                'avc1' || 'avc3' => Mp4VideoCodec.h264,
                'hvc1' || 'hev1' => Mp4VideoCodec.hevc,
                'av01' => Mp4VideoCodec.av1,
                'vp09' => Mp4VideoCodec.vp9,
                _ => null,
              };
            }
          } else {
            walk(pos + header, next, depth + 1);
          }
        }
        pos = next;
      }
    }

    if (offset >= 0 && offset < total) walk(0, total - offset, 0);
  }
}

enum Mp4VideoCodec { h264, hevc, av1, vp9 }
