import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/jar_spider/jar_spider.dart';
import 'package:kniephos/services/relay/local_relay.dart';

const dummy = 'test_session=local-fixture';
late Directory work;
const sample = {
  'sId': 'aabbcc112233',
  'fid': '001122aabb',
  'sToken': 'mock+token/test==',
  'share_fid_token': 'share-A',
  'other': 'privateDummy',
};

class Offline extends HttpOverrides {
  final int port;
  Offline(this.port);
  @override
  HttpClient createHttpClient(SecurityContext? c) =>
      OnlyLocal(super.createHttpClient(c), port);
}

class OnlyLocal implements HttpClient {
  final HttpClient c;
  final int port;
  OnlyLocal(this.c, this.port);
  Uri translate(Uri u) {
    if (u.host == '127.0.0.1') return u;
    if (!['drive-pc.quark.cn', 'mock-cdn.invalid'].contains(u.host)) {
      throw StateError('Unexpected test host');
    }
    return u.replace(scheme: 'http', host: '127.0.0.1', port: port);
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri u) =>
      c.openUrl(method, translate(u));
  @override
  Future<HttpClientRequest> getUrl(Uri u) => openUrl('GET', u);
  @override
  void close({bool force = false}) => c.close(force: force);
  @override
  set connectionTimeout(Duration? v) => c.connectionTimeout = v;
  @override
  set idleTimeout(Duration v) => c.idleTimeout = v;
  @override
  set autoUncompress(bool v) => c.autoUncompress = v;
  @override
  set findProxy(String Function(Uri)? v) => c.findProxy = (_) => 'DIRECT';
  @override
  set badCertificateCallback(bool Function(X509Certificate, String, int)? v) {}
  @override
  dynamic noSuchMethod(Invocation m) =>
      throw StateError('Unexpected client method: ${m.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    work = await Directory.systemTemp.createTemp('quark-bound-');
  });
  tearDown(() async {
    await work.delete(recursive: true);
  });
  test('夸父连续切集复用已绑定账号，拒绝其他网盘、未绑定及解析中换号', () async {
    final relay = LocalRelay.instance;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final resolved = <String>[];
    var account = dummy;
    bool switchAccount = false;
    server.listen((req) async {
      final res = req.response;
      if (req.uri.path.endsWith('/file/download')) {
        final body = jsonDecode(await utf8.decodeStream(req));
        expect(req.headers.value('cookie'), dummy);
        resolved.add(body['fids'][0] as String);
        if (switchAccount) account = 'test_session=switched';
        res.headers.contentType = ContentType.json;
        res.write(
          jsonEncode({
            'data': [
              {'download_url': 'https://mock-cdn.invalid/media/clip.mp4'},
            ],
          }),
        );
      } else if (req.uri.path == '/media/clip.mp4') {
        expect(req.headers.value('range'), 'bytes=0-1023');
        res.headers.contentType = ContentType('video', 'mp4');
        res.statusCode = 206;
        res.headers.set('Content-Range', 'bytes 0-1023/2048');
        res.contentLength = 1024;
        res.add(List.filled(1024, 1));
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });
    Map<String, String> tokens() => {'quark': account};
    Future<String?> resolve(
      Map<String, String> episode, [
      String flag = '夸父',
    ]) => JarSpiderService.boundQuarkUrl(jsonEncode(episode), flag, tokens);
    try {
      await HttpOverrides.runWithHttpOverrides(() async {
        await relay.start(
          fileRoot: work.path,
          driveTokens: tokens,
          rules: () => [],
          purifyEnabled: () => false,
        );
        expect(await resolve(sample, 'UC'), isNull);
        expect(await resolve({...sample, 'provider': 'uc'}), isNull);
        expect(await resolve({...sample, 'share_fid_token': ''}), isNull);
        account = '';
        expect(await resolve(sample), isNull);
        expect(resolved, isEmpty);
        account = dummy;
        for (final fid in ['001122aabb', '001122aacc']) {
          final url = await resolve({...sample, 'fid': fid});
          expect(url, startsWith(relay.baseUrl));
          expect(url, isNot(contains('local-fixture')));
        }
        expect(resolved, ['001122aabb', '001122aacc']);
        switchAccount = true;
        expect(await resolve(sample), isNull);
        expect(account, isNot(dummy));
      }, Offline(server.port));
    } finally {
      await relay.stop();
      await server.close(force: true);
    }
  });

  test('夸父旧中继地址在退出或换号后拒绝回源，新账号可以读取同一集', () async {
    final relay = LocalRelay.instance;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var account = dummy;
    Map<String, String> tokens() => {'quark': account};
    final cookies = <String?>[];
    server.listen((req) async {
      final res = req.response;
      if (req.uri.path.endsWith('/file/download')) {
        await req.drain<void>();
        expect(req.headers.value('cookie'), account);
        res.headers.contentType = ContentType.json;
        res.write(
          jsonEncode({
            'data': [
              {'download_url': 'https://mock-cdn.invalid/media/clip.mp4'},
            ],
          }),
        );
      } else if (req.uri.path == '/media/clip.mp4') {
        cookies.add(req.headers.value('cookie'));
        final probe = req.headers.value('range') == 'bytes=0-1023';
        final n = probe ? 1024 : 16;
        res.statusCode = 206;
        res.headers.contentType = ContentType('video', 'mp4');
        res.headers.set('Content-Range', 'bytes 0-${n - 1}/2048');
        res.contentLength = n;
        res.add(List.filled(n, 1));
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });
    try {
      await HttpOverrides.runWithHttpOverrides(() async {
        await relay.start(
          fileRoot: work.path,
          driveTokens: tokens,
          rules: () => [],
          purifyEnabled: () => false,
        );
        final client = HttpClient();
        Future<String> resolve() async => (await JarSpiderService.boundQuarkUrl(
          jsonEncode(sample),
          '夸父',
          tokens,
        ))!;
        Future<int> read(String url) async {
          final req = await client.getUrl(Uri.parse(url));
          req.headers.set('Range', 'bytes=0-15');
          final res = await req.close();
          final body = await res.expand((chunk) => chunk).toList();
          if (res.statusCode == 206) expect(body, List.filled(16, 1));
          return res.statusCode;
        }

        try {
          final first = await resolve();
          final external = relay.externalPlaybackUrl(first);
          final vod = relay.bindVod(first);
          expect(external, isNot(first));
          expect(vod, isNot(first));
          expect(await read(external), 206);
          relay.clearPlaySession('uc');
          expect(await read(first), 206);
          expect(cookies.last, dummy);
          final before = cookies.length;
          account = '';
          expect(await read(first), 403);
          relay.clearPlaySession('quark');
          for (final old in [first, external, vod]) {
            expect(await read(old), 403);
          }
          expect(cookies, hasLength(before));
          account = dummy;
          final second = await resolve();
          expect(await read(first), 403);
          expect(await read(second), 206);
          const other = 'test_session=other-fixture';
          final beforeSwitch = cookies.length;
          account = other;
          // 凭据先变化、清理通知尚未到达。
          expect(await read(second), 403);
          relay.clearPlaySession('quark');
          expect(await read(second), 403);
          expect(await read(relay.bindVod(second)), 403);
          expect(cookies, hasLength(beforeSwitch));
          final next = await resolve();
          expect(await read(next), 206);
          expect(cookies.last, other);
          final owner = relay.cacheOwnerProvider;
          try {
            relay.cacheOwnerProvider = () => 'other-profile';
            expect(await read(next), 403);
          } finally {
            relay.cacheOwnerProvider = owner;
          }
          relay.clearPlaySession();
          expect(await read(next), 403);
        } finally {
          client.close(force: true);
        }
      }, Offline(server.port));
    } finally {
      await relay.stop();
      await server.close(force: true);
    }
  });
}
