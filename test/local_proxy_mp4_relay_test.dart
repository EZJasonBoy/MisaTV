import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/relay/local_relay.dart';
import 'package:kniephos/state/app_state.dart';

import 'misa_06_02/support.dart' show buildTestApp;

void main() {
  const tail = 1564838796;
  const total = tail + 40;
  const mib = 1024 * 1024;
  const from = tail - 2 * mib;
  final relay = LocalRelay.instance;
  late AppState app;
  late Directory temp;
  late HttpServer source;
  late HttpClient client;
  final requests = <String?>[];
  final stalled = <Socket>[];
  var cache = true;

  setUpAll(() async {
    app = await buildTestApp();
    temp = await Directory.systemTemp.createTemp('misa-proxy-mp4-');
    source = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    await relay.start(
      fileRoot: temp.path,
      driveTokens: () => const {'quark': 'account=private'},
      rules: () => const [],
      purifyEnabled: () => false,
      cacheDir: () => temp.path,
      cacheEnabled: () => cache,
      jvmProxyPort: () => source.port,
    );
    source.listen((req) async {
      final res = req.response;
      final range = req.headers.value('range');
      requests.add(range);
      expect(req.headers.value('cookie'), isNull);
      expect(req.uri.queryParameters['id'], '17');
      final name = req.uri.pathSegments.last;
      if (name == 'held.mp4' && requests.length == 1) {
        final socket = await res.detachSocket(writeHeaders: false);
        stalled.add(socket);
        socket.write(
          'HTTP/1.1 206 Partial Content\r\n'
          'Content-Range: bytes 0-${mib - 1}/$total\r\n'
          'Content-Length: $mib\r\n\r\n',
        );
        socket.add(Uint8List(32 * 1024));
        await socket.flush();
        return;
      }
      if (name == 'stalled.mp4') {
        // 只发头，不传正文。中继若尝试排空响应再重试，请求必然超时。
        final socket = await res.detachSocket(writeHeaders: false);
        stalled.add(socket);
        socket.write('HTTP/1.1 200 OK\r\nContent-Length: $total\r\n\r\n');
        await socket.flush();
        return;
      }
      if (name == 'conditional.mp4') {
        expect(req.headers.value('if-range'), '"current"');
      }
      final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range ?? '');
      final start = int.tryParse(match?[1] ?? '') ?? 0;
      final end = min(total - 1, int.tryParse(match?[2] ?? '') ?? total - 1);
      res.headers.set('Content-Type', 'video/mp4');
      // 模拟只支持有界请求的代理，及忽略 Range、错误地从零开始的代理。
      if (name.startsWith('capped')) {
        // 单次同意最多 1 MiB，后续请求仍需从上一次实际返回的终点接着读。
        final first = name == 'capped-gap.mp4' && start > from
            ? start + 1
            : start;
        final last = min(end, first + mib - 1);
        final size = name == 'capped-size.mp4' && start > from
            ? total + 1
            : total;
        res.statusCode = 206;
        res.headers.set('Content-Range', 'bytes $first-$last/$size');
        res.contentLength = last - first + 1;
        res.add(
          Uint8List(res.contentLength)
            ..first = first % 251
            ..last = last % 251,
        );
      } else if (name == 'ignored.mp4' ||
          (name == 'bounded.mp4' && (match == null || match[2]!.isEmpty))) {
        res.contentLength = 4;
        res.add([0, 1, 2, 3]);
      } else if (name == 'wrong.mp4' ||
          (name == 'retry.mp4' && requests.length == 1)) {
        res.statusCode = 206;
        res.headers.set('Content-Range', 'bytes 0-3/$total');
        res.contentLength = 4;
        res.add([0, 1, 2, 3]);
      } else {
        res.statusCode = 206;
        res.headers.set('Content-Range', 'bytes $start-$end/$total');
        res.contentLength = end - start + 1;
        if (res.contentLength > 8 * 1024 * 1024) {
          fail('不应从头读取整个文件');
        }
        res.add(Uint8List(res.contentLength)..first = start % 256);
      }
      await res.close();
    });
  });
  setUp(() {
    client = HttpClient();
    cache = true;
    requests.clear();
  });
  tearDown(() {
    for (final socket in stalled) {
      socket.destroy();
    }
    stalled.clear();
    client.close(force: true);
  });
  tearDownAll(() async {
    await relay.stop();
    await source.close(force: true);
    await temp.delete(recursive: true);
  });

  String target(String name) =>
      'http://127.0.0.1:${source.port}/proxy/play/site/$name.mp4?id=17';

  Uri prepare(String name) => Uri.parse(
    app
        .preparePlay(
          PlayResult(url: target(name), flag: '夸克网盘'),
          forceRelay: true,
        )
        .url,
  );

  Future<HttpClientResponse> read(Uri uri, String range) async {
    final req = await client.getUrl(uri);
    req.headers.set('range', range);
    return req.close().timeout(const Duration(seconds: 4));
  }

  test('本机 /proxy/play MP4 不重复中继，不注入网盘账号', () {
    final uri = prepare('route');
    expect(uri.port, relay.port);
    expect(uri.path, '/play');
    expect(uri.queryParameters['url'], target('route'));
    expect(uri.queryParameters.containsKey('ck'), isFalse);
    expect(
      app.preparePlay(PlayResult(url: target('route'))).url,
      target('route'),
    );
    for (final url in [
      '${relay.baseUrl}/proxy/play/site/E17.mp4',
      'http://localhost:${relay.port}/proxy/play/site/E17.mp4',
      'http://127.0.0.1:${source.port}/chunk?file=E17.mp4',
      'http://127.0.0.1:${source.port}/proxy/play/site/E17.m3u8',
    ]) {
      expect(app.preparePlay(PlayResult(url: url), forceRelay: true).url, url);
    }
  });

  test('头部探测后跳到大文件尾部，保留真实总长、起点和区间字节', () async {
    final uri = prepare('bounded');
    final first = await read(uri, 'bytes=0-');
    expect(first.statusCode, 206);
    expect(first.contentLength, total);
    expect(first.headers.value('accept-ranges'), 'bytes');
    expect(first.headers.value('content-range'), 'bytes 0-${total - 1}/$total');
    await first.first;
    final last = await read(uri, 'bytes=$tail-');
    expect(last.statusCode, 206);
    expect(last.contentLength, 40);
    expect(
      last.headers.value('content-range'),
      'bytes $tail-${total - 1}/$total',
    );
    expect(await last.expand((e) => e).first, tail % 256);
    expect(requests.first, 'bytes=0-1048575');
    expect(requests, contains('bytes=$tail-${total - 1}'));
  });

  test('本机 JVM 路由也使用有界请求并保留原始路径及参数', () async {
    final uri = Uri.parse(
      '${relay.baseUrl}/proxy/play/site/bounded.mp4?id=17&ck=quark',
    );
    final last = await read(uri, 'bytes=$tail-');
    expect(last.statusCode, 206);
    expect(last.contentLength, 40);
    expect(await last.expand((e) => e).first, tail % 256);
  });

  test('JVM 切片释放和主动重播都使用播放器实际获得的地址', () async {
    final uri = Uri.parse('${relay.baseUrl}/proxy/play/site/held.mp4?id=17');
    final first = await read(uri, 'bytes=0-');
    final cancelled = expectLater(
      first.drain<void>(),
      throwsA(isA<HttpException>()),
    );
    expect(relay.releasePlaySessions(), greaterThanOrEqualTo(1));
    await cancelled;
    final dead = await read(uri, 'bytes=$tail-');
    expect(dead.statusCode, 410);
    await dead.drain<void>();
    expect(requests, hasLength(1));
    relay.revivePlayTarget(uri.toString());
    final last = await read(uri, 'bytes=$tail-');
    expect(last.statusCode, 206);
    expect(last.contentLength, 40);
    expect(await last.expand((e) => e).first, tail % 256);
  });

  test('代理首次给错偏移时重试一次，只交付匹配的 206', () async {
    cache = false;
    final last = await read(prepare('retry'), 'bytes=$tail-');
    expect(last.statusCode, 206);
    expect(last.contentLength, 40);
    expect(await last.expand((e) => e).first, tail % 256);
    expect(requests, hasLength(2));
  });

  test('本机代理限制每次 1 MiB，连续 206 按实际片长拼接到文件尾', () async {
    final response = await read(prepare('capped'), 'bytes=$from-');
    expect(response.contentLength, total - from);
    final data = await response.fold(BytesBuilder(), (b, c) => b..add(c));
    final bytes = data.takeBytes();
    expect(bytes.length, total - from);
    for (final i in [0, mib - 1, mib, 2 * mib - 1, 2 * mib, bytes.length - 1]) {
      expect(bytes[i], (from + i) % 251);
    }
    expect(requests, [
      'bytes=$from-${from + 8 * mib - 1}',
      'bytes=${from + mib}-${total - 1}',
      'bytes=$tail-${total - 1}',
    ]);
  });

  for (final mode in ['gap', 'size']) {
    test('续拼短片拒绝偏移断层或文件总长变化 $mode', () async {
      final response = await read(prepare('capped-$mode'), 'bytes=$from-');
      await expectLater(
        response.drain<void>().timeout(const Duration(seconds: 4)),
        throwsA(isA<HttpException>()),
      );
      expect(requests, hasLength(2));
    });
  }

  test('播放器的条件请求覆盖旧探测头，保留原始区间', () async {
    final play = app.preparePlay(
      PlayResult(
        url: target('conditional'),
        headers: const {'Range': 'bytes=0-1023', 'If-Range': '"old"'},
      ),
      forceRelay: true,
    );
    final request = await client.getUrl(Uri.parse(play.url));
    request.headers.set('Range', 'bytes=$tail-');
    request.headers.set('If-Range', '"current"');
    final response = await request.close();
    expect(response.statusCode, 206);
    expect(response.contentLength, 40);
    await response.drain<void>();
    expect(requests, ['bytes=$tail-']);
  });

  test('If-Range 允许上游回整片 200，但不接受错位的 206', () async {
    for (final name in ['ignored', 'wrong']) {
      final request = await client.getUrl(prepare(name));
      request.headers.set('Range', 'bytes=$tail-');
      request.headers.set('If-Range', '"v1"');
      final response = await request.close();
      expect(response.statusCode, name == 'ignored' ? 200 : 502);
      await response.drain<void>();
    }
  });

  for (final name in ['wrong', 'ignored', 'stalled']) {
    test('拒绝非零请求返回的错误偏移或整片响应 $name', () async {
      final last = await read(prepare(name), 'bytes=$tail-');
      expect(last.statusCode, 502);
      expect(last.headers.value('content-range'), isNull);
      await last.drain<void>();
      expect(requests.length, lessThanOrEqualTo(2));
    });
  }
}
