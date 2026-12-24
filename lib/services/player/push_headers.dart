import '../../models/vod.dart';

const _allowed = {
  'referer': 'Referer',
  'referrer': 'Referer',
  'user-agent': 'User-Agent',
  'ua': 'User-Agent',
  'origin': 'Origin',
  'cookie': 'Cookie',
  'authorization': 'Authorization',
  'accept': 'Accept',
};

final _line = RegExp(r'^([a-zA-Z][\w-]*)\s*[:：]\s*(.*)$');
final _inline = RegExp(
  r'@(referer|referrer|user-agent|ua|origin|cookie|authorization|accept)=',
  caseSensitive: false,
);

/// 仅在明确分隔符之后拆请求头。URL 里的 +、% 转义及重复参数原样保留。
({String text, Map<String, String> headers})? splitPushHeaders(String input) {
  final headers = <String, String>{};
  bool put(String name, String value) {
    final key = _allowed[name.trim().toLowerCase()];
    if (key == null ||
        headers.containsKey(key) ||
        value.trim().isEmpty ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
      return false;
    }
    if (key == 'Referer' || key == 'Origin') {
      final uri = Uri.tryParse(value.trim());
      if (uri == null ||
          !{'http', 'https'}.contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          RegExp(r'[\s\\]').hasMatch(value.trim())) {
        return false;
      }
    }
    headers[key] = value.trim();
    return true;
  }

  final lines = input.split(RegExp(r'\r?\n'));
  final first = lines.first.trim();
  final start = RegExp(
    r'^https?://[^/?#\s|]+',
    caseSensitive: false,
  ).firstMatch(first);
  if (start == null) return (text: input, headers: headers);
  var link = first;
  final pipe = first.indexOf('|', start.end);
  if (pipe >= 0) {
    // Kodi 风格，只有管道符后的请求头按表单编码解码。
    link = first.substring(0, pipe);
    for (final pair in first.substring(pipe + 1).split(RegExp(r'[&|]'))) {
      final eq = pair.indexOf('=');
      if (eq <= 0) return null;
      try {
        if (!put(
          pair.substring(0, eq),
          Uri.decodeQueryComponent(pair.substring(eq + 1)),
        )) {
          return null;
        }
      } on FormatException {
        return null;
      } on ArgumentError {
        return null;
      }
    }
  } else {
    // TVBox 风格，UA 可带空格，Referer 自身也可带查询参数。
    final parts = _inline.allMatches(first, start.end).toList();
    if (parts.isNotEmpty) link = first.substring(0, parts.first.start);
    for (var i = 0; i < parts.length; i++) {
      final end = i + 1 < parts.length ? parts[i + 1].start : first.length;
      if (!put(parts[i][1]!, first.substring(parts[i].end, end))) return null;
    }
  }
  final extra = lines.skip(1).map((e) => e.trim()).where((e) => e.isNotEmpty);
  if (headers.isEmpty && !extra.any((s) => _line.hasMatch(s))) {
    return (text: input, headers: headers);
  }
  for (final line in extra) {
    final match = _line.firstMatch(line);
    if (match == null || !put(match[1]!, match[2]!)) return null;
  }
  if (RegExp(r'\s').hasMatch(link.trim())) return null;
  return (text: link.trim(), headers: headers);
}

/// 已确认的媒体不再走云播 HTML 探测，也不自动附加软件里的网盘账号。
PlayResult pushedMedia(String url, Map<String, String> headers) {
  final uri = Uri.parse(url);
  final path = uri.path.toLowerCase();
  final local = const {'localhost', '127.0.0.1', '::1'}.contains(uri.host);
  return PlayResult(
    url: url,
    headers: headers,
    guest: !local || headers.isNotEmpty,
    webMediaKind: path.endsWith('.m3u8')
        ? WebMediaKind.hls
        : path.endsWith('.mpd')
        ? WebMediaKind.dash
        : WebMediaKind.video,
  );
}
