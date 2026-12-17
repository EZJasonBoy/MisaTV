import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../relay/local_relay.dart';

/// 只读本机中继重写过的点播清单。首片经同一中继进入边播缓存。
class NextEpisodePreload {
  HttpClient? _client;
  bool _attempted = false;
  bool get attempted => _attempted;

  static bool due(Duration position, Duration duration) =>
      duration > Duration.zero &&
      position < duration &&
      position.inMilliseconds * 5 >= duration.inMilliseconds * 4;

  void reset() {
    _client?.close(force: true);
    _client = null;
    _attempted = false;
  }

  Future<void> start(String url) async {
    if (_attempted) return;
    _attempted = true;
    final relay = LocalRelay.instance;
    final source = Uri.tryParse(url);
    if (!relay.running ||
        source == null ||
        !{'http', 'https'}.contains(source.scheme) ||
        source.host.isEmpty ||
        source.userInfo.isNotEmpty ||
        !source.path.toLowerCase().endsWith('.m3u8') ||
        relay.isRelayUrl(url)) {
      return;
    }
    final client = _client = HttpClient()..findProxy = (_) => 'DIRECT';
    try {
      await _fetch(
        client,
        Uri.parse(relay.playUrl(url)),
      ).timeout(const Duration(seconds: 12));
    } catch (_) {
      // 下集不可用、超时或换集取消时，正常播放流程仍可重新请求。
    } finally {
      client.close(force: true);
      if (identical(_client, client)) _client = null;
    }
  }

  Future<void> _fetch(HttpClient client, Uri playlist) async {
    Future<HttpClientResponse> get(Uri url) async {
      final request = await client.getUrl(url);
      request.followRedirects = false;
      return request.close();
    }

    final response = await get(playlist);
    if (response.statusCode != 200) return;
    final bytes = <int>[];
    await for (final chunk in response) {
      if (bytes.length + chunk.length > 512 * 1024) return;
      bytes.addAll(chunk);
    }
    final text = utf8.decode(bytes);
    if (!text.startsWith('#EXTM3U') ||
        !text.contains('#EXT-X-ENDLIST') ||
        text.contains('#EXT-X-BYTERANGE') ||
        text.contains('#EXT-X-STREAM-INF')) {
      return;
    }
    final line = const LineSplitter()
        .convert(text)
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty && !s.startsWith('#'))
        .firstOrNull;
    if (line == null) return;
    final segment = Uri.tryParse(line);
    if (segment == null ||
        segment.scheme != playlist.scheme ||
        segment.authority != playlist.authority ||
        segment.path != '/play') {
      return;
    }
    final part = await get(segment);
    if (part.statusCode != 200 ||
        part.contentLength <= 0 ||
        part.contentLength > 8 * 1024 * 1024) {
      return;
    }
    await part.drain<void>();
  }
}
