import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/download/download_adapters.dart';
import 'package:kniephos/services/download/download_file_ops.dart';
import 'package:kniephos/services/download/download_settings.dart';
import 'package:kniephos/services/player/next_episode_preload.dart';
import 'package:kniephos/services/player/preload_network_stub.dart'
    if (dart.library.ffi) 'package:kniephos/services/player/preload_network.dart';
import 'package:kniephos/services/relay/local_relay.dart';

void main() {
  test('Windows 在缓存目录尚未创建时也能读取所在卷的可用空间', () async {
    final free = await freeDiskBytes(
      '${Directory.systemTemp.path}/missing/${DateTime.now().microsecondsSinceEpoch}',
    );
    expect(free, greaterThan(0));
    expect(prefetchNetworkType(), isIn(['wifi', 'ethernet', 'unknown']));
  }, testOn: 'windows');

  late HttpServer server;
  late String base;
  late HttpClient client;
  final relay = LocalRelay.instance;
  late PrefetchController controller;
  final requests = <String>[];
  const work = 'work|line1';
  const episode = 'S-E2';
  const env = PrefetchEnvironment(
    isPlaying: true,
    isStalled: false,
    memberAllowed: true,
    platformSupportsPrefetch: true,
    networkType: 'wifi',
    freeBytes: 128 << 20,
    trafficUsedBytes: 0,
    activeWorkId: work,
    activeEpisodeToken: 'S-E1',
  );

  Future<List<int>> read(String url, [String? range]) async {
    final request = await client.getUrl(Uri.parse(url));
    if (range != null) request.headers.set('range', range);
    final res = await request.close();
    expect(res.statusCode, range == null ? 200 : 206);
    return res.expand((b) => b).toList();
  }

  Future<void> prepare(String url, {String? currentChunk}) async {
    controller.startEpisode(workId: work, episodeToken: 'S-E1');
    final result = await controller.prefetchOne(
      target: PrefetchEpisodeTarget(
        workId: work,
        episodeToken: episode,
        url: url,
        currentChunk: currentChunk,
      ),
      env: env,
      nextIndex: 1,
      episodeCount: 2,
    );
    expect(result.ok, true, reason: result.failure);
    controller.cancel(); // 播放页切集时取消尚未完成的任务
  }

  String switchTo(String raw, String source, {String id = work}) =>
      controller.playbackUrl(
        workId: id,
        episodeToken: episode,
        rawUrl: raw,
        sourceUrl: source,
      );

  group('关闭边播磁盘缓存时的真实 HTTP 交接', () {
    setUp(() async {
      requests.clear();
      controller = PrefetchController(
        settings: const PrefetchSettings(mode: PrefetchMode.next),
      );
      client = HttpClient()..findProxy = (_) => 'DIRECT';
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      base = 'http://127.0.0.1:${server.port}';
      await relay.start(
        fileRoot: '',
        driveTokens: () => {},
        rules: () => [],
        purifyEnabled: () => false,
        cacheEnabled: () => false,
      );
      server.listen((request) async {
        final res = request.response;
        final path = request.uri.path;
        final range = request.headers.value('range') ?? '';
        requests.add('$path $range');
        if (path.endsWith('.m3u8')) {
          res.headers.set('content-type', 'application/vnd.apple.mpegurl');
          res.write(
            '#EXTM3U\n#EXTINF:2,\n1.ts\n#EXTINF:2,\n2.ts\n#EXT-X-ENDLIST\n',
          );
        } else if (path.endsWith('.ts')) {
          res.headers.set('content-type', 'video/mp2t');
          res.add(path == '/1.ts' ? [1, 2, 3, 4] : [5, 6, 7, 8]);
        } else {
          final start = range.startsWith('bytes=4-') ? 4 : 0;
          res.statusCode = 206;
          res.headers.set('Content-Type', 'video/mp4');
          res.headers.set('Content-Range', 'bytes $start-${start + 3}/8');
          res.contentLength = 4;
          res.add(start == 0 ? [1, 2, 3, 4] : [5, 6, 7, 8]);
        }
        await res.close();
      });
    });
    tearDown(() async {
      controller.dispose();
      client.close(force: true);
      await relay.stop();
      await server.close(force: true);
    });

    test('HLS 播放清单和首片均不重复回源，下一片仍可读取', () async {
      final raw = '$base/e2.m3u8';
      await prepare(raw);
      final source = relay.playUrl(raw);
      expect(switchTo(raw, source, id: 'work|line2'), source);
      final url = switchTo(raw, source);
      expect(url, isNot(source));
      final manifest = utf8.decode(await read(url));
      final lines = const LineSplitter()
          .convert(manifest)
          .where((s) => s.startsWith('http'))
          .toList();
      expect(await read(lines.first, 'bytes=0-'), [1, 2, 3, 4]);
      expect(await read(lines.first, 'bytes=1-2'), [2, 3]);
      expect(requests, ['/e2.m3u8 ', '/1.ts ']);
      expect(controller.servedBytes, greaterThan(6));
      expect(await read(lines.last), [5, 6, 7, 8]);
      expect(requests.last, '/2.ts ');
    });

    for (final path in ['movie.mp4', 'chunk?id=b&sign=a/b+c=']) {
      test('$path 使用已缓存的开头，再从原服务续读', () async {
        final raw = '$base/$path';
        await prepare(
          raw,
          currentChunk: path.startsWith('chunk') ? '$base/chunk?id=a' : null,
        );
        final url = switchTo(raw, raw);
        expect(url, isNot(raw));
        expect(await read(url, 'bytes=0-'), [1, 2, 3, 4]);
        expect(controller.servedBytes, 4);
        expect(requests, hasLength(1));
        expect(await read(url, 'bytes=4-'), [5, 6, 7, 8]);
        expect(requests, hasLength(2));
        expect(requests.last, endsWith('bytes=4-'));
      });
    }

    test('地址变化时回退到实际播放地址', () async {
      final raw = '$base/movie.mp4?sign=one';
      await prepare(raw);
      final changed = '$base/movie.mp4?sign=two';
      expect(switchTo(raw, changed), changed);
      expect(controller.servedBytes, 0);
    });

    test('退出后旧的预取地址不再读取媒体或请求源站', () async {
      final raw = '$base/movie.mp4';
      await prepare(raw);
      final url = switchTo(raw, raw);
      expect(url, isNot(raw));
      controller.dispose();
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set('range', 'bytes=0-');
      final res = await req.close();
      expect(res.statusCode, HttpStatus.gone);
      await res.drain<void>();
      expect(requests, hasLength(1));
    });

    test('关闭预取后丢弃已经就绪的开头', () async {
      final raw = '$base/movie.mp4';
      await prepare(raw);
      controller.updateSettings(const PrefetchSettings(mode: PrefetchMode.off));
      expect(switchTo(raw, raw), raw);
    });
  });
}
