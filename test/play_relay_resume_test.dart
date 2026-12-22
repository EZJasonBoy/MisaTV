import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/relay/local_relay.dart';

void main() {
  final relay = LocalRelay.instance;
  late Directory root;
  late HttpServer upstream;
  final ranges = <String?>[];
  final validators = <String?>[];
  var cache = false;
  Socket? held;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('misa-relay-resume-');
    await relay.start(
      fileRoot: root.path,
      driveTokens: () => const {},
      rules: () => const [],
      purifyEnabled: () => false,
      cacheDir: () => '${root.path}/cache',
      cacheEnabled: () => cache,
    );
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      final mode = request.uri.path;
      ranges.add(request.headers.value('range'));
      validators.add(request.headers.value('if-range'));
      final first = ranges.length == 1;
      final start = mode == '/slice' ? 10 : 0;
      final total = start == 0 ? 8 : 30;
      final socket = await request.response.detachSocket(writeHeaders: false);
      final partial = first ? start != 0 : mode != '/ignored';
      final offset = first ? start : start + (mode == '/wrong' ? 3 : 4);
      final tag = !first && mode == '/changed' ? 'v2' : 'v1';
      socket.write(
        'HTTP/1.1 ${partial ? "206 Partial Content" : "200 OK"}\r\n'
        'Content-Type: video/mp2t\r\n'
        'ETag: "$tag"\r\n'
        'Content-Length: ${first || !partial ? 8 : 4}\r\n'
        '${partial ? "Content-Range: bytes $offset-${start + 7}/$total\r\n" : ""}'
        'Connection: close\r\n\r\n',
      );
      socket.write(
        first
            ? 'abcd'
            : !partial
            ? 'abcdefgh'
            : mode == '/twice'
            ? 'ef'
            : 'efgh',
      );
      await socket.flush();
      if (mode == '/hold') {
        held = socket;
      } else {
        await socket.close();
      }
    });
  });
  setUp(() {
    ranges.clear();
    validators.clear();
    cache = false;
  });
  tearDownAll(() async {
    held?.destroy();
    await relay.stop();
    await upstream.close(force: true);
    await root.delete(recursive: true);
  });

  Future<String> read(String mode) async {
    final target = 'http://127.0.0.1:${upstream.port}/$mode';
    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(relay.playUrl(target)));
      if (mode == 'slice') request.headers.set('range', 'bytes=10-17');
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      return await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 5));
    } finally {
      client.close(force: true);
    }
  }

  for (final mode in ['full', 'slice', 'cache']) {
    test('上游中途断开，仅补齐缺失的字节 $mode', () async {
      cache = mode == 'cache';
      expect(await read(mode), 'abcdefgh');
      expect(
        ranges,
        mode == 'slice' ? ['bytes=10-17', 'bytes=14-17'] : [null, 'bytes=4-7'],
      );
      expect(validators.last, '"v1"');
      if (cache) {
        for (var i = 0; i < 50 && relay.activePlaySessions > 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(await read(mode), 'abcdefgh');
        expect(ranges.length, 2);
      }
    });
  }

  for (final mode in ['wrong', 'ignored', 'changed', 'twice']) {
    test('拒绝错误范围、整段响应、变更内容和二次中断 $mode', () async {
      await expectLater(read(mode), throwsA(isA<HttpException>()));
      expect(ranges, [null, 'bytes=4-7']);
    });
  }

  test('切集时主动取消不会触发补取', () async {
    final reading = expectLater(read('hold'), throwsA(isA<HttpException>()));
    for (
      var i = 0;
      i < 100 && (held == null || relay.activePlaySessions == 0);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(relay.releasePlaySessions(), 1);
    await reading;
    expect(ranges, [null]);
  });
}
