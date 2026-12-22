import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/models/media_server.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/media/media_server_service.dart';
import 'package:kniephos/services/player/media_server_item_identity.dart';
import 'package:kniephos/services/relay/local_relay.dart';
import 'package:kniephos/services/subtitle/sidecar.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late LocalStore store;
  late MediaServerService service;
  late HttpServer server;
  late String base;
  const token = 'test-credential';
  const source = '00112233445566778899aabbccddeeff';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = await LocalStore.create();
    final http = AppHttp();
    addTearDown(http.close);
    service = MediaServerService(store, http);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    base = 'http://127.0.0.1:${server.port}/library';
  });

  MediaServer draft(MediaServerKind kind) => MediaServer(
    id: 'srv',
    kind: kind,
    name: 'local',
    baseUrl: base,
    apiKey: token,
    userId: 'u1',
  );

  for (final kind in MediaServerKind.values) {
    test('${kind.label} 登录后浏览沿用同一设备和完整认证头', () async {
      String? device;
      final paths = <String>[];
      server.listen((req) async {
        final path = req.uri.path;
        paths.add(path);
        final auth = req.headers.value('Authorization') ?? '';
        expect(
          auth,
          startsWith(kind == MediaServerKind.emby ? 'Emby ' : 'MediaBrowser '),
        );
        final id = RegExp(r'DeviceId="([0-9a-f]{32})"')
            .firstMatch(auth)
            ?.group(1);
        expect(id, isNotNull);
        expect(req.uri.toString(), isNot(contains(token)));
        if (path.endsWith('/AuthenticateByName')) {
          await req.drain<void>();
          device = id;
          expect(auth, isNot(contains(token)));
          req.response.write(
            jsonEncode({
              'AccessToken': token,
              'User': {'Id': '123', 'Name': 'viewer'},
            }),
          );
        } else if (device != id || !auth.contains('Token="$token"')) {
          req.response.statusCode = 401;
        } else {
          req.response.write('{"Items":[{"Id":"movies","Name":"Movies"}]}');
        }
        await req.response.close();
      });
      final signed = await service.signIn(
        draft(kind),
        username: 'viewer',
        password: 'password',
      );
      await service.save(signed);
      service.load();
      final opened = await service.openLibraries(service.servers.single);
      expect(opened.libraries.single.id, 'movies');
      await service.items(opened.server, parentId: 'movies');
      expect(paths, [
        '/library/Users/AuthenticateByName',
        '/library/Users/123/Views',
        '/library/Users/123/Items',
      ]);
      final headers = service.imageHeaders(opened.server);
      expect(
        headers[kind == MediaServerKind.emby
            ? 'X-Emby-Token'
            : 'Authorization'],
        contains(token),
      );
    });

    test('${kind.label} 列表按需取源、会话、跨域 302 → 206，令牌不交给存储端', () async {
      final storage = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => storage.close(force: true));
      final paths = <String>[];
      final container = kind == MediaServerKind.emby ? 'mp4' : 'mkv';
      final scheme = kind == MediaServerKind.emby ? 'Emby' : 'MediaBrowser';
      storage.listen((req) async {
        expect(req.headers.value(HttpHeaders.authorizationHeader), isNull);
        expect(req.headers.value('x-emby-token'), isNull);
        expect(req.uri.toString(), isNot(contains(token)));
        expect(req.headers.value(HttpHeaders.rangeHeader), 'bytes=2-5');
        req.response.statusCode = 206;
        req.response.headers.set('Content-Range', 'bytes 2-5/8');
        req.response.headers.set('Content-Type', 'video/mp4');
        req.response.contentLength = 4;
        req.response.add([2, 3, 4, 5]);
        await req.response.close();
      });
      server.listen((req) async {
        final path = req.uri.path;
        paths.add(path);
        expect(req.uri.toString(), isNot(contains(token)));
        if (path == '/library/Users/u1/Items') {
          req.response.write(
            jsonEncode({
              'Items': [
                for (final id in ['16', '17'])
                  {'Id': id, 'Type': 'Episode', 'Name': 'EP$id'},
              ],
            }),
          );
        } else if (path.endsWith('/PlaybackInfo')) {
          expect(req.headers.value('X-Emby-Token'), token);
          expect(req.uri.queryParameters['UserId'], 'u1');
          final id = req.uri.pathSegments[2];
          req.response.write(
            jsonEncode({
              'MediaSources': [
                {'Id': '', 'Container': 'mov'},
                {'Id': 'unavailable', 'RequiresOpening': true},
                {
                  'Id': '$source$id',
                  'Container': '$container,other',
                  'SupportsDirectStream': true,
                  'MediaStreams': [
                    {'Type': 'Subtitle', 'Index': 0, 'IsExternal': false},
                    {
                      'Type': 'Subtitle',
                      'Index': 1,
                      'IsExternal': true,
                      'Language': 'zh',
                    },
                  ],
                },
              ],
              'PlaySessionId': 'session-$id',
            }),
          );
        } else if (path ==
            '/library/Videos/16/${source}16/Subtitles/1/Stream.srt') {
          expect(
            req.headers.value(HttpHeaders.authorizationHeader),
            contains('Token="$token"'),
          );
          req.response.write('1\n00:00:01,000 --> 00:00:02,000\nExample');
        } else if (path == '/library/Videos/16/stream.$container') {
          expect(
            req.headers.value(HttpHeaders.authorizationHeader),
            startsWith('$scheme '),
          );
          expect(
            req.headers.value(HttpHeaders.authorizationHeader),
            contains('Token="$token"'),
          );
          expect(req.uri.queryParameters, {
            'MediaSourceId': '${source}16',
            'PlaySessionId': 'session-16',
            'Static': 'true',
          });
          req.response.statusCode = 302;
          req.response.headers.set(
            'Location',
            'http://127.0.0.1:${storage.port}/object',
          );
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });
      final srv = await service.save(draft(kind));
      final items = await service.episodes(srv, 'series');
      final playlist = items
          .map((item) => service.streamUrl(srv, item))
          .toList();
      expect(playlist, ['$base/Videos/16/stream', '$base/Videos/17/stream']);
      expect(paths, hasLength(1));
      final play = await service.resolveEpisode('media:srv', playlist.first);
      expect(mediaServerItemIdFromUrl(play.url), '16');
      expect(play.url, isNot(contains(token)));
      expect(paths, [
        '/library/Users/u1/Items',
        '/library/Items/16/PlaybackInfo',
      ]);
      expect(
        (await loadSidecar(play.sidecars.single)).text,
        contains('Example'),
      );
      expect(
        paths.removeLast(),
        '/library/Videos/16/${source}16/Subtitles/1/Stream.srt',
      );
      final temp = await Directory.systemTemp.createTemp('misa-media-relay-');
      addTearDown(() => temp.delete(recursive: true));
      final relay = LocalRelay.instance;
      await relay.start(
        fileRoot: temp.path,
        driveTokens: () => {},
        rules: () => [],
        purifyEnabled: () => false,
      );
      addTearDown(relay.stop);
      final relayUrl = relay.playUrl(play.url, headers: play.headers);
      expect(relayUrl, isNot(contains(token)));
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.getUrl(Uri.parse(relayUrl));
      req.headers.set('Range', 'bytes=2-5');
      final res = await req.close();
      expect(res.statusCode, 206);
      expect(await res.expand((b) => b).toList(), [2, 3, 4, 5]);
      final next = await service.resolveEpisode('media:srv', playlist.last);
      final uri = Uri.parse(next.url);
      expect(uri.path, '/library/Videos/17/stream.$container');
      expect(uri.queryParameters['PlaySessionId'], 'session-17');
      expect(uri.queryParameters['MediaSourceId'], '${source}17');
    });

    test('${kind.label} 账号登录只保存用户与令牌，密码不入配置', () async {
      const pw = 'local-password-示例';
      server.listen((req) async {
        expect(req.method, 'POST');
        expect(req.uri.path, '/library/Users/AuthenticateByName');
        expect(req.headers.value('Authorization'), isNot(contains(token)));
        expect(req.uri.query, isEmpty);
        expect(jsonDecode(await utf8.decoder.bind(req).join()), {
          'Username': 'tester',
          'Pw': pw,
        });
        req.response.write(
          jsonEncode({
            'AccessToken': 'issued',
            'User': {'Id': '123', 'Name': 'tester'},
          }),
        );
        await req.response.close();
      });
      final account = await service.signIn(
        draft(kind),
        username: 'tester',
        password: pw,
      );
      await service.save(account);
      final loaded = store.loadMediaServers().single;
      expect(loaded.userId, '123');
      expect(loaded.apiKey, 'issued');
      expect(jsonEncode(loaded.toJson()), isNot(contains(pw)));
    });
  }

  test('误填用户名，只允许用当前令牌确认自己的 ID 后重新读取', () async {
    final paths = <String>[];
    server.listen((req) async {
      paths.add(req.uri.path);
      switch (req.uri.path) {
        case '/library/Users/viewer/Views':
          req.response.statusCode = 401;
        case '/library/Users/Me':
          req.response.write('{"Name":"viewer","Id":"abc123"}');
        case '/library/Users/abc123/Views':
          req.response.write('{"Items":[{"Id":"films"}]}');
        default:
          req.response.statusCode = 404;
      }
      await req.response.close();
    });
    final opened = await service.openLibraries(
      draft(MediaServerKind.emby).copyWith(userId: 'viewer'),
    );
    expect(opened.server.userId, 'abc123');
    expect(opened.libraries.single.id, 'films');
    expect(paths, [
      '/library/Users/viewer/Views',
      '/library/Users/Me',
      '/library/Users/abc123/Views',
    ]);
  });

  for (final status in [401, 403]) {
    test('HTTP $status 不切换到别人的媒体库、不回退到全库', () async {
      final paths = <String>[];
      server.listen((req) async {
        paths.add(req.uri.path);
        if (req.uri.path.endsWith('/Me')) {
          req.response.write('{"Name":"other","Id":"abc123"}');
        } else {
          req.response.statusCode = status;
        }
        await req.response.close();
      });
      await expectLater(
        service.openLibraries(
          draft(MediaServerKind.jellyfin).copyWith(userId: 'viewer'),
        ),
        throwsA(
          isA<MediaServerException>()
              .having((e) => e.statusCode, 'status', status)
              .having((e) => e.message, 'message', contains('Jellyfin'))
              .having((e) => e.message, 'hint', isNot(contains('网盘'))),
        ),
      );
      expect(paths, [
        '/library/Users/viewer/Views',
        if (status == 401) '/library/Users/Me',
      ]);
    });
  }

  test('从末尾的取流路径提取条目身份，不把代理前缀、封面或媒体源 ID 当成条目', () {
    expect(
      mediaServerItemIdFromUrl(
        'https://example.invalid/videos/emby/Videos/42/stream.mp4?MediaSourceId=other',
      ),
      '42',
    );
    expect(
      mediaServerItemIdFromUrl(
        'https://example.invalid/Items/42/Images/Primary',
      ),
      isEmpty,
    );
    expect(
      mediaServerItemIdFromUrl(
        'https://example.invalid/Videos/demo%2Fother/stream',
      ),
      isEmpty,
    );
    expect(
      mediaServerItemIdFromUrl('https://example.invalid/Items/42/PlaybackInfo'),
      isEmpty,
    );
  });

  test('Emby 仅配 API Key 时按需 POST，不伪造用户，兼容缺容器或会话响应', () async {
    final requests = <String>[];
    server.listen((req) async {
      requests.add('${req.method} ${req.uri.path}');
      if (req.uri.path.endsWith('/Me')) {
        req.response.statusCode = 401;
      } else {
        expect(req.headers.value('X-Emby-Token'), token);
        expect(req.uri.queryParameters.containsKey('UserId'), isFalse);
        expect(jsonDecode(await utf8.decoder.bind(req).join()), {
          'IsPlayback': true,
        });
        req.response.write('{"MediaSources":[{"Id":"s-42"}]}');
      }
      await req.response.close();
    });
    await service.save(draft(MediaServerKind.emby).copyWith(userId: ''));
    final play = await service.resolveEpisode(
      'media:srv',
      '$base/Videos/i-42/stream?mediaSourceId=i-42&api_key=expired',
    );
    expect(requests, [
      'GET /library/Users/Me',
      'POST /library/Items/i-42/PlaybackInfo',
    ]);
    final uri = Uri.parse(play.url);
    expect(uri.path, '/library/Videos/i-42/stream');
    expect(uri.queryParameters['MediaSourceId'], 's-42');
    expect(uri.queryParameters['PlaySessionId'], hasLength(32));
    expect(uri.queryParameters.containsKey('api_key'), isFalse);
  });

  test('空源、未知服务器和错误主机均不发出伪造取流请求', () async {
    var hits = 0;
    server.listen((req) async {
      hits++;
      req.response.write('{"MediaSources":[]}');
      await req.response.close();
    });
    await service.save(draft(MediaServerKind.emby));
    for (final url in [
      '$base/Videos/16/stream',
      'https://other.invalid/Videos/16/stream',
      'file:///Videos/16/stream',
    ]) {
      await expectLater(
        service.resolveEpisode('media:srv', url),
        throwsA(isA<MediaServerException>()),
      );
    }
    await service.remove('srv');
    await expectLater(
      service.resolveEpisode('media:srv', '$base/Videos/16/stream'),
      throwsA(isA<MediaServerException>()),
    );
    expect(hits, 1);
  });

  test('账号登录拒绝非本机明文 HTTP 及重定向，不向下一站重发密码', () async {
    var hits = 0;
    server.listen((req) async {
      hits++;
      req.response.statusCode = 307;
      req.response.headers.set('Location', '$base/other');
      await req.response.close();
    });
    final srv = draft(MediaServerKind.emby);
    for (final target in [
      srv.copyWith(baseUrl: 'http://example.invalid'),
      srv,
    ]) {
      await expectLater(
        service.signIn(target, username: 'user', password: 'secret'),
        throwsA(isA<MediaServerException>()),
      );
    }
    expect(hits, 1);
  });
}
