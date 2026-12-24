import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/player/push_headers.dart';
import 'package:kniephos/services/relay/local_relay.dart';
import 'package:kniephos/ui/widgets/drive_share_push.dart';

void main() {
  test('直链参数里嵌套了网盘分享，保留原始外层地址和签名', () {
    for (final ref in [
      'https://pan.quark.cn/s/abcdef123456',
      Uri.encodeComponent('https://pan.baidu.com/s/1abcdef123456'),
      'https://drive.uc.cn/s/abcdef123456',
    ]) {
      final raw =
          'https://cdn.example.test/download?from=$ref&sig=A+%2Bb&n=1&n=2';
      final parsed = parsePushInput(raw)!;
      expect(parsed.link, raw);
      expect(parsed.provider, isNull);
    }
    final quark = parsePushInput(
      'https://pan.quark.cn/s/abcdef123456，提取码：ab12',
    )!;
    expect(quark.link, 'https://pan.quark.cn/s/abcdef123456?pwd=ab12');
    expect(quark.provider, 'quark');
  });

  test('管道式、TVBox 式和分行请求头使用相同的播放参数', () {
    const url =
        'https://cdn.example.test/x.m3u8?x=a%2Bb&x=+&token=@token=value';
    const ref = 'https://pan.quark.cn/s/abcdef123456?a=1&b=2';
    for (final suffix in [
      '|Referer=${Uri.encodeQueryComponent(ref)}&User-Agent=Demo+Player',
      '@Referer=$ref@UA=Demo Player',
      '\r\nReferer: $ref\r\nUser-Agent: Demo Player',
    ]) {
      final raw = parsePushInput('$url$suffix')!;
      expect(raw.link, url);
      expect(raw.provider, isNull);
      expect(raw.headers, {'Referer': ref, 'User-Agent': 'Demo Player'});
    }
    for (final suffix in [
      '|User-Agent=UA%0D%0AX-A%3A1',
      '|User-Agent=Bad%XZ',
      '|Host=invalid',
      '\nRange: bytes=0-1',
      '@UA=First@User-Agent=Second',
      '\nReferer: file:///tmp/a',
      '\nCookie: x=y\nhttps://example.test/two',
    ]) {
      expect(parsePushInput('$url$suffix'), isNull);
    }
    expect(
      parsePushInput('https://drive.uc.cn/s/abcdef123456@UA=Demo'),
      isNull,
    );
  });

  test('真实 HTTP 中继保留同源清单请求头，跨源分片不携带凭据', () async {
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    final relay = LocalRelay.instance;
    addTearDown(() async {
      client.close(force: true);
      await relay.stop();
      await origin.close(force: true);
      await other.close(force: true);
    });
    final calls = <HttpRequest>[];
    for (final server in [origin, other]) {
      server.listen((req) async {
        calls.add(req);
        final res = req.response;
        if (req.uri.path == '/video.m3u8') {
          res.headers.set('Content-Type', 'application/vnd.apple.mpegurl');
          res.write(
            '#EXTM3U\n#EXTINF:2,\n1.ts\n#EXTINF:2,\nhttp://127.0.0.1:${other.port}/2.ts\n#EXT-X-ENDLIST\n',
          );
        } else {
          res.headers.set('Content-Type', 'video/mp2t');
          res.add([1, 2, 3, 4]);
        }
        await res.close();
      });
    }
    await relay.start(
      fileRoot: '',
      driveTokens: () => {'quark': 'app=test'},
      rules: () => [],
      purifyEnabled: () => false,
    );
    final target = parsePushInput(
      'http://127.0.0.1:${origin.port}/video.m3u8?a=A%2Bb&part=1&part=2'
      '\nUser-Agent: Demo Player\nReferer: https://ref.example.test/\nAuthorization: Bearer sample\nCookie: demo=one',
    )!;
    final media = pushedMedia(target.link, target.headers);
    expect(media.guest, isTrue);
    final route = relay.playUrl(
      media.url,
      headers: media.headers,
      guest: media.guest,
    );
    expect(route, isNot(contains('sample')));
    Future<HttpClientResponse> get(String url) async =>
        (await client.getUrl(Uri.parse(url))).close();
    final text = await (await get(route)).transform(utf8.decoder).join();
    final parts = const LineSplitter()
        .convert(text)
        .where((s) => s.startsWith('http'));
    expect(parts, hasLength(2));
    for (final url in parts) {
      expect(await (await get(url)).expand((e) => e).toList(), [1, 2, 3, 4]);
    }
    expect(calls, hasLength(3));
    expect(calls.first.uri.query, 'a=A%2Bb&part=1&part=2');
    for (final req in calls) {
      expect(req.headers.value('user-agent'), 'Demo Player');
      expect(req.headers.value('referer'), 'https://ref.example.test/');
      final same = req.uri.path != '/2.ts';
      expect(req.headers.value('authorization'), same ? 'Bearer sample' : null);
      expect(req.headers.value('cookie'), same ? 'demo=one' : null);
    }
  });
}
