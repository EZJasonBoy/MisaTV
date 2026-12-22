/// 仅供本次取链使用。地址、鉴权及权限回调均不进入历史或字幕偏好。
class SubtitleSidecar {
  const SubtitleSidecar(
    this.name,
    this.uri, {
    this.headers = const {},
    this.allowed,
  });
  final String name;
  final Uri uri;
  final Map<String, String> headers;
  final bool Function()? allowed;

  static final extension = RegExp(
    r'\.(srt|ass|ssa|vtt)$',
    caseSensitive: false,
  );

  static bool matches(String video, String name) {
    if (!extension.hasMatch(name)) return false;
    final stem = video.replaceFirst(RegExp(r'\.[^.]+$'), '').toLowerCase();
    final subtitle = name.replaceFirst(extension, '').toLowerCase();
    if (stem.isEmpty || !subtitle.startsWith(stem)) return false;
    final suffix = subtitle.substring(stem.length);
    // 不把 E010、电影 2 或下一集的字幕配给 E01、电影。
    return suffix.isEmpty ||
        RegExp(
          r'^[. _\-\[(【]+(?:zh|zho|chs|cht|chi|hans|hant|cn|t[wc]|en|eng|ja|jpn|ko|kor|fra?|de|es|ru|简|繁|簡|中|英|日|双语|雙語|forced|default|sdh|cc|字幕)(?:[^\d/]*)$',
          caseSensitive: false,
        ).hasMatch(suffix);
  }

  static int rank(String name) {
    if (RegExp(
      r'简|簡|chs|hans|zh[-_.]?cn',
      caseSensitive: false,
    ).hasMatch(name)) {
      return 0;
    }
    if (RegExp(
      r'繁|中文|中英|cht|hant|zh|chi',
      caseSensitive: false,
    ).hasMatch(name)) {
      return 1;
    }
    return 2;
  }

  static List<SubtitleSidecar> fromSpider(Map<String, dynamic> map) {
    final raw =
        map['subs'] ?? map['subt'] ?? map['subtitles'] ?? map['subtitle'];
    if (raw == null) return const [];
    final items = raw is List ? raw : [raw];
    final tracks = <Uri, SubtitleSidecar>{};
    for (final item in items.take(48)) {
      final address = item is Map ? item['url'] : item;
      if (address is! String) continue;
      final uri = Uri.tryParse(address.trim());
      if (uri == null ||
          !['https', 'http'].contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty) {
        continue;
      }
      try {
        final file = uri.pathSegments.isEmpty ? '' : uri.pathSegments.last;
        final label = item is Map
            ? (item['name'] ?? item['lang'] ?? '').toString().trim()
            : '';
        final ext =
            extension.firstMatch(file)?.group(1) ??
            (item is Map ? item['format'] : null) ??
            'srt';
        if (!extension.hasMatch('.$ext')) continue;
        var name = label.isNotEmpty && !label.contains('://') ? label : file;
        if (name.isEmpty) name = '字幕';
        if (!extension.hasMatch(name)) name = '$name.$ext';
        tracks[uri] = SubtitleSidecar(name, uri);
      } on FormatException {
        continue;
      }
    }
    return tracks.values.toList();
  }
}
