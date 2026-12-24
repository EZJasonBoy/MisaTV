// MISA-05-02 A/C2：媒体服务器条目播放必须落在真实 itemId 上，并在播放后
// 留下 `media:<serverId>|<itemId>` 历史，供 C 的同步队列读取；WebDAV 等
// 外来直链仍是临时会话。
import 'dart:async';

import 'package:http/http.dart' as net;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/models/media_server.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/models/user_data.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/cms_source.dart';
import 'package:kniephos/services/jar_spider_service.dart';
import 'package:kniephos/services/js_spider_service.dart';
import 'package:kniephos/services/live_service.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/services/viewer/member_runtime.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/immersive/immersive_history_page.dart';
import 'package:kniephos/ui/immersive/immersive_widgets.dart';
import 'package:kniephos/ui/pages/history_page.dart';
import 'package:kniephos/ui/pages/player_page.dart';
import 'package:kniephos/ui/pages/media_library_page.dart';
import 'package:kniephos/ui/raw_play.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

const _site = SourceBean(key: 'site', name: '测试源', type: 1, api: '');

class _Source extends SourceService {
  _Source(AppHttp http)
    : super(
        CmsSource(http),
        JsSpiderService(),
        PySpiderService(),
        JarSpiderService(http: http),
      );
}

class _VideoPlatform extends VideoPlayerPlatform {
  final List<StreamController<VideoEvent>> _events = [];
  final List<String?> opened = [];
  final seeks = <Duration>[];
  Duration position = Duration.zero;

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final id = _events.length;
    _events.add(StreamController<VideoEvent>());
    opened.add(options.dataSource.uri);
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _events[playerId].stream;

  @override
  Future<void> dispose(int playerId) async {
    if (!_events[playerId].isClosed) unawaited(_events[playerId].close());
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<void> play(int playerId) async {}

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    seeks.add(position);
    this.position = position;
  }

  @override
  Future<Duration> getPosition(int playerId) async => position;

  @override
  Widget buildViewWithOptions(VideoViewOptions options) => const SizedBox();

  void initialized({Duration duration = const Duration(seconds: 240)}) =>
      _events.last.add(
        VideoEvent(
          eventType: VideoEventType.initialized,
          duration: duration,
          size: const Size(640, 360),
        ),
      );
}

Future<AppState> _app({
  int? viewsError,
  MediaServerKind kind = MediaServerKind.jellyfin,
}) async {
  final http = AppHttp(
    client: MockClient((request) async {
      switch (request.url.path) {
        case '/Users/user/Views':
          if (viewsError != null) return net.Response('{}', viewsError);
          return net.Response(
            '{"Items":[{"Id":"collection","Name":"Movies"}]}',
            200,
          );
        case '/Users/user/Items':
          return net.Response(
            '{"Items":[{"Id":"item-42","Name":"Demo movie","Type":"Movie"}]}',
            200,
          );
        case '/Items/item-42/PlaybackInfo':
          return net.Response(
            '{"MediaSources":[{"Id":"source-23","Container":"mp4"}],"PlaySessionId":"session-65"}',
            200,
          );
        default:
          return net.Response('{}', 404);
      }
    }),
  );
  final source = _Source(http);
  final store = await LocalStore.create();
  final app = AppState(
    store: store,
    http: http,
    sourceService: source,
    searchService: SearchService(source),
    liveService: LiveService(http, source),
    driveTokens: <String, String>{},
  );
  final runtime = await ViewerMemberRuntime.bootstrap(store);
  app.viewerRuntime = runtime;
  app.activeViewerId = runtime.activeViewerId;
  app.debugSetConfig(const SiteConfig(sites: [_site]));
  await app.saveMediaServer(
    MediaServer(
      id: 'srv1',
      kind: kind,
      name: '家里',
      baseUrl: 'http://127.0.0.1:8096',
      apiKey: 'dummy-token',
      userId: 'user',
    ),
  );
  return app;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  const windowChannel = MethodChannel('window_manager');
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowChannel, (call) async {
          switch (call.method) {
            case 'isMaximized':
            case 'isFullScreen':
            case 'isPreventClose':
              return false;
          }
          return null;
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowChannel, null);
  });

  for (final (immersive, fromStart) in [
    (false, false),
    (true, false),
    (true, true),
  ]) {
    testWidgets(
      fromStart
          ? '沉浸历史的从头播放不套用旧进度'
          : immersive
          ? '沉浸历史从本地进度续播 Jellyfin 电影，丢弃旧链接'
          : '普通历史仅凭 Emby 条目编号续播，保留原剧集序号',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);
        final app = await _app(
          kind: immersive ? MediaServerKind.jellyfin : MediaServerKind.emby,
        );
        final item = HistoryItem(
          key: 'media:srv1|item-42',
          name: '测试影片',
          updatedAt: 123,
          sourceKey: 'media:srv1',
          vodId: 'item-42',
          episodeName: immersive ? '正片' : 'S01 E08',
          episodeIndex: immersive ? 0 : 7,
          url: immersive
              ? 'https://old.invalid/Videos/item-42/stream?token=expired'
              : '',
          headers: const {'Authorization': 'expired'},
          positionMs: 93000,
          durationMs: 240000,
        );
        app.history = [item];
        final platform = _VideoPlatform();
        final previous = VideoPlayerPlatform.instance;
        VideoPlayerPlatform.instance = platform;
        addTearDown(() => VideoPlayerPlatform.instance = previous);
        await tester.pumpWidget(
          AppScope(
            state: app,
            child: MaterialApp(
              home: Scaffold(
                body: immersive
                    ? const ImmersiveHistoryPage()
                    : const HistoryPage(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        final card = immersive
            ? find.byType(ImmersiveCard)
            : find.byKey(ValueKey((app.activeMemberKey, item.key)));
        if (fromStart) {
          await tester.longPress(card);
          await tester.pumpAndSettle();
          await tester.tap(find.text('从头播放'));
        } else {
          await tester.tap(card);
        }
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.byType(PlayerPage), findsOneWidget);
        final session = tester
            .widget<PlayerPage>(find.byType(PlayerPage))
            .session;
        expect(
          session.episodes.single.url,
          'http://127.0.0.1:8096/Videos/item-42/stream',
        );
        expect(session.initialPlay?.headers, isEmpty);
        expect(session.loadFullDetail, isNull);
        expect(platform.opened.single, contains('/Videos/item-42/stream.mp4'));
        expect(platform.opened.single, contains('PlaySessionId=session-65'));
        platform.initialized();
        for (var i = 0; i < 14; i++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
        if (fromStart) {
          expect(platform.seeks, isEmpty);
        } else {
          expect(platform.seeks, contains(const Duration(seconds: 93)));
        }
        final saved = app.historyFor(item.sourceKey, item.vodId)!;
        expect(saved.episodeIndex, item.episodeIndex);
        expect(saved.episodeName, item.episodeName);
        expect(saved.positionMs, fromStart ? 0 : 93000);
        expect(saved.rawUrl, session.episodes.single.url);
        expect(saved.headers, isEmpty);
        expect(saved.toJson().toString(), isNot(contains('session-65')));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 26));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );
  }

  testWidgets('原服务器已删除或条目标识无效时，不复用历史直链或改用其他服务器', (tester) async {
    final app = await _app();
    final item = HistoryItem(
      key: 'media:removed|item-42',
      name: '原服务器已移除',
      updatedAt: 100,
      sourceKey: 'media:removed',
      vodId: 'item-42',
      url: 'https://old.invalid/Videos/item-42/stream',
    );
    const invalid = HistoryItem(
      key: 'media:srv1|bad/id',
      name: '条目无效',
      updatedAt: 101,
      sourceKey: 'media:srv1',
      vodId: 'bad/id',
    );
    app.history = [item, invalid];
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: const MaterialApp(home: Scaffold(body: HistoryPage())),
      ),
    );
    for (final entry in [item, invalid]) {
      await tester.tap(find.byKey(ValueKey((app.activeMemberKey, entry.key))));
      await tester.pumpAndSettle();
      expect(find.byType(PlayerPage), findsNothing);
      expect(
        find.textContaining(entry == item ? '原媒体服务器已移除' : '媒体条目标识无效'),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('服务器播放写入 media:<server>|<itemId> 历史', (tester) async {
    final app = await _app();
    final platform = _VideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: const MaterialApp(home: Scaffold(body: Text('宿主'))),
      ),
    );
    unawaited(
      openRawPlayback(
        tester.element(find.text('宿主')),
        title: '服务器剧',
        subtitle: 'Jellyfin · 家里',
        episodes: const [
          Episode(
            name: '第1集',
            url: 'http://127.0.0.1:8096/Videos/item-42/stream?static=true',
          ),
        ],
        sourceKey: 'media:srv1',
        flag: '家里',
      ),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(PlayerPage), findsOneWidget);
    final page = tester.widget<PlayerPage>(find.byType(PlayerPage));
    expect(page.session.detail.id, 'item-42');
    expect(page.session.ephemeral, isFalse);
    expect(platform.opened.single, contains('/Videos/item-42/stream.mp4'));
    expect(platform.opened.single, contains('MediaSourceId=source-23'));
    expect(platform.opened.single, contains('PlaySessionId=session-65'));
    platform.initialized();
    platform.position = const Duration(milliseconds: 60000);
    for (var i = 0; i < 14; i++) {
      await tester.pump(const Duration(milliseconds: 500));
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    final history = app.historyFor('media:srv1', 'item-42');
    expect(history, isNotNull);
    expect(history!.positionMs, greaterThan(0));
    expect(history.toJson().toString(), isNot(contains('dummy-token')));
    await tester.pump(const Duration(seconds: 26));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('媒体库实际条目 → 播放器按条目取源', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);
    final app = await _app();
    final platform = _VideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: const MaterialApp(home: MediaLibraryPage()),
      ),
    );
    await tester.pumpAndSettle();
    expect(platform.opened, isEmpty);
    await tester.tap(find.text('Demo movie'));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(PlayerPage), findsOneWidget);
    final uri = Uri.parse(platform.opened.single!);
    expect(uri.path, '/Videos/item-42/stream.mp4');
    expect(uri.queryParameters['MediaSourceId'], 'source-23');
    expect(uri.queryParameters['PlaySessionId'], 'session-65');
    platform.initialized();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 26));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('读取媒体库 401 可以直接重新登录或修正 API Key，取消不清除原设置', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(900, 720);
    addTearDown(tester.view.reset);
    final app = await _app(viewsError: 401);
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: const MaterialApp(home: MediaLibraryPage()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('HTTP 401'), findsOneWidget);
    expect(find.textContaining('网盘'), findsNothing);
    await tester.tap(find.text('重新登录'));
    await tester.pumpAndSettle();
    expect(find.text('登录并保存'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑 API Key'));
    await tester.pumpAndSettle();
    expect(find.text('用户 ID（可选）'), findsOneWidget);
    await tester.ensureVisible(find.text('测试连接'));
    await tester.tap(find.text('测试连接'));
    await tester.pumpAndSettle();
    expect(find.textContaining('连接失败：Jellyfin 认证失败（HTTP 401）'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(app.mediaServers.servers.single.apiKey, 'dummy-token');
  });

  testWidgets('添加媒体服务器展示账号登录，拒绝明文远端地址并清除密码', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);
    final app = await _app();
    await app.removeMediaServer('srv1');
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: const MaterialApp(home: MediaLibraryPage()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('添加服务器'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('账号登录'));
    await tester.pumpAndSettle();
    Finder input(String label) => find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.labelText == label,
    );
    await tester.enterText(input('服务器地址'), 'http://example.invalid');
    await tester.enterText(input('用户名'), 'user');
    await tester.enterText(input('密码'), 'temporary');
    expect(tester.widget<TextField>(input('密码')).obscureText, isTrue);
    await tester.tap(find.text('登录并保存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('账号登录需要 HTTPS'), findsOneWidget);
    expect(tester.widget<TextField>(input('密码')).controller!.text, isEmpty);
    expect(app.mediaServers.servers, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('WebDAV 直链仍是临时会话', (tester) async {
    final app = await _app();
    final platform = _VideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: const MaterialApp(home: Scaffold(body: Text('宿主'))),
      ),
    );
    unawaited(
      openRawPlayback(
        tester.element(find.text('宿主')),
        title: '直链文件',
        subtitle: 'WebDAV · 目录',
        episodes: const [
          Episode(name: '电影.mp4', url: 'http://127.0.0.1:9/dav/movie.mp4'),
        ],
        sourceKey: 'dav',
        flag: '目录',
      ),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final page = tester.widget<PlayerPage>(find.byType(PlayerPage));
    expect(page.session.detail.id, '直链文件');
    expect(page.session.ephemeral, isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 26));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
