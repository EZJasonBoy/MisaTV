import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../../core/logging/app_log.dart';

/// 只在当前播放器确认切到相同剧集后才注册。不会按裸 URL 在成员间共享。
class PlaybackStart {
  PlaybackStart({
    required this.url,
    required this.bytes,
    required this.type,
    required this.total,
    this.playlist,
    this.segment,
  });

  final String url;
  final Uint8List bytes;
  final String type;
  final int total;
  final String? playlist;
  final String? segment;
  final _age = Stopwatch()..start();
  bool get expired => _age.elapsed > const Duration(minutes: 45);

  static final _active = <String, PlaybackStart>{};
  String? _token;
  String? _entry;
  String? _part;
  Uint8List? _manifest;
  int servedBytes = 0;
  bool _reported = false;

  /// 清单和首片一起交给播放器。后续分片仍使用普通中继地址。
  String attach(String relayUrl) {
    detach();
    final random = Random.secure();
    final token = base64Url.encode(
      List.generate(18, (_) => random.nextInt(256)),
    );
    _token = token;
    _active[token] = this;
    _entry = '$relayUrl&warm=$token';
    if (playlist != null && segment != null) {
      _part = '$segment&warm=$token';
      final lines = const LineSplitter().convert(playlist!);
      final index = lines.indexWhere((line) => line.trim() == segment);
      lines[index] = _part!;
      _manifest = utf8.encode('${lines.join('\n')}\n');
    }
    return _entry!;
  }

  void detach() {
    _active.remove(_token);
    _token = null;
  }

  static void clear() => _active.clear();

  /// 只接收应用本次发出的精确 URL。普通 /play 请求走原来的代理。
  static Future<bool> serve(HttpRequest request) async {
    final token = request.uri.queryParameters['warm'];
    final entry = _active[token];
    if (entry == null || !{'GET', 'HEAD'}.contains(request.method)) {
      return false;
    }
    final uri = request.requestedUri.toString();
    if (uri != entry._entry && uri != entry._part) return false;
    final manifest = uri == entry._entry ? entry._manifest : null;
    final data = manifest ?? entry.bytes;
    final length = manifest?.length ?? entry.total;
    final res = request.response;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    var end = length - 1;
    if (range != null) {
      final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
      if (m == null) return false;
      start = int.tryParse(m[1]!) ?? -1;
      end = min(end, int.tryParse(m[2]!) ?? end);
      if (start < 0 || end < start) return false;
    }
    // MP4 / 网盘只保存开头。超出范围的请求交回原地址，避免中继
    // 解析某些网盘宿主重复的 Content-Length，也不拼接不同版本的数据。
    if (request.method != 'HEAD' &&
        (start >= data.length || (range == null && data.length < length))) {
      await res.redirect(
        Uri.parse(entry.url),
        status: HttpStatus.temporaryRedirect,
      );
      return true;
    }
    if (range != null) {
      end = min(end, data.length - 1);
      if (start > end) return false;
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$length',
      );
    }
    res.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.cacheControlHeader, 'no-store')
      ..set(
        HttpHeaders.contentTypeHeader,
        manifest == null ? entry.type : 'application/vnd.apple.mpegurl',
      )
      ..contentLength = end - start + 1;
    if (request.method != 'HEAD') {
      res.add(Uint8List.sublistView(data, start, end + 1));
      entry.servedBytes += end - start + 1;
      if (manifest == null && !entry._reported) {
        entry._reported = true;
        AppLog.i('prefetch', '切集命中媒体缓存，首次读取 ${end - start + 1} 字节');
      }
    }
    await res.close();
    return true;
  }
}
