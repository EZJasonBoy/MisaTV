import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/models/user_data.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/cms_source.dart';
import 'package:kniephos/services/jar_spider_service.dart';
import 'package:kniephos/services/js_spider_service.dart';
import 'package:kniephos/services/live_service.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/mpv_extension.dart';
import 'package:kniephos/services/parse/parse_service.dart';
import 'package:kniephos/services/player/external_players.dart';
import 'package:kniephos/services/player/external_playlist_io.dart';
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/relay/local_relay.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/default_external_player.dart';
import 'package:kniephos/ui/open_player.dart';
import 'package:kniephos/ui/pages/player_page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _site = SourceBean(key: 'source', name: '测试源', type: 1, api: '');
const _stream = 'https://example.invalid/fresh.mp4';

class _Routes extends NavigatorObserver {
  late Route<dynamic> top;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    top = route;
  }
}

class _Yaozhi implements MpvExtension {
  final opening = Completer<void>();
  final window = Completer<void>();
  late String openedUrl;

  @override
  Future<String> get executablePath async => 'Yaoplayer.exe';

  @override
  Future<void> open(
    String url, {
    Map<String, String> headers = const {},
    int startSeconds = 0,
    bool playlist = false,
    bool Function()? isCurrent,
  }) async {
    openedUrl = url;
    opening.complete();
    await window.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Source extends SourceService {
  _Source(AppHttp http)
    : super(
        CmsSource(http),
        JsSpiderService(),
        PySpiderService(),
        JarSpiderService(http: http),
      );

  final calls = <(String, String)>[];
  PlayResult play = const PlayResult(url: _stream);
  Completer<void>? wait;

  @override
  Future<PlayResult> resolvePlay({
    required SourceBean site,
    required SiteConfig config,
    required String flag,
    required String rawUrl,
    bool jarReady = false,
  }) async {
    calls.add((flag, rawUrl));
    await wait?.future;
    return play;
  }
}

PlayerSession _session({
  bool follow = false,
  PlayResult? initial,
  bool ephemeral = false,
}) {
  final episodes = [
    if (follow) Episode(name: '第1集', url: 'raw-1'),
    Episode(name: '第8集', url: initial?.url ?? 'raw-8'),
  ];
  return PlayerSession(
    detail: VodDetail(
      id: 'series',
      name: '剧集',
      sourceKey: _site.key,
      flags: const ['line'],
      episodes: {'line': episodes},
    ),
    site: _site,
    episodes: episodes,
    flag: 'line',
    episodeIndex: follow ? 1 : 0,
    historyEpisodeIndex: follow ? null : 7,
    startPositionMs: 75300,
    initialPlay: initial,
    ephemeral: ephemeral,
    loadFullDetail: follow ? null : () async => null,
  );
}

void main() {
  late Directory dir;
  late AppState app;
  late _Source source;
  late String path;
  late BuildContext context;
  late _Routes routes;
  final launches = <List<String>>[];
  final executables = <String>[];
  Future<void> launch(String executable, List<String> args) async {
    executables.add(executable);
    launches.add(args);
  }

  setUp(() async {
    executables.clear();
    launches.clear();
    routes = _Routes();
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('misa-resume-');
    path = '${dir.path}/mpv.exe';
    File(path).createSync();
    final http = AppHttp();
    source = _Source(http);
    app = AppState(
      store: await LocalStore.create(),
      http: http,
      sourceService: source,
      searchService: SearchService(source),
      liveService: LiveService(http, source),
      driveTokens: <String, String>{},
    );
    app.playerSettings = PlayerSettings(
      defaultPlayer: defaultCustomPlayerId(path),
      useFfmpeg: false,
    );
    app.debugSetConfig(const SiteConfig(sites: [_site]));
  });

  tearDown(() {
    dir.deleteSync(recursive: true);
  });

  Future<bool> systemOpen({
    bool fail = false,
    bool missing = false,
    bool private = false,
    int startMs = 0,
    PlayResult play = const PlayResult(url: _stream),
  }) {
    app.playerSettings = app.playerSettings.copyWith(
      defaultPlayer: kDefaultPlayerSystemMpv,
      incognito: private,
    );
    final session = _session(follow: true);
    return DefaultExternalPlayer.tryOpen(
      app: app,
      site: _site,
      detail: session.detail,
      flag: session.flag,
      index: session.episodeIndex,
      episodes: session.episodes,
      play: play,
      startMs: startMs,
      findSystemMpv: () => missing ? null : path,
      startProcess: (exe, args) async {
        await launch(exe, args);
        if (fail) throw const ProcessException('mpv', []);
      },
    );
  }

  test('Linux mpv 使用探测到的路径，成功后记录实际断点', () async {
    final installed = pickPlayers(
      linuxPlayerCandidates(),
      (s) => s == '/usr/local/bin/mpv',
    );
    expect(installed.single.path, '/usr/local/bin/mpv');
    expect(await systemOpen(startMs: 75300), isTrue);
    expect(executables, [path]);
    expect(launches.single, ['--start=75', _stream]);
    expect(app.historyFor('source', 'series')?.positionMs, 75300);
  });

  test('Linux mpv 缺失或进程失败时回退，不写历史，无痕成功也不写', () async {
    expect(await systemOpen(missing: true), isFalse);
    expect(executables, isEmpty);
    expect(await systemOpen(fail: true), isFalse);
    expect(executables, [path]);
    expect(app.historyFor('source', 'series'), isNull);
    expect(await systemOpen(private: true), isTrue);
    expect(app.historyFor('source', 'series'), isNull);
  });

  test('Linux mpv 两集分别中继自己的请求头，断点仅交给当前集', () async {
    // TestWidgetsFlutterBinding 的默认客户端对所有请求直接返回 400。
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final received = <String>[];
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((req) {
      received.add(req.headers.value('x-episode') ?? 'missing');
      req.response.headers.contentType = ContentType('video', 'mp4');
      req.response.contentLength = 3;
      req.response.add([1, 2, 3]);
      req.response.close();
    });
    final relay = LocalRelay.instance;
    await relay.start(
      fileRoot: dir.path,
      driveTokens: () => const {},
      rules: () => const [],
      purifyEnabled: () => false,
    );
    addTearDown(relay.stop);
    final http = AppHttp();
    addTearDown(http.close);
    final service = app.externalPlaylist = ExternalPlaylistService(
      sourceService: source,
      parseService: ParseService(http),
      config: () => const SiteConfig(sites: [_site]),
      jarReady: () => false,
      preparePlay: app.preparePlay,
      unwrapPlayPage: (p) async => p,
      warmUp: (_) async => true,
      holdExternal: null,
      supportDir: dir.path,
      relayBaseUrl: () => relay.baseUrl,
    );
    PlayResult episode(String name) => PlayResult(
      url: 'http://127.0.0.1:${upstream.port}/$name.mp4',
      headers: {'X-Episode': 'test-$name'},
    );
    source.play = episode('next');
    expect(await systemOpen(play: episode('first')), isTrue);
    final lines = File(launches.single.single).readAsLinesSync();
    expect(lines.join(), isNot(contains('test-first')));
    final next = Uri.parse(lines[4]);
    final resolved = await service.resolveEpisode(next.pathSegments[1], 0);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    addTearDown(() => client.close(force: true));
    for (final url in [lines[2], resolved!]) {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, 200);
    }
    expect(received, ['test-first', 'test-next']);
    expect(await systemOpen(play: episode('first'), startMs: 75000), isTrue);
    expect(launches.last.first, '--start=75');
    expect(Uri.parse(launches.last.last).path, '/play');
  });

  Future<void> prepareExternal(String name) async {
    path = '${dir.path}/$name.exe';
    File(path).createSync();
    app.playerSettings = app.playerSettings.copyWith(
      defaultPlayer: defaultCustomPlayerId(path),
    );
    final relay = LocalRelay.instance;
    await relay.start(
      fileRoot: dir.path,
      driveTokens: () => const {},
      rules: () => const [],
      purifyEnabled: () => false,
      externalEpisodeResolver: (token, index) =>
          app.externalPlaylist!.resolveEpisode(token, index),
    );
    addTearDown(relay.stop);
    final http = AppHttp();
    addTearDown(http.close);
    app.externalPlaylist = ExternalPlaylistService(
      sourceService: source,
      parseService: ParseService(http),
      config: () => const SiteConfig(sites: [_site]),
      jarReady: () => false,
      preparePlay: app.preparePlay,
      unwrapPlayPage: (p) async => p,
      warmUp: (_) async => true,
      holdExternal: null,
      supportDir: dir.path,
      relayBaseUrl: () => relay.baseUrl,
    );
  }

  test('PotPlayer 历史续播后移交 24 集片单，当前集在首位且中继带上同源播放头', () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    await prepareExternal('PotPlayer64');
    final received = <HttpHeaders>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      received.add(request.headers);
      request.response.headers.set(
        'content-type',
        'application/vnd.apple.mpegurl',
      );
      request.response.write('#EXTM3U\n#EXTINF:2,\ntest.ts\n#EXT-X-ENDLIST\n');
      await request.response.close();
    });
    final url = 'http://127.0.0.1:${server.port}/index.m3u8';
    final episodes = List.generate(
      24,
      (i) => Episode(name: '第${i + 1}集', url: 'raw-${i + 1}'),
    );
    final full = VodDetail(
      id: 'series',
      name: '剧集',
      sourceKey: _site.key,
      flags: const ['line'],
      episodes: {'line': episodes},
    );
    final old = episodes[18];
    await app.recordHistory(
      detail: full,
      site: _site,
      flag: 'line',
      episodeName: old.name,
      episodeIndex: 18,
      rawUrl: old.url,
      url: '$url?auth_key=old',
      headers: const {
        'Origin': 'https://site.invalid',
        'Referer': 'https://site.invalid/video',
        'User-Agent': 'old-agent',
      },
      positionMs: 26281,
    );
    final load = Completer<VodDetail?>();
    final launchFuture = DefaultExternalPlayer.tryOpen(
      app: app,
      site: _site,
      detail: full,
      flag: 'line',
      episodes: [old],
      index: 0,
      historyEpisodeIndex: 18,
      loadFullDetail: () => load.future,
      play: PlayResult(
        url: '$url?auth_key=SECRET',
        headers: const {'user-agent': 'new-agent'},
      ),
      startMs: 26281,
      startProcess: launch,
    );
    expect(launches, isEmpty);
    load.complete(full);
    expect(await launchFuture, isTrue);
    expect(launches.single.first, '/seek=0:00:26');
    final file = File(launches.single.last);
    expect(file.path, endsWith('.m3u'));
    final lines = file.readAsLinesSync();
    expect(lines.length, 49);
    expect(lines[1], '#EXTINF:-1,第19集');
    expect(lines[3], '#EXTINF:-1,第20集');
    expect(lines.join(), isNot(contains('SECRET')));
    expect(lines.join(), isNot(contains('site.invalid')));
    final address = Uri.parse(lines[2]);
    expect(address.path, '/play.m3u8');
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final response = await (await client.getUrl(address)).close();
    await response.drain<void>();
    expect(response.statusCode, 200);
    expect(received.single.value('origin'), 'https://site.invalid');
    expect(received.single.value('referer'), 'https://site.invalid/video');
    expect(received.single.value('user-agent'), 'new-agent');
    expect(app.historyFor('source', 'series')?.rawUrl, old.url);
    expect(app.historyFor('source', 'series')?.episodeIndex, 18);
    expect(source.calls, isEmpty);
  });

  test('WMP 选集有歧义时只交单条 M3U，保留历史集号和中继 MP4 后缀', () async {
    await prepareExternal('wmplayer');
    final session = _session();
    final full = session.detail.copyWith(
      episodes: {
        'line': const [
          Episode(name: '第8集', url: 'a'),
          Episode(name: '第8集', url: 'b'),
        ],
      },
    );
    expect(
      await DefaultExternalPlayer.tryOpen(
        app: app,
        site: _site,
        detail: session.detail,
        flag: 'line',
        episodes: session.episodes,
        index: 0,
        historyEpisodeIndex: 7,
        loadFullDetail: () async => full,
        play: const PlayResult(
          url: 'https://example.invalid/path.mp4?signature=SECRET',
          headers: {'Origin': 'https://example.invalid'},
        ),
        startMs: 0,
        startProcess: launch,
      ),
      isTrue,
    );
    final lines = File(launches.single.single).readAsLinesSync();
    expect(lines.length, 3);
    expect(Uri.parse(lines[2]).path, '/play.mp4');
    expect(lines.join(), isNot(contains('SECRET')));
    expect(app.historyFor('source', 'series')?.episodeIndex, 7);
  });

  test('跨域、游客与旧鉴权头不参与历史补头，切换页面后取消移交', () async {
    const old = HistoryItem(
      key: 's',
      name: 'series',
      updatedAt: 0,
      url: _stream,
      headers: {
        'Cookie': 'private',
        'Authorization': 'private',
        'User-Agent': 'old',
      },
    );
    for (final play in const [
      PlayResult(url: 'https://other.invalid/fresh.mp4'),
      PlayResult(url: _stream, guest: true),
    ]) {
      expect(restoreHistoryPlaybackHeaders(play, old).headers, isEmpty);
    }
    expect(
      restoreHistoryPlaybackHeaders(
        const PlayResult(url: _stream),
        old,
      ).headers,
      {'User-Agent': 'old'},
    );
    await prepareExternal('PotPlayerMini64');
    var active = true;
    final session = _session();
    final result = await DefaultExternalPlayer.tryOpen(
      app: app,
      site: _site,
      detail: session.detail,
      flag: 'line',
      episodes: session.episodes,
      index: 0,
      historyEpisodeIndex: 7,
      loadFullDetail: () async {
        active = false;
        return null;
      },
      play: const PlayResult(url: _stream),
      startMs: 0,
      startProcess: launch,
      isAlive: () => active,
    );
    expect(result, isFalse);
    expect(launches, isEmpty);
  });

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          navigatorObservers: [routes],
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                context = ctx;
                return const Text('列表');
              },
            ),
          ),
        ),
      ),
    );
  }

  test('默认 Yaozhi MPV 收到本机 MKV 中继地址，超时后内置仍可使用原地址', () async {
    final relay = LocalRelay.instance;
    await relay.start(
      fileRoot: dir.path,
      driveTokens: () => const {},
      rules: () => const [],
      purifyEnabled: () => false,
    );
    addTearDown(relay.stop);
    app.playerSettings = app.playerSettings.copyWith(
      defaultPlayer: kDefaultPlayerYaozhiMpv,
    );
    const play = PlayResult(
      url: 'http://127.0.0.1:6677/proxy/play/site/E17.mkv',
      flag: '夸克网盘',
    );
    final session = _session();
    final player = _Yaozhi();
    final result = DefaultExternalPlayer.tryOpen(
      app: app,
      site: _site,
      detail: session.detail,
      flag: session.flag,
      index: session.episodeIndex,
      episodes: session.episodes,
      play: play,
      startMs: session.startPositionMs,
      mpv: player,
    );
    await player.opening.future;
    final sent = Uri.parse(player.openedUrl);
    expect(sent.port, relay.port);
    expect(sent.path, '/play');
    expect(sent.queryParameters['url'], play.url);
    expect(sent.queryParameters['externalMkv'], '1');
    expect(sent.queryParameters.containsKey('ck'), isFalse);
    player.window.completeError(const MpvException('等待窗口超时'));
    expect(await result, isFalse);
    expect(app.preparePlay(play, forceRelay: true).url, play.url);
    expect(app.historyFor('source', 'series'), isNull);
  });

  for (final visible in [true, false]) {
    test('Yaozhi MPV ${visible ? '显示窗口才确认移交' : '超时后回退且不写历史'}', () async {
      app.playerSettings = app.playerSettings.copyWith(
        defaultPlayer: kDefaultPlayerYaozhiMpv,
      );
      final session = _session();
      final player = _Yaozhi();
      final messages = <String>[];
      var launched = false;
      final result = DefaultExternalPlayer.tryOpen(
        app: app,
        site: _site,
        detail: session.detail,
        flag: session.flag,
        index: session.episodeIndex,
        episodes: session.episodes,
        play: source.play,
        startMs: session.startPositionMs,
        mpv: player,
        onMessage: messages.add,
        onLaunched: () => launched = true,
      );
      await player.opening.future;
      expect(launched, isFalse);
      expect(app.historyFor('source', 'series'), isNull);
      expect(messages.last, contains('等待'));
      if (visible) {
        player.window.complete();
      } else {
        player.window.completeError(const MpvException('等待窗口超时'));
      }
      expect(await result, visible);
      expect(launched, visible);
      expect(app.historyFor('source', 'series') != null, visible);
      expect(
        messages.last,
        contains(visible ? '已在 Yaozhi MPV 中打开' : '超时，已改用内置播放器'),
      );
    });
  }

  testWidgets('历史快开重新取链一次，默认播放器收到断点，保留原始集号与描述符', (tester) async {
    await pump(tester);
    await openVodPlayer(context, app, _session(), startExternalProcess: launch);
    expect(executables, [path]);
    expect(source.calls, [('line', 'raw-8')]);
    expect(launches, [
      ['--start=75', _stream],
    ]);
    final history = app.historyFor('source', 'series')!;
    expect(history.episodeIndex, 7);
    expect(history.rawUrl, 'raw-8');
    expect(history.positionMs, 75300);
    expect(find.byType(PlayerPage), findsNothing);
  });

  testWidgets('追片选集只取当前集，无痕时不落历史', (tester) async {
    await pump(tester);
    app.playerSettings = app.playerSettings.copyWith(
      incognito: true,
      popOutPlayer: true,
    );
    await openVodPlayer(
      context,
      app,
      _session(follow: true),
      startExternalProcess: launch,
    );
    expect(source.calls, [('line', 'raw-8')]);
    expect(launches, [
      ['--start=75', _stream],
    ]);
    expect(app.historyFor('source', 'series'), isNull);
  });

  testWidgets('旧版直链历史直接移交，不当作新描述符保存，临时会话不改历史', (tester) async {
    await pump(tester);
    await openVodPlayer(
      context,
      app,
      _session(initial: const PlayResult(url: _stream)),
      startExternalProcess: launch,
    );
    expect(source.calls, isEmpty);
    expect(app.historyFor('source', 'series')!.rawUrl, isEmpty);
    await openVodPlayer(
      context,
      app,
      _session(
        follow: true,
        ephemeral: true,
        initial: const PlayResult(url: 'https://example.invalid/temp.mp4'),
      ),
      startExternalProcess: launch,
    );
    expect(launches, hasLength(2));
    expect(app.historyFor('source', 'series')!.url, _stream);
  });

  testWidgets('异步取链期间切换订阅时取消本次启动', (tester) async {
    await pump(tester);
    source.wait = Completer<void>();
    final opening = openVodPlayer(
      context,
      app,
      _session(),
      startExternalProcess: launch,
    );
    app.activeProfileId = 'other';
    source.wait!.complete();
    await opening;
    expect(launches, isEmpty);
    expect(app.historyFor('source', 'series'), isNull);
    expect(find.byType(PlayerPage), findsNothing);
  });

  testWidgets('进程创建失败，内置回退复用取链结果且不再尝试外部播放器', (tester) async {
    await pump(tester);
    final opening = openVodPlayer(
      context,
      app,
      _session(),
      startExternalProcess: (exe, args) async {
        await launch(exe, args);
        throw StateError('创建失败');
      },
    );
    await tester.idle();
    final page =
        (routes.top as MaterialPageRoute).builder(context) as PlayerPage;
    expect(page.preResolvedPlay, source.play);
    expect(page.session.initialPlay, isNull);
    expect(page.onInitialPlayResolved, isNull);
    expect(source.calls, [('line', 'raw-8')]);
    expect(launches, hasLength(1));
    expect(app.historyFor('source', 'series'), isNull);
    Navigator.of(context).pop();
    await opening;
  });

  testWidgets('强制内嵌会话不提前请求蜘蛛也不移交', (tester) async {
    await pump(tester);
    app.playerSettings = app.playerSettings.copyWith(popOutPlayer: true);
    final opening = openVodPlayer(
      context,
      app,
      _session(),
      forceEmbedded: true,
      startExternalProcess: launch,
    );
    await tester.idle();
    final page =
        (routes.top as MaterialPageRoute).builder(context) as PlayerPage;
    expect(page.preResolvedPlay, isNull);
    expect(page.onInitialPlayResolved, isNull);
    expect(source.calls, isEmpty);
    expect(launches, isEmpty);
    Navigator.of(context).pop();
    await opening;
  });

  testWidgets('开启内置独立窗口时，解析后的历史续播仍优先交给外部播放器', (tester) async {
    await pump(tester);
    app.playerSettings = app.playerSettings.copyWith(popOutPlayer: true);
    source.play = const PlayResult(url: _stream, parse: 1);
    final opening = openVodPlayer(
      context,
      app,
      _session(),
      startExternalProcess: launch,
    );
    for (var i = 0; i < 45; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(source.calls, [('line', 'raw-8')]);
    expect(launches, [
      ['--start=75', _stream],
    ]);
    expect(find.byType(PlayerPage), findsNothing);
    await opening;
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('需要解析时等内置页面拿到直链后移交一次并返回', (tester) async {
    await pump(tester);
    source.play = const PlayResult(url: _stream, parse: 1);
    final opening = openVodPlayer(
      context,
      app,
      _session(),
      startExternalProcess: launch,
    );
    for (var i = 0; i < 45; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(source.calls, [('line', 'raw-8')]);
    expect(launches, [
      ['--start=75', _stream],
    ]);
    expect(find.byType(PlayerPage), findsNothing);
    expect(app.historyFor('source', 'series')!.rawUrl, 'raw-8');
    await opening;
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
