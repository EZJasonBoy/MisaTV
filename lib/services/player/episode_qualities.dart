import '../../models/vod.dart';
import '../matching/source_ranking.dart';

/// 同一集的一组播放地址。备用镜像不应变成额外的清晰度。
class EpisodeQualities {
  EpisodeQualities(PlayResult first)
    : streams = [
        first,
        ...first.alternatives.where((p) => p.playable && p.parse == 0),
      ];

  final List<PlayResult> streams;

  static int _height(String label) {
    final s = label.toUpperCase();
    final match = RegExp(r'(?<!\d)(4320|2160|1440|1080|720|540|480|360)(?!\d)')
        .firstMatch(s);
    if (match != null) return int.parse(match[1]!);
    if (s.contains('8K')) return 4320;
    if (s.contains('4K') || s.contains('UHD')) return 2160;
    if (s.contains('2K')) return 1440;
    if (s.contains('蓝光') || s.contains('全高清') || s.contains('FHD')) return 1080;
    if (s.contains('高清') || s == 'HD') return 720;
    if (s.contains('标清') || s == 'SD') return 480;
    return 0;
  }

  static String key(PlayResult item) =>
      item.qualityLabel.trim().toUpperCase().replaceAll(RegExp(r'\s+'), '');

  List<PlayResult> options(PlayResult current) {
    final labels = <String, PlayResult>{};
    for (final item in streams) {
      final label = key(item);
      if (label.isEmpty) continue;
      if (item.url == current.url || !labels.containsKey(label)) {
        labels[label] = item;
      }
    }
    return labels.values.toList(growable: false);
  }

  PlayResult preferred(QualityPreference preference) {
    if (preference == QualityPreference.auto) return streams.first;
    final desired = preference == QualityPreference.uhd4k ? 2160 : 1080;
    PlayResult? best;
    var distance = 1 << 30;
    for (final stream in streams) {
      final height = _height(stream.qualityLabel);
      if (height == 0) continue;
      final gap = (desired - height).abs();
      if (gap < distance) {
        best = stream;
        distance = gap;
      }
    }
    return best ?? streams.first;
  }

  List<PlayResult> backups(PlayResult chosen) {
    final seen = {chosen.url};
    final others = streams.where((e) => seen.add(e.url)).toList();
    return [
      ...others.where((e) => key(e) == key(chosen)),
      ...others.where((e) => key(e) != key(chosen)),
    ].take(2).toList(growable: false);
  }
}
