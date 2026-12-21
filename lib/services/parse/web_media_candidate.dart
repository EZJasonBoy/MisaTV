import '../../models/vod.dart';
import 'parse_service.dart';

final _fragment = RegExp(
  r'\.(?:ts|m4s|mp2t|m4a|aac|key|vtt|srt)$|(?:^|/)(?:init|seg(?:ment)?|chunk|frag(?:ment)?)[-_.\d]*\.mp4$',
  caseSensitive: false,
);
final _videoFile = RegExp(r'\.(?:mp4|m4v|flv|mov|webm|mkv)$');
final _playlistMime = RegExp(
  r'^(?:application|audio|video)/(?:vnd\.apple\.|x-)?mpegurl$',
);
final _videoMime = RegExp(r'^video/(?:mp4|webm|x-flv|quicktime|x-matroska)$');

/// 只根据路径、实际响应或已加载的 video 判断，不把解析页参数里
/// 的目标地址、播放器的 blob 对象或单个 HLS/DASH 分片交给本地播放器。
WebMediaKind? classifyWebMedia(
  String url, {
  String mime = '',
  bool loadedVideo = false,
}) {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      isJunkWebResource(uri) ||
      ParseService.isErrorVideoUrl(url)) {
    return null;
  }
  final path = uri.path.toLowerCase();
  final type = mime.split(';').first.trim().toLowerCase();
  if (_fragment.hasMatch(path) ||
      type == 'video/mp2t' ||
      type == 'video/iso.segment' ||
      type == 'text/html' ||
      type == 'application/json' ||
      type.startsWith('image/')) {
    return null;
  }
  if (_playlistMime.hasMatch(type) || path.endsWith('.m3u8')) {
    return WebMediaKind.hls;
  }
  if (type == 'application/dash+xml' || path.endsWith('.mpd')) {
    return WebMediaKind.dash;
  }
  if (loadedVideo || _videoMime.hasMatch(type) || _videoFile.hasMatch(path)) {
    return WebMediaKind.video;
  }
  return null;
}

bool isJunkWebResource(Uri uri) {
  final location = '${uri.host}${uri.path}'.toLowerCase();
  const junk = [
    'adposter',
    'advert',
    'adserver',
    '/ads/',
    '/ad_',
    'banner',
    'poster',
    'placeholder',
    'loading',
    'logo',
    'sprite',
    'thumb',
    'hm.js',
    'google-analytics',
    'googletagmanager',
    'doubleclick',
  ];
  return junk.any(location.contains);
}
