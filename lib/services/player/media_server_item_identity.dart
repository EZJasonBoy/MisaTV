// 媒体服务器剧集身份：从播放地址解析真实 itemId。
//
// 媒体库播放会话依赖 `/Videos/<itemId>/stream` 的路径解析；地址缺失标识、
// 被代理改写或使用非标准路径时必须返回空串，由调用方按“身份不明”处理，
// 绝不沿用上一集的 itemId 写到错误条目。
String mediaServerItemIdFromUrl(String url) {
  final text = url.trim();
  if (text.isEmpty) return '';
  final uri = Uri.tryParse(text);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return '';
  }
  final segments = uri.pathSegments;
  if (segments.length < 3) return '';
  // 反向代理前缀也可能叫 Videos。只认尾部的取流路径，忽略图片和元数据端点。
  final marker = segments[segments.length - 3].toLowerCase();
  final resource = segments.last.toLowerCase();
  final stream =
      marker == 'videos' &&
      RegExp(r'^(stream|original)(\.[a-z0-9]{1,12})?$').hasMatch(resource);
  final download = marker == 'items' && resource == 'download';
  if (!stream && !download) return '';
  final id = segments[segments.length - 2];
  if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id)) return '';
  if (const {'stream', 'download', 'original'}.contains(id.toLowerCase())) {
    return '';
  }
  return id;
}
