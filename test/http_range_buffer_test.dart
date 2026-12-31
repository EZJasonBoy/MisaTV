import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/relay/local_relay.dart';

void main() {
  group('fixed', () => runRangeTests(false));
  group('adaptive', () => runRangeTests(true));
}

void runRangeTests(bool adaptive) {
  const unit = 1048576;
  const probe = 65536;
  late Completer<void> releaseSlowBlock, fourthStarted;
  final movie = Uint8List(5 * unit + 187);
  for (var i = 0; i < movie.length; i++) {
    movie[i] = (i * 7 + i ~/ unit) % 251;
  }
  final relay = LocalRelay.instance;
  late HttpServer upstream;
  late HttpClient client;
  late Directory tmp;
  late String base;
  var active = 0, peak = 0, hits = 0, badAuth = 0;
  final ranges = <String>[];
  late Completer<void> rejected;
  var enable = true;
  var owner = 'first';
  String bind(
    String url, {
    bool ephemeral = false,
    Map<String, String> headers = const {},
  }) => relay.bindVod(
    url,
    ephemeral: ephemeral,
    headers: headers,
    bufferAhead: adaptive ? () => null : null,
  );
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('misa-range-');
    client = HttpClient();
    ranges.clear();
    releaseSlowBlock = Completer<void>();
    fourthStarted = Completer<void>();
    rejected = Completer<void>();
    enable = true;
    owner = 'first';
    active = peak = hits = badAuth = 0;
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${upstream.port}';
    await relay.start(
      fileRoot: tmp.path,
      driveTokens: () => {},
      rules: () => [],
      purifyEnabled: () => false,
      cacheDir: () => tmp.path,
      cacheEnabled: () => enable,
    );
    relay.cacheOwnerProvider = () => owner;
    upstream.listen((req) async {
      final kind = req.uri.path;
      final res = req.response;
      hits++;
      if (kind == '/auth' &&
          req.headers.value('Authorization') != 'Bearer fixture') {
        badAuth++;
      }
      if (kind == '/conditional' &&
          req.headers.value('if-none-match') == '"v1"') {
        res.statusCode = 304;
        await res.close();
        return;
      }
      if (kind == '/hls' || kind == '/dash') {
        res.headers.set(
          'content-type',
          kind == '/hls'
              ? 'application/vnd.apple.mpegurl'
              : 'application/dash+xml',
        );
        res.write(
          kind == '/hls'
              ? '#EXTM3U\n#EXTINF:5,\ns1.ts\n#EXT-X-ENDLIST\n'
              : '<MPD><BaseURL>https://cdn.invalid/v</BaseURL></MPD>',
        );
        await res.close();
        return;
      }
      res.headers.set('content-type', 'video/mp4');
      if (kind == '/nostore') {
        res.headers.set('Cache-Control', 'private, no-store');
      }
      if (kind == '/nocache') res.headers.set('cache-control', 'no-cache');
      if (kind == '/two' && active >= 2) {
        res.statusCode = 429;
        res.headers.set('retry-after', '1');
        await res.close();
        return;
      }
      if (kind == '/throttle' &&
          req.headers.value('range') != 'bytes=0-65535') {
        if (!rejected.isCompleted) rejected.complete();
        ranges.add(req.headers.value('range')!);
        res.statusCode = 429;
        res.headers.set('retry-after', '1');
        await res.close();
        return;
      }
      if (kind == '/ignore') res.headers.set('Accept-Ranges', 'bytes');
      final range = req.headers.value('range') ?? '';
      ranges.add(range);
      final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
      int start = 0, last = movie.length - 1;
      if (m != null && kind != '/ignore') {
        start = int.parse(m[1]!);
        last = (int.tryParse(m[2]!) ?? last).clamp(0, last);
        res.statusCode = 206;
        if (kind == '/wrong' && range == 'bytes=0-65535') {
          res.headers.set('content-range', 'bytes 1-65536/${movie.length}');
        } else {
          res.headers.set(
            'content-range',
            'bytes $start-$last/${movie.length}',
          );
        }
      }
      if (kind != '/untagged') {
        res.headers.set(
          'ETag',
          kind == '/changed' && start > 0 ? '"v2"' : '"v1"',
        );
      }
      res.contentLength = last - start + 1;
      active++;
      if (active > peak) peak = active;
      try {
        if (kind == '/out-of-order') {
          if (start == probe) await releaseSlowBlock.future;
          if (start == 3 * unit && !fourthStarted.isCompleted) {
            fourthStarted.complete();
          }
        }
        await Future.delayed(const Duration(milliseconds: 55));
        if (req.method != 'HEAD') {
          res.add(Uint8List.sublistView(movie, start, last + 1));
        }
        await res.close();
      } on IOException {
        /* expected during cancellation */
      } finally {
        active--;
      }
    });
  });
  tearDown(() async {
    client.close(force: true);
    await relay.stop();
    relay.cacheOwnerProvider = null;
    await upstream.close(force: true);
    await Future.delayed(const Duration(milliseconds: 80));
    await tmp.delete(recursive: true);
  });
  Future<({int status, Uint8List data})> fetch(
    String url, [
    String? range,
    String method = 'GET',
  ]) async {
    final req = await client.openUrl(method, Uri.parse(url));
    if (range != null) req.headers.set('Range', range);
    final result = await req.close().timeout(const Duration(seconds: 8));
    final b = BytesBuilder(copy: false);
    await for (final c in result) {
      b.add(c);
    }
    return (status: result.statusCode, data: b.takeBytes());
  }

  test('无扩展名、无 Accept-Ranges 的普通 HTTP 视频可并发，上游原转发与新路径内容一致', () async {
    final original = relay.playUrl('$base/media');
    enable = false;
    final one = await fetch(original);
    enable = true;
    expect(one.status, 200);
    final url = bind(original);
    expect(Uri.parse(url).path, '/play');
    final result = await fetch(url);
    expect(result.status, 200);
    expect(listEquals(result.data, one.data), isTrue);
    expect(peak, 3);
    await relay.trimStreamCache();
    expect(await relay.streamCacheBytes(), movie.length);
    expect(
      (await fetch(url, 'bytes=1048573-1048583')).data,
      orderedEquals(movie.sublist(1048573, 1048584)),
    );
    expect(
      (await fetch(url, 'bytes=-9')).data,
      orderedEquals(movie.sublist(movie.length - 9)),
    );
    expect((await fetch(url, 'bytes=${movie.length}-')).status, 416);
    final count = hits;
    final second = bind(original);
    final cached = await fetch(second, 'bytes=1048576-1048600');
    expect(cached.data, orderedEquals(movie.sublist(unit, unit + 25)));
    expect(ranges.last, 'bytes=0-65535');
    expect(hits, count + 1);
    relay.releaseVod(url);
    expect((await fetch(url)).status, 403);
  });
  test('HTTP 200 即使声明支持 Range 也只转发一次', () async {
    final url = bind('$base/ignore');
    final result = await fetch(url);
    expect(hits, 1);
    expect(result.status, 200);
    expect(listEquals(result.data, movie), isTrue);
  });
  test('错误 Content-Range 放弃并发，走原始 GET', () async {
    final url = bind('$base/wrong');
    expect(listEquals((await fetch(url)).data, movie), isTrue);
    expect(ranges, ['bytes=0-65535', '']);
  });
  for (final kind in ['nostore', 'nocache', 'disabled']) {
    test('$kind 下不写盘', () async {
      enable = kind != 'disabled';
      final url = bind('$base/$kind');
      expect(listEquals((await fetch(url)).data, movie), isTrue);
      expect(await relay.streamCacheBytes(), 0);
      expect(peak, kind == 'disabled' ? 3 : 1);
    });
  }
  for (final kind in ['hls', 'dash']) {
    test('无后缀 $kind 清单按响应类型进入原流程', () async {
      final url = bind('$base/$kind');
      final r = await fetch(url);
      expect(
        utf8.decode(r.data),
        contains(kind == 'hls' ? '#EXTM3U' : '<MPD>'),
      );
      expect(hits, 1);
      expect(await relay.streamCacheBytes(), 0);
    });
  }
  test('授权头只送往上游，成员切换后旧链接拒绝读取，HEAD 不预读', () async {
    final url = bind(
      '$base/auth',
      headers: {'Authorization': 'Bearer fixture'},
    );
    expect(url, isNot(contains('fixture')));
    expect((await fetch(url, null, 'HEAD')).status, 200);
    expect(hits, 1);
    await fetch(url);
    expect(badAuth, 0);
    owner = 'next';
    expect((await fetch(url)).status, 403);
  });
  test('并发的短区间请求共享同一首块，不额外预读，重复读取走内存', () async {
    final url = bind('$base/media');
    enable = false;
    final replies = await Future.wait([
      fetch(url, 'bytes=0-31'),
      fetch(url, 'bytes=32-63'),
    ]);
    expect(replies[0].data, orderedEquals(movie.sublist(0, 32)));
    expect(replies[1].data, orderedEquals(movie.sublist(32, 64)));
    expect((await fetch(url, 'bytes=0-31')).status, 206);
    expect(ranges, ['bytes=0-65535']);
    relay.releaseVod(url);
    expect((await fetch(url)).status, 403);
  });

  test('探测段直接交付，跨过 64 KiB 时只补齐首个 MiB 的剩余部分', () async {
    final url = bind('$base/media');
    final r = await fetch(url, 'bytes=65533-65538');
    expect(r.data, orderedEquals(movie.sublist(probe - 3, probe + 3)));
    expect(ranges, ['bytes=0-65535', 'bytes=65536-1048575']);
    expect((await fetch(url, 'bytes=65536-65536')).data, [movie[probe]]);
    expect(hits, 2);
  });

  test('首个余段阻塞时其他下载完成立即补位，按原顺序向播放器交付', () async {
    enable = false;
    final url = bind('$base/out-of-order');
    final result = fetch(url);
    try {
      await fourthStarted.future.timeout(const Duration(seconds: 4));
      expect(peak, 3);
    } finally {
      releaseSlowBlock.complete();
    }
    expect(listEquals((await result).data, movie), isTrue);
    expect(peak, 3);
    expect(ranges, hasLength(7));
    expect(ranges.toSet(), hasLength(7));
  });

  test('会话释放后清缓存等待在途写入，不留下迟到的分块', () async {
    final url = bind('$base/media');
    final r = await fetch(url, 'bytes=0-1048575');
    expect(listEquals(r.data, movie.sublist(0, unit)), isTrue);
    relay.releaseVod(url);
    await relay.clearStreamCache();
    await relay.trimStreamCache(rescan: true);
    expect(await relay.streamCacheBytes(), 0);
  });

  test('条件请求尊重上游的 304，不预读', () async {
    final url = bind('$base/conditional');
    final req = await client.getUrl(Uri.parse(url));
    req.headers.set('If-None-Match', '"v1"');
    final result = await req.close();
    expect(result.statusCode, 304);
    await result.drain<void>();
    expect(hits, 1);
  });

  test('预读期间 ETag 改变时丢弃旧版本，后续 GET 恢复原始转发', () async {
    final url = bind('$base/changed');
    final result = await fetch(url, 'bytes=0-4095');
    expect(listEquals(result.data, movie.sublist(0, 4096)), isTrue);
    // 第二块返回不同 ETag，不能把新内容当作原资源的区间交给播放器。
    final seek = await fetch(url, 'bytes=1048576-1048600');
    expect(seek.status, 206);
    expect(seek.data, orderedEquals(movie.sublist(unit, unit + 25)));
    expect(ranges.last, 'bytes=1048576-1048600');
    await relay.trimStreamCache();
    expect(await relay.streamCacheBytes(), probe);
    expect(listEquals((await fetch(url)).data, movie), isTrue);
  });

  test('拖动到同一区间只回源一次，释放会话后旧地址失效', () async {
    final url = bind('$base/media');
    await fetch(url, 'bytes=0-15');
    final seeks = await Future.wait([
      fetch(url, 'bytes=3145728-3145827'),
      fetch(url, 'bytes=3145760-3145830'),
    ]);
    expect(
      seeks.first.data,
      orderedEquals(movie.sublist(3 * unit, 3 * unit + 100)),
    );
    expect(
      seeks.last.data,
      orderedEquals(movie.sublist(3 * unit + 32, 3 * unit + 103)),
    );
    expect(ranges, ['bytes=0-65535', 'bytes=3145728-4194303']);
    relay.releaseVod(url);
    expect((await fetch(url)).status, 403);
  });

  test('没有强校验标识时不跨会话复用磁盘分块', () async {
    for (var i = 0; i < 2; i++) {
      final url = bind('$base/untagged');
      final r = await fetch(url, 'bytes=1048576-1048600');
      expect(r.data, orderedEquals(movie.sublist(unit, unit + 25)));
      relay.releaseVod(url);
    }
    expect(
      ranges.where((range) => range == 'bytes=1048576-2097151'),
      hasLength(2),
    );
  });

  test('传输中切集立即关闭预读，旧地址不可重试', () async {
    final url = bind('$base/media');
    final response = await (await client.getUrl(Uri.parse(url))).close();
    final bytes = BytesBuilder(copy: false);
    try {
      await for (final chunk in response) {
        if (bytes.isEmpty) relay.releaseVod(url);
        bytes.add(chunk);
      }
    } on IOException {
      // 未传完声明的 Content-Length 时客户端会报告连接关闭。
    }
    expect(bytes.length, inInclusiveRange(1, probe));
    expect((await fetch(url)).status, 403);
    expect(hits, lessThanOrEqualTo(4));
    expect(relay.activePlaySessions, 0);
  });

  test('连续传输中资源变化时不拼接下一块', () async {
    final url = bind('$base/changed');
    final response = await (await client.getUrl(Uri.parse(url))).close();
    final bytes = BytesBuilder(copy: false);
    try {
      await for (final chunk in response) {
        bytes.add(chunk);
      }
    } on IOException {
      // 当前响应被截断，下次请求由原中继接管。
    }
    expect(listEquals(bytes.takeBytes(), movie.sublist(0, probe)), isTrue);
    expect(listEquals((await fetch(url)).data, movie), isTrue);
  });

  test('不接管直播、无痕直链或其他协议', () async {
    expect(bind('rtsp://example.invalid/v'), 'rtsp://example.invalid/v');
    expect(bind('$base/media', ephemeral: true), '$base/media');
    final live = await LocalRelay.forLive(HttpClient());
    try {
      expect(live.bindVod('$base/media'), '$base/media');
    } finally {
      await live.stop();
    }
  });

  test('只统计真实重复读取，落盘完成后计入写入量，释放后停止采样', () async {
    final url = bind('$base/media');
    final response = await fetch(url);
    expect(listEquals(response.data, movie), isTrue);
    await relay.trimStreamCache();
    final t = relay.vodTransfer(url)!;
    expect(t.networkBytes, movie.length);
    expect(t.storedBytes, movie.length);
    expect(t.memoryHits, 0);
    expect(t.diskHits, 0);
    expect(t.active, 0);
    expect(t.peak, 3);
    await fetch(url, 'bytes=10-15');
    expect(t.memoryHits, 1);
    relay.releaseVod(url);
    expect(relay.vodTransfer(url), isNull);
    final second = bind('$base/media');
    await fetch(second, 'bytes=1048576-1048577');
    expect(relay.vodTransfer(second)?.diskHits, 1);
  });
  if (!adaptive) return;
  test('切集只复用同源同账户的限流结果，清空后恢复探测', () async {
    enable = false;
    Future<int> run(String url) async {
      peak = 0;
      final session = relay.bindVod(url, bufferAhead: () => 0);
      expect(listEquals((await fetch(session)).data, movie), isTrue);
      relay.releaseVod(session);
      return peak;
    }

    expect(await run('$base/two?sig=a'), 2);
    expect(await run('$base/ep2?sig=b'), 2);
    owner = 'other';
    expect(await run('$base/ep3?sig=c'), 3);
    owner = 'first';
    expect(await run('$base/ep4?sig=d'), 2);
    relay.resetRangeHistory();
    expect(await run('$base/ep5?sig=e'), 3);
  });
  test('释放会话中止 Retry-After 等待，不再请求后续分块', () async {
    final url = bind('$base/throttle');
    final result = fetch(url).then((_) => true, onError: (Object _) => false);
    await rejected.future.timeout(const Duration(seconds: 3));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    relay.releaseVod(url);
    expect(await result.timeout(const Duration(milliseconds: 700)), false);
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    // 另一条起始请求可能在释放后才到达，但不应重试或补新块。
    expect(ranges.first, 'bytes=0-65535');
    expect(ranges.skip(1), isNotEmpty);
    expect(
      ranges.skip(1),
      everyElement(isIn(['bytes=65536-1048575', 'bytes=1048576-2097151'])),
    );
    expect(ranges.toSet().length, ranges.length);
    expect((await fetch(url)).status, 403);
  });
  test('持续限流时重试有上限，避免忙循环', () async {
    final url = bind('$base/throttle');
    final result = await fetch(url)
        .then((_) => true, onError: (Object _) => false);
    expect(result, isFalse);
    expect(hits, inInclusiveRange(4, 7));
  });
}
