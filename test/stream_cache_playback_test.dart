import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/download/download_adapters.dart';
import 'package:kniephos/services/download/download_settings.dart';
import 'package:kniephos/services/player/next_episode_preload.dart';
import 'package:kniephos/services/relay/local_relay.dart';
import 'package:kniephos/services/relay/stream_cache_io.dart';

void main() {
  const mb = 1024 * 1024;
  const total = 4 * 1024 * mb;
  final relay = LocalRelay.instance;
  late HttpServer server;
  late Directory dir;
  late String base;
  late HttpClient client;
  late int limit;
  late bool enabled;
  late String member;
  final requests = <String>[];

  Future<void> start() async {
    await relay.start(
      fileRoot: dir.path,
      driveTokens: () => {},
      rules: () => [],
      purifyEnabled: () => false,
      cacheDir: () => dir.path,
      cacheEnabled: () => enabled,
      cacheLimitMb: () => limit,
    );
    relay.cacheOwnerProvider = () => member;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('misa-cache-playback-');
    client = HttpClient()..findProxy = (_) => 'DIRECT';
    limit = 5;
    member = 'member-a';
    enabled = true;
    requests.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final res = req.response;
      final path = req.uri.path;
      final range = req.headers.value('range') ?? '';
      requests.add('$path $range');
      if (path.endsWith('m3u8')) {
        res.headers.set('content-type', 'application/vnd.apple.mpegurl');
        res.write('#EXTM3U\n#EXTINF:4,\nlive.ts\n');
        if (path == '/vod.m3u8') res.write('#EXT-X-ENDLIST\n');
      } else if (path.endsWith('.ts')) {
        res.headers.set('content-type', 'video/mp2t');
        res.contentLength = 4;
        res.add([1, 2, 3, 4]);
      } else {
        final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range)!;
        final first = int.parse(m[1]!);
        final last = int.tryParse(m[2]!) ?? first + 127;
        final size = last - first + 1;
        res.statusCode = 206;
        res.headers.set('content-type', 'video/mp4');
        if (path == '/private.mp4') {
          res.headers.set('cache-control', 'no-store');
        }
        final reported = path == '/broken.mp4' ? first + 1 : first;
        res.headers.set('content-range', 'bytes $reported-$last/$total');
        res.contentLength = size;
        final data = Uint8List(size);
        for (var i = 0; i < size; i++) {
          data[i] = (first + i) % 251;
        }
        res.add(data);
      }
      await res.close();
    });
    await start();
  });

  tearDown(() async {
    client.close(force: true);
    await relay.stop();
    relay.cacheOwnerProvider = null;
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  Future<void> read(String route, int first, int last) async {
    final req = await client.getUrl(Uri.parse(route));
    req.headers.set('range', 'bytes=$first-$last');
    final response = await req.close();
    expect(response.statusCode, 206);
    final data = BytesBuilder(copy: false);
    await for (final chunk in response) {
      data.add(chunk);
    }
    final bytes = data.takeBytes();
    expect(bytes.length, last - first + 1);
    expect(bytes.first, first % 251);
    expect(bytes.last, last % 251);
    if (!route.contains('broken.mp4')) {
      expect(
        response.headers.value('content-range'),
        'bytes $first-$last/$total',
      );
    }
  }

  Future<void> waitForBytes(int bytes) async {
    for (var i = 0; i < 200; i++) {
      if (await relay.streamCacheBytes() == bytes) return;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(await relay.streamCacheBytes(), bytes);
  }

  test('4 GiB 视频只按实际范围滚动缓存，超过 2 GiB 的偏移可回读且不标为完整影片', () async {
    final route = relay.playUrl('$base/movie.mp4');
    await read(route, 0, 4 * mb - 1);
    await waitForBytes(4 * mb);
    await read(route, 320, 511);
    expect(requests, hasLength(1));
    final offset = total - 2 * mb;
    await read(route, offset, total - 1);
    await waitForBytes(2 * mb);
    await read(route, offset + 200, offset + 302);
    expect(requests, hasLength(2));
    final row = (await relay.streamCache!.entries()).single;
    expect(row.convertible, isFalse);
    expect(row.owner, member);
    await relay.stop();
    await start();
    await relay.trimStreamCache();
    await read(relay.playUrl('$base/movie.mp4'), offset + 20, offset + 60);
    expect(requests, hasLength(2));
    await read(relay.playUrl('$base/movie.mp4'), 320, 511);
    expect(requests, hasLength(3));
    await waitForBytes(2 * mb + 192);
  });

  test('一次请求跨越分块边界，完整块和尾块都能独立回读', () async {
    final route = relay.playUrl('$base/split.mp4');
    await read(route, 0, 5 * mb - 1);
    await waitForBytes(5 * mb);
    await read(route, 4 * mb - 128, 4 * mb - 1);
    await read(route, 4 * mb, 4 * mb + 127);
    expect(requests, hasLength(1));
  });

  test('正在读取的条目占满上限时继续播放，读完后可正常淘汰', () async {
    final cache = relay.streamCache!;
    final key = StreamDiskCache.keyOf('reading');
    final writer = await cache.open(
      key,
      contentType: 'video/mp4',
      length: 5 * mb,
    );
    writer!.add(Uint8List(5 * mb));
    await writer.commit();
    await cache.readEntry((await cache.lookup(key))!, () async {
      await read(relay.playUrl('$base/playing.mp4'), 0, 127);
      await cache.trim();
      expect(
        await cache.open(
          StreamDiskCache.keyOf('extra'),
          contentType: 'video/mp4',
          length: 128,
        ),
        isNull,
      );
      expect(await relay.streamCacheBytes(), 5 * mb);
      expect(await cache.lookup(key), isNotNull);
    });
    await read(relay.playUrl('$base/playing.mp4'), 0, 127);
    await waitForBytes(128);
    expect(await cache.lookup(key), isNull);
  });

  test('点播 HLS 预加载的首片只记一次容量，后续普通播放可以回读', () async {
    final preload = NextEpisodePreload();
    addTearDown(preload.cancel);
    final result = await preload.prefetch('$base/vod.m3u8');
    expect(result.firstSegmentFetched, isTrue);
    await waitForBytes(4);
    final route = result.buffer!.segment!;
    final response = await (await client.getUrl(Uri.parse(route))).close();
    expect(await response.expand((chunk) => chunk).toList(), [1, 2, 3, 4]);
    expect(requests, hasLength(2));
    expect(await relay.streamCacheEntryCount(), 1);
  });

  test('预加载和当前影片共用容量，直链切集从磁盘交接，后续区间仍走中继', () async {
    await read(relay.playUrl('$base/movie.mp4'), 0, 2 * mb - 1);
    await waitForBytes(2 * mb);
    final prefetch = PrefetchController(
      settings: const PrefetchSettings(mode: PrefetchMode.next),
    );
    addTearDown(prefetch.dispose);
    const work = 'series|line';
    const token = 'S-E2';
    final raw = '$base/next.mp4';
    prefetch.startEpisode(workId: work, episodeToken: 'S-E1');
    final outcome = await prefetch.prefetchOne(
      target: PrefetchEpisodeTarget(
        workId: work,
        episodeToken: token,
        url: raw,
      ),
      env: const PrefetchEnvironment(
        isPlaying: true,
        isStalled: false,
        memberAllowed: true,
        platformSupportsPrefetch: true,
        networkType: 'wifi',
        freeBytes: 128 * mb,
        trafficUsedBytes: 0,
        activeWorkId: work,
        activeEpisodeToken: 'S-E1',
      ),
      nextIndex: 1,
      episodeCount: 2,
    );
    expect(outcome.ok, isTrue);
    expect(await relay.streamCacheBytes(), 4 * mb);
    final next = prefetch.playbackUrl(
      workId: work,
      episodeToken: token,
      rawUrl: raw,
      sourceUrl: relay.playUrl(raw),
    );
    expect(next, contains('warm='));
    await read(next, 0, 127);
    expect(requests, hasLength(2));
    await read(next, 4 * mb, 4 * mb + 127);
    expect(requests, hasLength(3));
    await waitForBytes(4 * mb + 128);
    await relay.clearStreamCache();
    await read(next, 0, 127);
    expect(requests, hasLength(4));
    await waitForBytes(128);
  });

  test('直播、no-store、错误区间和关闭开关不落盘，换成员或鉴权头不能读到旧数据', () async {
    for (final name in ['private', 'broken']) {
      await read(relay.playUrl('$base/$name.mp4'), 0, 127);
    }
    final playlist = await (await client.getUrl(
      Uri.parse(relay.playUrl('$base/live.m3u8')),
    )).close();
    final segment = String.fromCharCodes(
      await playlist.expand((e) => e).toList(),
    ).trim().split('\n').last;
    for (var i = 0; i < 2; i++) {
      await (await (await client.getUrl(
        Uri.parse(segment),
      )).close()).drain<void>();
    }
    expect(requests.where((e) => e.startsWith('/live.ts')), hasLength(2));
    enabled = false;
    final url = '$base/video.mp4';
    await read(relay.playUrl(url), 0, 127);
    expect(await relay.streamCacheBytes(), 0);
    enabled = true;
    await read(relay.playUrl(url), 0, 127);
    await waitForBytes(128);
    member = 'member-b';
    await read(relay.playUrl(url), 0, 127);
    await waitForBytes(256);
    await read(
      relay.playUrl(url, headers: const {'Authorization': 'scope-b'}),
      0,
      127,
    );
    await waitForBytes(384);
    expect(requests.where((e) => e.startsWith('/video.mp4')), hasLength(4));
  });

  test('下次启动按新上限清理，保留项与下载目录不动', () async {
    final cache = relay.streamCache!;
    final key = StreamDiskCache.keyOf('keep');
    final writer = await cache.open(key, contentType: 'video/mp4', length: mb);
    writer!.add(Uint8List(mb));
    await writer.commit();
    expect(await cache.retainKey(key), isTrue);
    final folder = await Directory('${dir.path}/downloads').create();
    final download = await File('${folder.path}/movie.mp4')
        .writeAsBytes([1, 2, 3]);
    await read(relay.playUrl('$base/m.mp4'), 0, 2 * mb - 1);
    await waitForBytes(3 * mb);
    await relay.stop();
    limit = 1;
    await start();
    await relay.trimStreamCache();
    expect(await relay.streamCacheBytes(), mb);
    expect((await relay.streamCache!.lookup(key))!.retained, isTrue);
    expect(await download.readAsBytes(), [1, 2, 3]);
  });
}
