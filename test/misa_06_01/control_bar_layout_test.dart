// MISA-06-01 V3：控制栏按宽度优先级重排，窄屏折叠到「更多」，不横向滚动、
// 不缩小热区；内容选择与倍速在常见宽度直接可达。
import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/core/app_variant.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/cms_source.dart';
import 'package:kniephos/services/jar_spider_service.dart';
import 'package:kniephos/services/js_spider_service.dart';
import 'package:kniephos/services/live_service.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/player/player_assistant_prefs.dart';
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/services/viewer/member_runtime.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/pages/player/android_video_release.dart';
import 'package:kniephos/ui/pages/player_page.dart';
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

class _Platform extends VideoPlayerPlatform {
  final List<StreamController<VideoEvent>> _events = [];
  Completer<void>? release;
  int releaseCount = 0;
  final shutdown = <String>[];
  VideoViewType? viewType;
  final List<double> speeds = <double>[];

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    viewType = options.viewType;
    final id = _events.length;
    // 在测试时钟中完成取消订阅，才能继续观察平台 dispose 的时序。
    _events.add(StreamController<VideoEvent>(onCancel: () async {}));
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _events[playerId].stream;

  @override
  Future<void> dispose(int playerId) async {
    shutdown.add('dispose');
    releaseCount++;
    if (release != null) await release!.future;
    if (!_events[playerId].isClosed) unawaited(_events[playerId].close());
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {
    if (volume == 0) shutdown.add('mute');
  }

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {
    speeds.add(speed);
  }

  @override
  Future<void> play(int playerId) async {}

  @override
  Future<void> pause(int playerId) async {
    shutdown.add('pause');
  }

  @override
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Future<Duration> getPosition(int playerId) async =>
      const Duration(seconds: 30);

  @override
  Widget buildViewWithOptions(VideoViewOptions options) => const SizedBox();

  void initialized() => _events.last.add(
    VideoEvent(
      eventType: VideoEventType.initialized,
      duration: const Duration(seconds: 240),
      size: const Size(640, 360),
    ),
  );
}

Future<AppState> _app() async {
  final http = AppHttp();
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
  return app;
}

Future<void> _openAt(
  WidgetTester tester,
  AppState app,
  String path,
  Size size, {
  double textScale = 1,
  EdgeInsets padding = EdgeInsets.zero,
  bool route = false,
  VoidCallback? onDetailTap,
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  final episodes = [Episode(name: '第1集', url: path)];
  await tester.pumpWidget(
    AppScope(
      state: app,
      child: MaterialApp(
        initialRoute: route ? '/detail/player' : '/',
        builder: (context, child) => AndroidVideoReturnFrame(child: child!),
        routes: {
          if (route) '/': (_) => const Scaffold(body: Text('首页')),
          if (route)
            '/detail': (_) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: onDetailTap,
                  child: const Text('详情页'),
                ),
              ),
            ),
          (route ? '/detail/player' : '/'): (ctx) => MediaQuery(
            data: MediaQueryData(
              size: route ? MediaQuery.sizeOf(ctx) : size,
              devicePixelRatio: 1,
              padding: padding,
              textScaler: TextScaler.linear(textScale),
            ),
            child: PlayerPage(
              session: PlayerSession(
                detail: VodDetail(
                  id: 'show',
                  name: '控制栏测试剧',
                  flags: ['线路'],
                  episodes: {'线路': episodes},
                  sourceKey: 'site',
                ),
                site: _site,
                flag: '线路',
                episodeIndex: 0,
                episodes: episodes,
                initialPlay: PlayResult(url: path),
              ),
            ),
          ),
        },
      ),
    ),
  );
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _showControls(WidgetTester tester) async {
  if (find.byKey(const ValueKey('chrome-action-episodes')).evaluate().isEmpty) {
    await tester.tapAt(tester.getCenter(find.byType(PlayerPage)));
    await tester.pump(const Duration(milliseconds: 300));
  }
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

  for (final systemBack in [true, false]) {
    testWidgets(
      'Android 已横屏不再显示全屏按钮，${systemBack ? "系统返回" : "连续点击返回"}立即回到可操作的详情页，释放后再转屏',
      (tester) async {
        final app = await _app();
        app.playerSettings = app.playerSettings.copyWith(
          useFfmpeg: false,
          autoLandscape: true,
        );
        final platform = _Platform()..release = Completer<void>();
        final previous = VideoPlayerPlatform.instance;
        VideoPlayerPlatform.instance = platform;
        final messenger = tester.binding.defaultBinaryMessenger;
        final orientations = <List<dynamic>>[];
        const device = MethodChannel('com.kniephos.kniephos/sleep_inhibitor');
        final surfaceDetached = Completer<void>();
        var detailTaps = 0;
        var rotations = 0;
        messenger.setMockMethodCallHandler(device, (call) async {
          if (call.method == 'videoDisplayRotation') {
            return rotations++ == 0 ? 0 : (systemBack ? 1 : 3);
          }
          if (call.method == 'awaitVideoSurfaceDisposal') {
            platform.shutdown.add('surface');
            await surfaceDetached.future;
          }
          return null;
        });
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'SystemChrome.setPreferredOrientations') {
            orientations.add(call.arguments as List<dynamic>);
          }
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(device, null);
          messenger.setMockMethodCallHandler(SystemChannels.platform, null);
          VideoPlayerPlatform.instance = previous;
          tester.view.reset();
        });
        await _openAt(
          tester,
          app,
          'https://example.test/local.mp4',
          kMisaTv ? const Size(900, 412) : const Size(412, 900),
          padding: const EdgeInsets.only(left: 32),
          route: true,
          onDetailTap: () => detailTaps++,
        );
        tester.view.physicalSize = systemBack
            ? const Size(900, 412)
            : const Size(781, 360);
        platform.initialized();
        await tester.pump(const Duration(milliseconds: 300));
        await _showControls(tester);
        expect(find.byTooltip('全屏（F / Enter）'), findsNothing);
        expect(find.byIcon(Icons.fullscreen_rounded), findsNothing);
        expect(
          find.byTooltip('切换至竖屏'),
          kMisaTv ? findsNothing : findsOneWidget,
        );
        expect(orientations.last, contains('DeviceOrientation.landscapeLeft'));
        expect(platform.viewType, VideoViewType.platformView);
        if (!kMisaTv) {
          final back = tester.getRect(
            find.ancestor(
              of: find.byTooltip('返回'),
              matching: find.byType(IconButton),
            ),
          );
          final title = tester.getRect(find.text('控制栏测试剧'));
          final subtitle = tester.getRect(find.textContaining('第1集 · 测试源'));
          expect(title.left, closeTo(back.right + (systemBack ? 8 : 0), 0.1));
          expect(subtitle.left, closeTo(title.left, 0.1));
        }
        platform.shutdown.clear();
        if (systemBack) {
          await tester.binding.handlePopRoute();
        } else {
          final back = tester.widget<IconButton>(
            find
                .ancestor(
                  of: find.byIcon(Icons.arrow_back_rounded),
                  matching: find.byType(IconButton),
                )
                .first,
          );
          back.onPressed!();
          back.onPressed!();
        }
        await tester.pump();
        if (kMisaTv) {
          await tester.pump(const Duration(milliseconds: 600));
          await tester.pump();
        }
        expect(find.byType(PlayerPage), findsNothing);
        expect(find.text('详情页'), findsOneWidget);
        final frame = find
            .descendant(
              of: find.byType(AndroidVideoReturnFrame),
              matching: find.byType(RotatedBox),
            )
            .first;
        if (!kMisaTv) {
          expect(
            tester.widget<RotatedBox>(frame).quarterTurns % 4,
            systemBack ? 3 : 1,
          );
          expect(
            MediaQuery.orientationOf(tester.element(find.text('详情页'))),
            Orientation.portrait,
          );
          await tester.tap(find.text('详情页'));
          await tester.pump();
          expect(detailTaps, 1);
        }
        // 详情页已可操作，模拟 Android 还要 3 秒才能解绑旧视频。
        await tester.pump(const Duration(seconds: 3));
        expect(
          platform.shutdown,
          containsAllInOrder(['pause', 'mute', 'surface']),
        );
        expect(platform.shutdown.where((e) => e == 'surface'), hasLength(1));
        expect(platform.releaseCount, 0);
        expect(orientations.where((items) => items.isEmpty), isEmpty);
        surfaceDetached.complete();
        for (var frame = 0; frame < 8 && platform.releaseCount == 0; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(tester.takeException(), isNull);
        expect(platform.releaseCount, 1);
        expect(orientations.where((items) => items.isEmpty), isEmpty);
        platform.release!.complete();
        await tester.pump();
        if (kMisaTv) {
          expect(orientations.where((items) => items.isEmpty), isEmpty);
          expect(
            orientations.last,
            contains('DeviceOrientation.landscapeLeft'),
          );
        } else {
          expect(orientations.where((items) => items.isEmpty), hasLength(1));
          // Android 回复方向请求和真正改变窗口尺寸并不在同一帧。
          await tester.pump(const Duration(milliseconds: 180));
          expect(find.text('详情页'), findsOneWidget);
          expect(
            MediaQuery.orientationOf(tester.element(find.text('详情页'))),
            Orientation.portrait,
          );
          tester.view.physicalSize = const Size(412, 900);
          await tester.pump();
          expect(tester.widget<RotatedBox>(frame).quarterTurns, 0);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 600));
          expect(find.byType(PlayerPage), findsNothing);
          expect(orientations.where((items) => items.isEmpty), hasLength(1));
          expect(platform.releaseCount, 1);
        }
        expect(find.text('详情页'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 26));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  for (final size in const [
    Size(360, 800),
    Size(800, 360),
    Size(900, 600),
    Size(1000, 600),
    Size(1280, 587),
    Size(1366, 768),
    Size(1920, 1080),
  ]) {
    testWidgets(
      '${size.width.round()}×${size.height.round()} 控制栏不溢出且主操作可达',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('misa-0601-bar-');
        addTearDown(() {
          try {
            dir.deleteSync(recursive: true);
          } catch (_) {}
        });
        final file = File('${dir.path}/v.mp4')..writeAsBytesSync([0, 1, 2]);
        final app = await _app();
        final platform = _Platform();
        final previous = VideoPlayerPlatform.instance;
        VideoPlayerPlatform.instance = platform;
        addTearDown(() => VideoPlayerPlatform.instance = previous);
        await _openAt(tester, app, file.path, size);
        platform.initialized();
        await tester.pump(const Duration(milliseconds: 300));
        await _showControls(tester);
        expect(tester.takeException(), isNull);
        final episodes = find.byKey(const ValueKey('chrome-action-episodes'));
        final speed = find.byKey(const ValueKey('chrome-action-speed'));
        final quality = find.byKey(const ValueKey('player-quality-button'));
        expect(episodes, findsOneWidget);
        expect(quality, findsOneWidget);
        expect(speed, findsOneWidget);
        // 「更多」的 key 取决于底栏实际可用宽度（视口减去内边距），
        // 900/1000 两侧都要求按钮存在；≥1000 视口必须已经切到宽版 key。
        final moreWide = find.byKey(const ValueKey('player-more-button'));
        final moreNarrow = find.byKey(const ValueKey('narrow-more-button'));
        final more = moreWide.evaluate().isNotEmpty ? moreWide : moreNarrow;
        expect(more, findsOneWidget);
        if (size.width >= 1000) expect(moreWide, findsOneWidget);
        if (size.width < 900) expect(moreNarrow, findsOneWidget);
        expect(find.byTooltip('全屏（F / Enter）'), findsOneWidget);
        if (size.width >= 760) {
          expect(
            find.byKey(const ValueKey('chrome-action-lines')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('chrome-action-danmaku')),
            findsOneWidget,
          );
        } else {
          expect(
            find.byKey(const ValueKey('chrome-action-lines')),
            findsNothing,
          );
        }
        // 组内 6px 间距：相邻动作不重叠、不压住点击区域。
        final a = tester.getRect(episodes);
        final b = tester.getRect(speed);
        final gap = b.left - a.right;
        expect(gap, greaterThanOrEqualTo(4));
        expect(a.height, greaterThanOrEqualTo(32));
        // 同一层所有主操作互不重叠，且都在可视区内。
        final rects = <Rect>[
          tester.getRect(quality),
          for (final key in [
            'chrome-action-episodes',
            'chrome-action-speed',
            if (size.width >= 760) 'chrome-action-lines',
            if (size.width >= 760) 'chrome-action-danmaku',
          ])
            if (find.byKey(ValueKey(key)).evaluate().isNotEmpty)
              tester.getRect(find.byKey(ValueKey(key))),
          tester.getRect(more),
        ];
        for (var i = 0; i < rects.length; i++) {
          for (var j = i + 1; j < rects.length; j++) {
            expect(
              rects[i].deflate(1).overlaps(rects[j].deflate(1)),
              isFalse,
              reason: '主操作不能互相遮挡',
            );
          }
          expect(rects[i].left, greaterThanOrEqualTo(0));
          expect(rects[i].right, lessThanOrEqualTo(size.width));
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 3));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      // TV 语义下选集/线路由遥控菜单承载，桌面/手机底栏布局不适用。
      skip: kMisaTv,
    );
  }

  testWidgets(
    '用户自定义顺序与隐藏优先于默认布局',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('misa-0601-bar-order-');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final file = File('${dir.path}/v.mp4')..writeAsBytesSync([0, 1, 2]);
      final app = await _app();
      final order = [
        ChromeActionId.speed,
        ChromeActionId.episodes,
        ...kDefaultChromeOrder.where(
          (id) => id != ChromeActionId.speed && id != ChromeActionId.episodes,
        ),
      ];
      await PlayerChromePrefs(
        order: order,
        hidden: {ChromeActionId.danmaku},
      ).save(app.store);
      final platform = _Platform();
      final previous = VideoPlayerPlatform.instance;
      VideoPlayerPlatform.instance = platform;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      await _openAt(tester, app, file.path, const Size(1280, 587));
      platform.initialized();
      await tester.pump(const Duration(milliseconds: 300));
      await _showControls(tester);
      final speed = find.byKey(const ValueKey('chrome-action-speed'));
      final episodes = find.byKey(const ValueKey('chrome-action-episodes'));
      expect(speed, findsOneWidget);
      expect(episodes, findsOneWidget);
      expect(
        tester.getRect(speed).left,
        lessThan(tester.getRect(episodes).left),
        reason: '用户把倍速排到选集前，底栏应尊重顺序',
      );
      // 用户主动隐藏的弹幕不应因宽屏余量被重新放回底栏。
      expect(find.byKey(const ValueKey('chrome-action-danmaku')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 3));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    skip: kMisaTv,
  );

  testWidgets(
    '大字体 1.6× 与刘海安全区：控制栏不溢出、主操作仍可达',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('misa-0601-bar-safe-');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final file = File('${dir.path}/v.mp4')..writeAsBytesSync([0, 1, 2]);
      final app = await _app();
      final platform = _Platform();
      final previous = VideoPlayerPlatform.instance;
      VideoPlayerPlatform.instance = platform;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      await _openAt(
        tester,
        app,
        file.path,
        const Size(1280, 587),
        textScale: 1.6,
        padding: const EdgeInsets.only(top: 24, bottom: 12),
      );
      platform.initialized();
      await tester.pump(const Duration(milliseconds: 300));
      await _showControls(tester);
      expect(tester.takeException(), isNull);
      final episodes = find.byKey(const ValueKey('chrome-action-episodes'));
      final speed = find.byKey(const ValueKey('chrome-action-speed'));
      expect(episodes, findsOneWidget);
      expect(speed, findsOneWidget);
      expect(find.byKey(const ValueKey('player-more-button')), findsOneWidget);
      expect(find.byTooltip('全屏（F / Enter）'), findsOneWidget);
      // 安全区不吞掉底栏：主操作完整落在安全区之上。
      final bar = tester.getRect(episodes);
      expect(bar.bottom, lessThanOrEqualTo(587 - 12));
      expect(bar.top, greaterThanOrEqualTo(24));
      final close = tester.getRect(find.byTooltip('全屏（F / Enter）'));
      expect(close.right, lessThanOrEqualTo(1280));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 3));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    skip: kMisaTv,
  );
}
