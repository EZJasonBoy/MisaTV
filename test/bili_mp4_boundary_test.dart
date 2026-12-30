import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/relay/local_relay.dart';
import 'package:kniephos/services/relay/play_response_watch.dart';
import 'package:kniephos/services/relay/play_seek_probe.dart';
import 'package:kniephos/services/relay/mp4_index_probe.dart';

void main() {
  const mib = 1024 * 1024;
  const size = 2771100854;
  final relay = LocalRelay.instance;
  final ranges = <String>[];
  late HttpServer upstream;
  late Directory dir;
  late HttpClient client;

  Uri endpoint(String mode) => Uri.parse(
    relay.playUrl(
      'http://127.0.0.1:${upstream.port}/$mode.mp4',
      provider: 'bili',
      headers: const {'Range': 'bytes=0-5', 'Accept-Encoding': 'gzip'},
    ),
  );

  setUp(() async {
    ranges.clear();
    dir = await Directory.systemTemp.createTemp('misa-bili-boundary-');
    await relay.start(
      fileRoot: dir.path,
      driveTokens: () => const {},
      rules: () => const [],
      purifyEnabled: () => false,
    );
    client = HttpClient();
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      if (req.uri.path == '/proxy') {
        req.response.headers.set('Content-Type', 'application/dash+xml');
        req.response.write(
          req.uri.queryParameters['invalid'] == '1'
              ? '<html>login</html>'
              : '<?xml version="1.0"?><MPD><Period/></MPD>',
        );
        await req.response.close();
        return;
      }
      final range = req.headers.value('range') ?? '';
      ranges.add(range);
      final m = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range);
      if (m == null || req.headers.value('accept-encoding') != 'identity') {
        req.response.statusCode = 400;
        await req.response.close();
        return;
      }
      final first = int.parse(m[1]!);
      var last = min(size - 1, int.parse(m[2]!));
      final mode = req.uri.path;
      if (mode == '/short.mp4') last = min(last, first + 3999);
      final start = mode == '/wrong.mp4' ? first + 1 : first;
      final length = last - first + 1;
      final socket = await req.response.detachSocket(writeHeaders: false);
      socket.write(
        'HTTP/1.1 206 Partial Content\r\n'
        'Content-Type: application/octet-stream\r\n'
        'Content-Encoding: identity\r\n'
        'Content-Range: bytes $start-$last/$size\r\n'
        'Content-Length: $length\r\n'
        'ETag: "v1"\r\nConnection: close\r\n\r\n',
      );
      var count = length;
      if (mode == '/broken.mp4' && ranges.length <= 2) {
        count = min(length, ranges.length == 1 ? 1275 : 4096);
      }
      if (mode == '/stuck.mp4') count = 1;
      if (mode == '/index.mp4') {
        final data = Uint8List(count);
        final box = ByteData.sublistView(data);
        if (first == 0) {
          box.setUint32(0, 16);
          data.setRange(4, 8, 'ftyp'.codeUnits);
          box.setUint32(16, size - 9398 - 16);
          data.setRange(20, 24, 'mdat'.codeUnits);
        } else if (first == size - 9398) {
          box.setUint32(0, 9398);
          data.setRange(4, 8, 'moov'.codeUnits);
        }
        socket.add(data);
      } else {
        socket.add(
          Uint8List.fromList(List.generate(count, (i) => (first + i) % 251)),
        );
      }
      await socket.close();
    });
  });
  tearDown(() async {
    client.close(force: true);
    await relay.stop();
    await upstream.close(force: true);
    await dir.delete(recursive: true);
  });

  Future<HttpClientResponse> get(String mode, int first, int last) async {
    final req = await client.getUrl(endpoint(mode));
    req.headers.set('range', 'bytes=$first-$last');
    return req.close();
  }

  Future<void> check(String mode, int first, int last) async {
    final res = await get(mode, first, last);
    expect(res.statusCode, 206);
    expect(res.headers.contentType?.mimeType, 'video/mp4');
    expect(res.headers.value('content-range'), 'bytes $first-$last/$size');
    expect(res.contentLength, last - first + 1);
    final bytes = await res.fold(BytesBuilder(), (b, c) => b..add(c));
    expect(
      bytes.takeBytes(),
      List.generate(last - first + 1, (i) => (i + first) % 251),
    );
  }

  test('回读 1047301 时先补齐首 MiB 的 1275 字节，然后从边界继续', () async {
    await check('aligned', 1047301, mib + 8191);
    expect(ranges, ['bytes=1047301-1048575', 'bytes=1048576-1056767']);
  });
  test('连续两次 206 提前断开按实收字节续传，尾部探测互不干扰', () async {
    await check('broken', mib, mib + 16383);
    expect(ranges, [
      'bytes=1048576-1064959',
      'bytes=1049851-1064959',
      'bytes=1053947-1064959',
    ]);
    await Future.wait([
      check('short', 0, 8191),
      check('short', size - 9398, size - 1),
    ]);
  });
  test('中继按 mdat 大小读尾部索引，不能冒充内核已经 seek 到尾部', () async {
    final seek = PlaySeekProbe.instance..reset();
    final watch = PlayResponseWatch.start(endpoint('index').toString())!;
    addTearDown(watch.close);
    final res = await get('index', 0, 65535);
    expect(await res.fold<int>(0, (n, b) => n + b.length), 65536);
    for (var i = 0; i < 100 && watch.media.index.moov == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(ranges, ['bytes=0-65535', 'bytes=2771091456-2771100853']);
    expect(watch.media.index.moov, size - 9398);
    expect(watch.media.probeStatus, 206);
    expect(watch.media.ranges, 1);
    expect(seek.tailTouched, isFalse);
    expect(seek.requests, 1);
  });

  test('伪造的 moov 字符串、短头和越界长度不能当成索引', () {
    final probe = Mp4IndexProbe();
    for (final bytes in [
      [0, 0, 0, 32, ...'moov'.codeUnits],
      [0, 0, 0, 1, ...'moov'.codeUnits],
      [0, 0, 0, 16, ...'mdat'.codeUnits, 0, 0, 0, 8, ...'moov'.codeUnits],
    ]) {
      probe.inspect(Uint8List.fromList(bytes), 0, bytes.length);
      expect(probe.moov, isNull);
    }
  });

  test('中继区分同为 200 的 MPD 与登录页，诊断不记录签名和任意 MIME 内容', () async {
    for (final invalid in [0, 1]) {
      final url = relay.playUrl(
        'http://127.0.0.1:${upstream.port}/proxy?type=mpd&invalid=$invalid&signature=SECRET',
      );
      final watch = PlayResponseWatch.start(url)!;
      try {
        final res = await (await client.getUrl(Uri.parse(url))).close();
        await res.drain<void>();
        expect(watch.status, 200);
        expect(watch.media.validManifest, invalid == 0);
        expect(watch.media.container, PlayContainer.dash);
        expect(watch.media.toJson()['mime'], 'application/dash+xml');
        watch.media.note('SECRET', PlayContainer.unknown);
        expect(watch.media.toJson().toString(), isNot(contains('SECRET')));
      } finally {
        watch.close();
      }
    }
  });

  test('持续断流最多三次补取，错误范围不能当作视频', () async {
    final res = await get('stuck', 0, 8191);
    await expectLater(res.drain<void>(), throwsA(isA<HttpException>()));
    expect(ranges, hasLength(4));
    final wrong = await get('wrong', mib, mib + 8191);
    expect(wrong.statusCode, 502);
    await wrong.drain<void>();
  });
}
