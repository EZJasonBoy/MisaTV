import 'dart:async';
import 'dart:io' show HttpOverrides;
import 'dart:ui' show ImageByteFormat, PointerDeviceKind;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart' show VideoPlayer;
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
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/relay/local_relay.dart';
import 'package:kniephos/services/relay/play_response_watch.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/services/viewer/member_runtime.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/pages/player_page.dart';
import 'package:kniephos/ui/pages/player/chrome_visibility.dart';
import 'package:kniephos/ui/widgets/volume_hud.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

const _site = SourceBean(key: 'source', name: '测试源', type: 1, api: '');

const _detail = VodDetail(
  id: 'show',
  name: '测试剧',
  sourceKey: 'source',
  flags: ['A', 'B'],
  episodes: {
    'A': [Episode(name: '第1集', url: 'A1'), Episode(name: '第2集', url: 'A2')],
    'B': [Episode(name: '第1集', url: 'B1'), Episode(name: '第2集', url: 'B2')],
  },
);

class _LifecycleSource extends SourceService {
  _LifecycleSource(AppHttp http, this.onResolve)
    : super(
        CmsSource(http),
        JsSpiderService(),
        PySpiderService(),
        JarSpiderService(http: http),
      );

  final Future<PlayResult> Function(String rawUrl) onResolve;
  final List<String> resolveRequests = [];

  @override
  Future<PlayResult> resolvePlay({
    required SourceBean site,
    required SiteConfig config,
    required String flag,
    required String rawUrl,
    bool jarReady = false,
  }) {
    resolveRequests.add(rawUrl);
    return onResolve(rawUrl);
  }
}

class _LifecycleVideoPlatform extends VideoPlayerPlatform {
  final List<StreamController<VideoEvent>> _events = [];
  final List<String?> openedUris = [];
  final seekPositions = <int, Duration>{};
  final List<String> callLog = [];
  final Set<int> playing = {};
  final Map<int, double> volumes = {};

  /// 平台层收到事件订阅取消（video_player 的 dispose 会取消订阅）。
  final List<int> subscriptionCancels = [];

  /// 平台层收到 dispose 调用的记录，用以下断言「旧内核只释放一次」。
  final List<int> disposeCalls = [];
  final Map<int, Completer<void>> disposeGates = {};
  final Map<int, Completer<void>> seekGates = {};

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final id = _events.length;
    // onCancel 必须立即完成：FakeAsync 下返回未完成 Future 会让 dispose 挂住。
    _events.add(
      StreamController<VideoEvent>(
        onCancel: () async {
          subscriptionCancels.add(id);
        },
      ),
    );
    openedUris.add(options.dataSource.uri);
    callLog.add('create:$id');
    return id;
  }

  bool hasListener(int id) => _events[id].hasListener;

  void finishOpen(int id) {
    _events[id].add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: const Duration(minutes: 12),
        size: const Size(640, 360),
      ),
    );
  }

  void buffering(int id, bool active) {
    _events[id].add(
      VideoEvent(
        eventType: active
            ? VideoEventType.bufferingStart
            : VideoEventType.bufferingEnd,
      ),
    );
  }

  void emitError(int id) {
    _events[id].addError(
      PlatformException(code: 'VideoError', message: '模拟内核错误'),
    );
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _events[playerId].stream;

  @override
  Future<void> dispose(int playerId) async {
    callLog.add('dispose:$playerId');
    disposeCalls.add(playerId);
    final gate = disposeGates[playerId];
    if (gate != null) await gate.future;
    if (!_events[playerId].isClosed) unawaited(_events[playerId].close());
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {
    callLog.add('looping:$playerId');
  }

  @override
  Future<void> setVolume(int playerId, double volume) async {
    callLog.add('volume:$playerId');
    volumes[playerId] = volume;
  }

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {
    callLog.add('speed:$playerId');
  }

  @override
  Future<void> play(int playerId) async {
    callLog.add('play:$playerId');
    playing.add(playerId);
  }

  @override
  Future<void> pause(int playerId) async {
    callLog.add('pause:$playerId');
    playing.remove(playerId);
  }

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    seekPositions[playerId] = position;
    callLog.add('seek:$playerId');
    final gate = seekGates[playerId];
    if (gate != null) await gate.future;
  }

  Duration reportedPosition = Duration.zero;
  @override
  Future<Duration> getPosition(int playerId) async => reportedPosition;

  @override
  Widget buildViewWithOptions(VideoViewOptions options) => const SizedBox();
}

Future<AppState> _app(_LifecycleSource source, AppHttp http) async => AppState(
  store: await LocalStore.create(),
  http: http,
  sourceService: source,
  searchService: SearchService(source),
  liveService: LiveService(http, source),
  driveTokens: <String, String>{},
);

Widget _wrap(AppState app, Widget home) => AppScope(
  state: app,
  child: MaterialApp(theme: ThemeData.dark(useMaterial3: true), home: home),
);

PlayerPage _page({
  PlayResult? initialPlay,
  bool ephemeral = false,
  int startPositionMs = 0,
}) => PlayerPage(
  session: PlayerSession(
    detail: _detail,
    site: _site,
    flag: 'A',
    episodeIndex: 0,
    episodes: _detail.episodeList('A'),
    initialPlay: initialPlay,
    startPositionMs: startPositionMs,
    ephemeral: ephemeral,
  ),
);

Future<void> _pump(WidgetTester tester, [int frames = 8]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

void _tapNext(WidgetTester tester) {
  final buttons = tester
      .widgetList<IconButton>(
        find.byWidgetPredicate(
          (widget) => widget is IconButton && widget.tooltip == '下一集',
        ),
      )
      .toList();
  expect(buttons, isNotEmpty);
  final enabled = buttons.firstWhere((button) => button.onPressed != null);
  enabled.onPressed!();
}

void _expectNoPageException(WidgetTester tester) {
  expect(tester.takeException(), isNull);
}

// 黑底白色圆按钮的外沿应有过渡色。只测圆周附近，避开中间的图标。
Future<int> _blendedEdgePixels(
  RenderRepaintBoundary boundary,
  Offset center,
  double radius,
  double scale,
) async {
  final image = await boundary.toImage(pixelRatio: scale);
  try {
    final pixels = (await image.toByteData(format: ImageByteFormat.rawRgba))!;
    final origin = center * scale;
    final r = radius * scale;
    final bounds = Rect.fromCircle(center: origin, radius: r + 1);
    var count = 0;
    for (var y = bounds.top.floor(); y < bounds.bottom; y++) {
      for (var x = bounds.left.floor(); x < bounds.right; x++) {
        final distance = (Offset(x + 0.5, y + 0.5) - origin).distance;
        if ((distance - r).abs() > 1) continue;
        final red = pixels.getUint8(4 * (y * image.width + x));
        if (red > 20 && red < 220) count++;
      }
    }
    return count;
  } finally {
    image.dispose();
  }
}

// Widget 测试默认拦截 HTTP。这里只向测试启动的回环中继发请求。
class _LoopbackOverrides extends HttpOverrides {}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  void mockDesktopWindow(WidgetTester tester) {
    const window = MethodChannel('window_manager');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(window, (_) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(window, null));
  }

  testWidgets('macOS 点播点击进入播放器，初始化、暂停、继续、返回释放取流会话', (tester) async {
    mockDesktopWindow(tester);
    final http = AppHttp();
    addTearDown(http.close);
    final source = _LifecycleSource(
      http,
      (raw) async => PlayResult(url: 'https://example.invalid/$raw.mp4'),
    );
    final app = await _app(source, http);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    final relay = LocalRelay.instance;
    await tester.runAsync(() async {
      await relay.start(
        fileRoot: '',
        driveTokens: () => {},
        rules: () => [],
        purifyEnabled: () => false,
      );
    });
    addTearDown(relay.stop);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 810);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _wrap(
        app,
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () =>
                  Navigator.of(context)
                      .push(MaterialPageRoute<void>(builder: (_) => _page())),
              child: const Text('点播样片'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('点播样片'));
    await _pump(tester, 25);
    expect(platform.openedUris, hasLength(1));
    final url = platform.openedUris.single!;
    expect(Uri.parse(url).path, '/play');
    expect(Uri.parse(url).queryParameters['vod'], isNotEmpty);
    platform.finishOpen(0);
    await _pump(tester);
    expect(platform.playing, contains(0));
    await tester.tap(find.byTooltip('暂停'));
    await _pump(tester, 22);
    expect(platform.playing, isEmpty);
    await tester.tap(find.byTooltip('播放'));
    await _pump(tester, 22);
    expect(platform.playing, contains(0));
    await tester.binding.handlePopRoute();
    await _pump(tester, 60);
    expect(find.text('点播样片'), findsOneWidget);
    final status = await tester.runAsync(() async {
      final client = _LoopbackOverrides().createHttpClient(null);
      try {
        final response = await (await client.getUrl(Uri.parse(url))).close();
        await response.drain<void>();
        return response.statusCode;
      } finally {
        client.close(force: true);
      }
    });
    expect(status, 403);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 4));
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final immersive in [false, true]) {
    testWidgets(
      'Windows 顶栏在线路后显示分辨率，播放操作只在底栏显示，沉浸模式=$immersive',
      (tester) async {
        const window = MethodChannel('window_manager');
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(window, (_) async => false);
        addTearDown(() => messenger.setMockMethodCallHandler(window, null));
        final http = AppHttp();
        addTearDown(http.close);
        final source = _LifecycleSource(
          http,
          (raw) async => PlayResult(url: 'https://example.invalid/$raw.mp4'),
        );
        final app = await _app(source, http);
        app.playerSettings = app.playerSettings.copyWith(
          immersiveMode: immersive,
        );
        final platform = _LifecycleVideoPlatform();
        final previous = VideoPlayerPlatform.instance;
        VideoPlayerPlatform.instance = platform;
        addTearDown(() => VideoPlayerPlatform.instance = previous);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1440, 810);
        addTearDown(tester.view.reset);
        await tester.pumpWidget(_wrap(app, _page()));
        await _pump(tester);
        final loading = find.byKey(const ValueKey('player-loading'));
        final center = find.byKey(const ValueKey('player-center-controls'));
        expect(loading, findsOneWidget);
        expect(center, findsNothing);
        expect(find.text('第1集 · 测试源 · A'), findsOneWidget);
        platform.finishOpen(0);
        await _pump(tester);
        expect(find.text('第1集 · 测试源 · A · 640×360'), findsOneWidget);
        expect(loading, findsNothing);
        expect(center, findsNothing);
        expect(find.byIcon(Icons.replay_10_rounded), findsNothing);
        expect(find.byIcon(Icons.forward_10_rounded), findsNothing);
        expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
        final pause = find.widgetWithIcon(IconButton, Icons.pause_rounded);
        expect(tester.getCenter(pause).dy, greaterThan(700));
        expect(
          tester.widget<IconButton>(pause).focusNode?.debugLabel,
          'player-chrome-entry',
        );
        await tester.tap(pause);
        await _pump(tester, 22);
        expect(platform.playing, isEmpty);
        expect(center, findsNothing);
        await tester.tap(find.byTooltip('播放'));
        await _pump(tester, 22);
        expect(platform.playing, contains(0));
        platform.buffering(0, true);
        await _pump(tester, 22);
        expect(loading, findsOneWidget);
        expect(center, findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 3));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      skip: kMisaTv,
    );
  }

  testWidgets('Android 和 TV 保留中央三键，加载时隐藏，圆形边缘平滑', (tester) async {
    const window = MethodChannel('window_manager');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(window, (_) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(window, null));
    final http = AppHttp();
    addTearDown(http.close);
    final source = _LifecycleSource(
      http,
      (raw) async => PlayResult(url: 'https://example.invalid/$raw.mp4'),
    );
    final app = await _app(source, http);
    app.playerSettings = app.playerSettings.copyWith(useFfmpeg: false);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    const frame = ValueKey('test-player-frame');
    final buttons = find.byKey(const ValueKey('player-center-controls'));
    final loading = find.byKey(const ValueKey('player-loading'));
    await tester.pumpWidget(
      _wrap(app, RepaintBoundary(key: frame, child: _page())),
    );
    await _pump(tester);
    expect(loading, findsOneWidget);
    expect(buttons, findsNothing);
    final center = tester.getCenter(loading);
    platform.finishOpen(0);
    await _pump(tester);
    expect(loading, findsNothing);
    expect(tester.getCenter(buttons), center);
    final circles = find.descendant(
      of: buttons,
      matching: find.byType(ClipOval),
    );
    expect(circles, findsNWidgets(3));
    for (final clip in tester.widgetList<ClipOval>(circles)) {
      expect(clip.clipBehavior, Clip.antiAlias);
    }
    // 取中心按钮外沿，检查不同缩放下是否有抗锯齿过渡像素。
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(frame),
    );
    final radius = tester.getSize(circles.at(1)).width / 2;
    for (final scale in [1.0, 1.25, 1.5]) {
      final count = await tester.runAsync(
        () => _blendedEdgePixels(boundary, center, radius, scale),
      );
      expect(count, greaterThan(radius * scale), reason: 'scale=$scale');
    }
    platform.buffering(0, true);
    await _pump(tester);
    expect(loading, findsNothing);
    expect(buttons, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 360));
    expect(loading, findsOneWidget);
    expect(buttons, findsNothing);
    platform.buffering(0, false);
    await _pump(tester);
    expect(loading, findsNothing);
    expect(buttons, findsOneWidget);
    await tester.tapAt(center);
    await _pump(tester, 22);
    expect(platform.playing, isEmpty);
    expect(
      find.descendant(
        of: buttons,
        matching: find.byIcon(Icons.play_arrow_rounded),
      ),
      findsOneWidget,
    );
    await tester.tapAt(center);
    await _pump(tester, 22);
    expect(platform.playing, contains(0));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('更多菜单复制当前清晰度的签名直链，切到本机中继不再允许复制', (tester) async {
    const link = 'https://example.invalid/low.m3u8?sig=a%2Fb%3D&n=1&n=2';
    final http = AppHttp();
    final source = _LifecycleSource(
      http,
      (_) async => const PlayResult(url: 'http://127.0.0.1:9978/proxy?do=play'),
    );
    final app = await _app(source, http);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final copied = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      _wrap(
        app,
        _page(
          initialPlay: const PlayResult(
            url: 'https://example.invalid/high.mp4',
            qualityLabel: '1080P',
            alternatives: [
              PlayResult(
                url: link,
                qualityLabel: '720P',
                headers: {'Cookie': 'private'},
              ),
            ],
          ),
        ),
      ),
    );
    await _pump(tester);
    platform.finishOpen(0);
    await _pump(tester);
    await tester.tap(find.byKey(const ValueKey('player-quality-button')));
    await _pump(tester, 22);
    await tester.tap(find.byKey(const ValueKey('quality-720P')));
    await _pump(tester, 26);
    platform.finishOpen(1);
    await _pump(tester);

    Future<void> copyFromMore() async {
      await tester.tap(find.byTooltip('更多').first);
      await _pump(tester, 22);
      final copy = find.text('复制视频链接');
      await tester.ensureVisible(copy);
      await tester.pump();
      await tester.tap(copy);
      await _pump(tester, 22);
    }

    await copyFromMore();
    expect(copied, [link]);
    expect(find.text('已复制视频链接'), findsOneWidget);
    expect(source.resolveRequests, isEmpty);
    expect(platform.playing, {1});
    await tester.tap(find.byTooltip('下一集').first);
    await _pump(tester, 25);
    platform.finishOpen(2);
    await _pump(tester);
    await copyFromMore();
    expect(find.text('当前视频暂无可复制的播放直链'), findsOneWidget);
    expect(copied, [link]);
    // 禁用项不会自行收起面板，退出前关闭它，归还播放器的键盘焦点。
    Navigator.of(tester.element(find.text('复制视频链接'))).pop();
    await _pump(tester, 22);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
    _expectNoPageException(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('多清晰度切换沿用本集进度、暂停状态，切到单清晰度下一集时收起入口', (tester) async {
    final http = AppHttp();
    final source = _LifecycleSource(
      http,
      (_) async => const PlayResult(url: 'https://example.invalid/second.mp4'),
    );
    final app = await _app(source, http);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _wrap(
        app,
        _page(
          initialPlay: const PlayResult(
            url: 'https://example.invalid/high.mp4',
            qualityLabel: '1080P',
            alternatives: [
              PlayResult(
                url: 'https://example.invalid/low.mp4',
                qualityLabel: '720P',
              ),
            ],
          ),
        ),
      ),
    );
    await _pump(tester);
    platform.finishOpen(0);
    await _pump(tester);
    final controller = tester
        .widget<VideoPlayer>(find.byType(VideoPlayer).first)
        .controller;
    await controller.pause();
    await controller.seekTo(const Duration(seconds: 42));
    await _pump(tester);
    final button = find.byKey(const ValueKey('player-quality-button'));
    await tester.tap(button);
    await _pump(tester, 22);
    await tester.tap(find.byKey(const ValueKey('quality-720P')));
    await _pump(tester, 26);
    expect(platform.openedUris.last, contains('low.mp4'));
    platform.finishOpen(1);
    await _pump(tester);
    expect(platform.playing, isEmpty);
    expect(platform.seekPositions[1], const Duration(seconds: 42));
    expect(source.resolveRequests, isEmpty);
    expect(
      platform.callLog.indexOf('dispose:0'),
      lessThan(platform.callLog.indexOf('create:1')),
    );
    // 手动切回高画质失败，应恢复同集原地址和暂停位置，不换集或重新取链。
    await tester.tap(button);
    await _pump(tester, 22);
    await tester.tap(find.byKey(const ValueKey('quality-1080P')));
    await _pump(tester, 26);
    expect(platform.openedUris.last, contains('high.mp4'));
    platform.emitError(2);
    await _pump(tester, 25);
    expect(platform.openedUris.last, contains('low.mp4'));
    platform.finishOpen(3);
    await _pump(tester);
    expect(platform.seekPositions[3], const Duration(seconds: 42));
    expect(platform.playing, isEmpty);
    await tester.tap(find.byTooltip('下一集').first);
    await _pump(tester, 25);
    platform.finishOpen(4);
    await _pump(tester);
    expect(tester.widget<TextButton>(button).onPressed, isNull);
    expect(source.resolveRequests, ['A2']);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
    _expectNoPageException(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  const switchPlatforms = TargetPlatformVariant({
    TargetPlatform.windows,
    TargetPlatform.android,
  });
  testWidgets('切集先释放旧控制器再创建新控制器', (tester) async {
    final http = AppHttp();
    final nextLink = Completer<PlayResult>();
    final source = _LifecycleSource(http, (_) => nextLink.future);
    final app = await _app(source, http);
    // 两端都使用可观察的假内核；Android 单独模拟原生 Surface 解绑回执。
    app.playerSettings = app.playerSettings.copyWith(useFfmpeg: false);
    final platform = _LifecycleVideoPlatform();
    final android = defaultTargetPlatform == TargetPlatform.android;
    final surface = Completer<void>();
    if (android) {
      const channel = MethodChannel('com.kniephos.kniephos/sleep_inhibitor');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'awaitVideoSurfaceDisposal') {
          platform.callLog.add('detach');
          await surface.future;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    final disposeGate = platform.disposeGates[0] = Completer<void>();
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _wrap(
        app,
        _page(
          initialPlay: const PlayResult(
            url: 'https://example.invalid/A1.mp4',
            flag: 'A',
          ),
        ),
      ),
    );
    await _pump(tester);
    expect(platform.openedUris, hasLength(1));
    platform.finishOpen(0);
    await _pump(tester);
    expect(source.resolveRequests, isEmpty);
    expect(platform.playing, {0});

    await tester.tap(
      android
          ? find.byIcon(Icons.skip_next_rounded).first
          : find.byTooltip('下一集').first,
    );
    await tester.pump(const Duration(milliseconds: 400));
    await _pump(tester);
    // 即使下一集的取链请求尚未返回，旧控制器也已暂停且静音。
    expect(platform.openedUris, hasLength(1));
    expect(source.resolveRequests, ['A2']);
    expect(platform.playing, isEmpty);
    expect(platform.volumes[0], 0);
    if (android) {
      expect(find.byType(VideoPlayer), findsNothing);
      expect(platform.callLog, contains('detach'));
      expect(platform.disposeCalls, isEmpty);
      surface.complete();
      await _pump(tester);
    }
    expect(platform.callLog, contains('dispose:0'));
    nextLink.complete(
      const PlayResult(url: 'https://example.invalid/A2.mp4', flag: 'A'),
    );
    await _pump(tester);
    // 旧 controller 还没释放完，新 controller 不能创建。
    expect(platform.openedUris, hasLength(1));

    disposeGate.complete();
    await _pump(tester);
    expect(platform.openedUris, hasLength(2));
    expect(
      platform.callLog.indexOf('dispose:0'),
      lessThan(platform.callLog.indexOf('create:1')),
    );

    platform.finishOpen(1);
    await _pump(tester);
    expect(platform.playing, {1});
    expect(platform.callLog.where((call) => call == 'play:0'), hasLength(1));
    _expectNoPageException(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  }, variant: switchPlatforms);

  testWidgets('手动切集抢占等待释放的同站自动换线，旧流程不继续换线', (tester) async {
    final http = AppHttp();
    final source = _LifecycleSource(
      http,
      (raw) async =>
          PlayResult(url: 'https://example.invalid/$raw.mp4', flag: 'A'),
    );
    final app = await _app(source, http);
    await app.setPlayerSettings(
      app.playerSettings.copyWith(autoSwitchLine: true),
    );
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    final disposeGate = platform.disposeGates[0] = Completer<void>();
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _wrap(
        app,
        _page(
          initialPlay: const PlayResult(
            url: 'https://example.invalid/A1.mp4',
            flag: 'A',
          ),
        ),
      ),
    );
    await _pump(tester);
    expect(platform.openedUris, hasLength(1));
    platform.finishOpen(0);
    await _pump(tester);
    expect(source.resolveRequests, isEmpty);

    // 内核错误触发同站自动换线（A → B 线路，仍属同一站点）；
    // 此时旧控制器的释放被挂起，旧自动流程正在等它。
    platform.emitError(0);
    await _pump(tester);
    expect(platform.callLog, contains('dispose:0'));
    expect(source.resolveRequests, isEmpty);

    // 用户此时手动切到第 2 集：应抢占旧自动流程，且不能选到 B 线路。
    // 跨站换源（其他源候选迟到）不在本用例覆盖范围，列入 02C。
    _tapNext(tester);
    await _pump(tester);
    expect(source.resolveRequests, ['A2']);
    expect(platform.openedUris, hasLength(1));

    disposeGate.complete();
    await _pump(tester);
    expect(platform.openedUris, hasLength(2));
    expect(source.resolveRequests, ['A2'], reason: '旧自动流程不得继续解析 B 线路');
    platform.finishOpen(1);
    await _pump(tester);
    expect(source.resolveRequests, ['A2']);
    _expectNoPageException(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('退出页面后迟到的取链回调不创建控制器也不抛错', (tester) async {
    final http = AppHttp();
    final pending = Completer<PlayResult>();
    final source = _LifecycleSource(http, (_) => pending.future);
    final app = await _app(source, http);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(_wrap(app, _page()));
    await _pump(tester);
    expect(source.resolveRequests, ['A1']);
    expect(platform.openedUris, isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await _pump(tester);
    pending.complete(
      const PlayResult(url: 'https://example.invalid/late.mp4', flag: 'A'),
    );
    await _pump(tester);
    expect(platform.openedUris, isEmpty);
    _expectNoPageException(tester);
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows 续播后持续缓冲：自动刷新一次，保留集和位置，失败不循环', (tester) async {
    final http = AppHttp();
    final source = _LifecycleSource(
      http,
      (raw) async => PlayResult(url: 'https://example.invalid/$raw.m3u8'),
    );
    final app = await _app(source, http);
    const resume = Duration(minutes: 7, seconds: 59);
    final platform = _LifecycleVideoPlatform()..reportedPosition = resume;
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.pumpWidget(
      _wrap(app, _page(startPositionMs: resume.inMilliseconds)),
    );
    await _pump(tester);
    platform.finishOpen(0);
    await _pump(tester);
    platform.buffering(0, true);
    await _pump(tester);
    await tester.pump(const Duration(seconds: 9));
    expect(source.resolveRequests, ['A1']);
    await tester.pump(const Duration(seconds: 2));
    await _pump(tester);
    expect(source.resolveRequests, ['A1', 'A1']);
    expect(platform.disposeCalls, [0]);
    platform.finishOpen(1);
    await _pump(tester);
    expect(platform.seekPositions[1], resume);
    platform.buffering(1, true);
    await _pump(tester);
    await tester.pump(const Duration(seconds: 11));
    await _pump(tester);
    expect(find.textContaining('重新连接后仍未收到播放数据'), findsOneWidget);
    expect(find.byKey(const ValueKey('player-center-controls')), findsNothing);
    expect(find.byKey(const ValueKey('player-loading')), findsNothing);
    expect(platform.disposeCalls, [0, 1]);
    await tester.pump(const Duration(seconds: 20));
    expect(source.resolveRequests, ['A1', 'A1']);
    await tester.pumpWidget(const SizedBox.shrink());
    await _pump(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows 缓冲重连尊重预缓冲设置并沿用原清晰度的新地址', (tester) async {
    final http = AppHttp();
    final source = _LifecycleSource(
      http,
      (_) async => const PlayResult(
        url: 'https://example.invalid/default.mp4',
        qualityLabel: '1080P',
        alternatives: [
          PlayResult(
            url: 'https://example.invalid/new.mp4',
            qualityLabel: '720P',
          ),
        ],
      ),
    );
    final app = await _app(source, http);
    app.playerSettings = app.playerSettings.copyWith(
      bufferMinSec: 15,
      bufferMaxSec: 30,
      bufferTuned: true,
    );
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.pumpWidget(
      _wrap(
        app,
        _page(
          initialPlay: const PlayResult(
            url: 'https://example.invalid/old.mp4',
            qualityLabel: '720P',
          ),
        ),
      ),
    );
    await _pump(tester);
    platform.finishOpen(0);
    await _pump(tester);
    platform.buffering(0, true);
    await _pump(tester);
    await tester.pump(const Duration(seconds: 16));
    expect(source.resolveRequests, isEmpty);
    await tester.pump(const Duration(seconds: 5));
    await _pump(tester);
    expect(source.resolveRequests, ['A1']);
    expect(platform.openedUris.last, contains('new.mp4'));
    platform.finishOpen(1);
    await _pump(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await _pump(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows 短缓冲、进度前进、暂停和退出都取消旧的缓冲重试', (tester) async {
    final http = AppHttp();
    final source = _LifecycleSource(
      http,
      (raw) async => PlayResult(url: 'https://example.invalid/$raw.m3u8'),
    );
    final app = await _app(source, http);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.pumpWidget(_wrap(app, _page()));
    await _pump(tester);
    platform.finishOpen(0);
    await _pump(tester);
    platform.buffering(0, true);
    await _pump(tester);
    await tester.pump(const Duration(seconds: 6));
    platform.reportedPosition = const Duration(seconds: 2);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(seconds: 6));
    platform.buffering(0, false);
    await _pump(tester);
    await tester.pump(const Duration(seconds: 6));
    platform.buffering(0, true);
    await _pump(tester);
    final controller = tester
        .widget<VideoPlayer>(find.byType(VideoPlayer))
        .controller;
    await controller.pause();
    await tester.pump(const Duration(seconds: 15));
    expect(source.resolveRequests, ['A1']);
    expect(platform.disposeCalls, isEmpty);
    await controller.play();
    await _pump(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 15));
    expect(source.resolveRequests, ['A1']);
    expect(platform.disposeCalls, [0]);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows 定时保存进度无需刷新全局，退出仍通知并保存最新位置', (tester) async {
    final http = AppHttp();
    final app = await _app(
      _LifecycleSource(
        http,
        (_) async =>
            const PlayResult(url: 'https://example.invalid/A1.mp4', flag: 'A'),
      ),
      http,
    );
    final runtime = await ViewerMemberRuntime.bootstrap(app.store);
    app.viewerRuntime = runtime;
    app.activeViewerId = runtime.activeViewerId;
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_wrap(app, _page()));
    await _pump(tester);
    platform.finishOpen(0);
    await _pump(tester);
    var notifications = 0;
    app.addListener(() => notifications++);
    for (final seconds in [20, 25, 30]) {
      platform.reportedPosition = Duration(seconds: seconds);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 4800));
      await _pump(tester);
      expect(app.store.loadHistory().single.positionMs, seconds * 1000);
      expect(app.history.single.positionMs, seconds * 1000);
    }
    final checkpoints = notifications;
    platform.reportedPosition = const Duration(seconds: 31);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
    expect(app.store.loadHistory().single.positionMs, 31000);
    expect(notifications, greaterThan(checkpoints));
    expect(checkpoints, 0);
    _expectNoPageException(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
    'Windows 全屏快捷键、滚轮只显示上方提示，鼠标移入实际栏区才唤出',
    (tester) async {
      const window = MethodChannel('window_manager');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(window, (_) async => false);
      addTearDown(() => messenger.setMockMethodCallHandler(window, null));
      final http = AppHttp();
      addTearDown(http.close);
      final source = _LifecycleSource(
        http,
        (raw) async => PlayResult(url: 'https://example.invalid/$raw.mp4'),
      );
      final app = await _app(source, http);
      app.playerSettings = app.playerSettings.copyWith(volume: 0.5);
      final platform = _LifecycleVideoPlatform();
      final previous = VideoPlayerPlatform.instance;
      VideoPlayerPlatform.instance = platform;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(_wrap(app, _page()));
      await _pump(tester);
      platform.finishOpen(0);
      await _pump(tester);
      final chrome = find.byType(PlayerChromeVisibility);
      bool visible() => tester.widget<PlayerChromeVisibility>(chrome).visible;
      final hud = find.byType(VolumeHud);
      final seek = find.byKey(const ValueKey('player-seek-hud'));
      final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
      const center = Offset(500, 320);
      await pointer.addPointer(location: center);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.pump(const Duration(seconds: 1));
      expect(visible(), isTrue);
      await pointer.moveTo(const Offset(520, 350));
      await tester.pump(const Duration(milliseconds: 550));
      expect(visible(), isFalse, reason: '画面中部移动不能延长全屏倒计时');
      await pointer.moveTo(center);
      await tester.pump(const Duration(milliseconds: 250));
      expect(visible(), isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(platform.volumes[0], closeTo(0.55, 0.001));
      expect(visible(), isFalse);
      expect(tester.widget<VolumeHud>(hud).visible, isTrue);
      expect(tester.getBottomLeft(hud).dy, lessThan(160));
      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await tester.pump();
      expect(platform.volumes[0], 0);
      expect(visible(), isFalse);
      await tester.sendEventToBinding(
        const PointerScrollEvent(position: center, scrollDelta: Offset(0, -1)),
      );
      await tester.pump();
      expect(platform.volumes[0], closeTo(0.05, 0.001));
      expect(visible(), isFalse);
      await tester.pump(const Duration(milliseconds: 800));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(platform.seekPositions[0], const Duration(seconds: 10));
      expect(find.text('00:10 / 12:00'), findsOneWidget);
      expect(tester.getBottomLeft(seek).dy, lessThan(160));
      expect(visible(), isFalse);
      await tester.pump(const Duration(milliseconds: 600));
      expect(seek, findsOneWidget, reason: '旧音量计时器不应清掉新提示');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(platform.seekPositions[0], Duration.zero);
      expect(visible(), isFalse);
      await tester.pump(const Duration(milliseconds: 1250));
      expect(seek, findsNothing);

      for (final edge in [const Offset(160, 28), const Offset(320, 684)]) {
        await pointer.moveTo(edge);
        await tester.pump();
        expect(visible(), isTrue);
        await tester.pump(const Duration(seconds: 2));
        expect(visible(), isTrue, reason: '停留在栏上时保持可操作');
        await pointer.moveTo(center);
        await tester.pump(const Duration(milliseconds: 1550));
        expect(visible(), isFalse);
      }
      final slider = tester.getCenter(find.byType(Slider));
      await pointer.moveTo(slider);
      await tester.pump(const Duration(milliseconds: 250));
      expect(visible(), isTrue);
      await pointer.down(slider);
      await pointer.moveTo(slider + const Offset(48, 0));
      await pointer.moveTo(center);
      await tester.pump(const Duration(seconds: 2));
      expect(visible(), isTrue, reason: '拖动进度条时移出底栏仍要保持显示');
      await pointer.up();
      await tester.pump();
      expect(platform.seekPositions[0], greaterThan(Duration.zero));
      await tester.pump(const Duration(milliseconds: 1550));
      expect(visible(), isFalse, reason: '在画面中部松开进度条后恢复自动收起');

      app.playerSettings = app.playerSettings.copyWith(
        chromeOnMouseMove: false,
      );
      await pointer.moveTo(const Offset(160, 28));
      await tester.pump();
      expect(visible(), isFalse);
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 350));
      expect(visible(), isTrue, reason: '关闭鼠标唤出后仍允许点击');
      await pointer.moveTo(center);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(seconds: 2));
      expect(visible(), isTrue, reason: '退出全屏后恢复原来的等待时间');
      await tester.pump(const Duration(milliseconds: 2100));
      expect(visible(), isFalse);
      app.playerSettings = app.playerSettings.copyWith(chromeOnMouseMove: true);
      await pointer.moveTo(const Offset(530, 330));
      await tester.pump();
      expect(visible(), isTrue, reason: '窗口模式中间移动仍可唤出');
      await pointer.removePointer();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 3));
      _expectNoPageException(tester);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    skip: kMisaTv,
  );

  testWidgets('Windows 仅进度变化不重建视频或整组控制栏，重新显示时进度同步', (tester) async {
    final http = AppHttp();
    final source = _LifecycleSource(
      http,
      (raw) async => PlayResult(url: 'https://example.invalid/$raw.mp4'),
    );
    final app = await _app(source, http);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_wrap(app, _page()));
    await _pump(tester);
    platform.finishOpen(0);
    await _pump(tester);
    final chrome = find.byType(PlayerChromeVisibility);
    final video = find.byType(VideoPlayer);
    final label = find.byKey(const ValueKey('player-position-label'));
    final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await pointer.addPointer(location: const Offset(500, 180));
    await pointer.moveTo(const Offset(501, 180));
    await tester.pump(const Duration(milliseconds: 300));
    var chromeRebuilds = 0;
    var videoRebuilds = 0;
    for (final visible in [true, false]) {
      if (!visible) {
        await pointer.moveTo(const Offset(1300, 180));
        await tester.pump(const Duration(milliseconds: 550));
        await tester.pump(const Duration(milliseconds: 250));
      }
      expect(tester.widget<PlayerChromeVisibility>(chrome).visible, visible);
      for (var i = 1; i <= 10; i++) {
        final oldChrome = tester.widget(chrome);
        final oldVideo = tester.widget(video);
        platform.reportedPosition = Duration(
          milliseconds: (visible ? 10000 : 20000) + 100 * i,
        );
        await tester.pump(const Duration(milliseconds: 100));
        if (!identical(oldChrome, tester.widget(chrome))) chromeRebuilds++;
        if (!identical(oldVideo, tester.widget(video))) videoRebuilds++;
      }
      if (visible) expect(tester.widget<Text>(label).data, endsWith('00:11'));
    }
    await pointer.moveTo(const Offset(500, 180));
    await tester.pump(const Duration(milliseconds: 250));
    expect(tester.widget<Text>(label).data, endsWith('00:21'));
    await pointer.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
    expect([videoRebuilds, chromeRebuilds], [0, 0]);
    _expectNoPageException(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows 控制栏淡出和长时间播放、暂停后单击均保留语义节点', (tester) async {
    final http = AppHttp();
    final source = _LifecycleSource(
      http,
      (_) async =>
          const PlayResult(url: 'https://example.invalid/A1.mp4', flag: 'A'),
    );
    final app = await _app(source, http);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.binding.setSurfaceSize(const Size(1280, 320));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_wrap(app, _page()));
    await _pump(tester);
    platform.finishOpen(0);
    await _pump(tester);
    final pin = find.byTooltip('窗口置顶（仅本次播放）');
    final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await pointer.addPointer(location: const Offset(500, 160));
    await pointer.moveTo(const Offset(501, 160));
    await tester.pump(const Duration(milliseconds: 300));
    final id = tester.getSemantics(pin).id;
    for (var i = 0; i < 3; i++) {
      await pointer.moveTo(const Offset(1300, 160));
      await tester.pump(const Duration(milliseconds: 550));
      await tester.pump(const Duration(milliseconds: 240));
      expect(
        tester
            .widget<PlayerChromeVisibility>(find.byType(PlayerChromeVisibility))
            .visible,
        isFalse,
      );
      await pointer.moveTo(const Offset(500, 160));
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        tester
            .widget<PlayerChromeVisibility>(find.byType(PlayerChromeVisibility))
            .visible,
        isTrue,
      );
      expect(tester.getSemantics(pin).id, id);
    }
    // #70：用测试时钟跨过反馈中的六分钟。鼠标保持静止，避免 hover
    // 唤出控制栏掩盖单击行为。间隔超过双击判定窗口及淡入淡出时间。
    final chrome = find.byType(PlayerChromeVisibility);
    bool visible() => tester.widget<PlayerChromeVisibility>(chrome).visible;
    const point = Offset(300, 150);
    await pointer.moveTo(point);
    for (final paused in [false, true]) {
      if (paused) {
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await _pump(tester);
      }
      await tester.pump(const Duration(minutes: 6));
      await tester.pump(const Duration(milliseconds: 250));
      for (var i = 0; i < 4; i++) {
        final wasVisible = visible();
        await pointer.down(point);
        await pointer.up();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump(const Duration(milliseconds: 250));
        expect(visible(), !wasVisible);
        if (visible()) expect(tester.getSemantics(pin).id, id);
        expect(platform.playing.contains(0), !paused);
        expect(platform.disposeCalls, isEmpty);
      }
    }
    await pointer.removePointer();
    _expectNoPageException(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    semantics.dispose();
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('小窗和鼠标唤出控制栏同时开启时，按住画面后仍可拖窗', (tester) async {
    final http = AppHttp();
    final source = _LifecycleSource(
      http,
      (_) async =>
          const PlayResult(url: 'https://example.invalid/A1.mp4', flag: 'A'),
    );
    final app = await _app(source, http);
    await app.setPlayerSettings(
      app.playerSettings.copyWith(
        chromeOnMouseMove: true,
        miniWindowDragAnywhere: true,
      ),
    );
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    const channel = MethodChannel('window_manager');
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.method);
      return switch (call.method) {
        'isMaximized' || 'isFullScreen' => false,
        'getBounds' => <String, double>{
          'x': 0,
          'y': 0,
          'width': 1280,
          'height': 800,
        },
        _ => null,
      };
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    const screenChannel = MethodChannel(
      'dev.leanflutter.plugins/screen_retriever',
    );
    const display = {
      'id': 'test-window',
      'size': {'width': 1920.0, 'height': 1080.0},
      'visiblePosition': {'dx': 0.0, 'dy': 0.0},
      'visibleSize': {'width': 1920.0, 'height': 1040.0},
    };
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      screenChannel,
      (call) async {
        return switch (call.method) {
          'getPrimaryDisplay' => display,
          'getAllDisplays' => {
            'displays': [display],
          },
          'getCursorScreenPoint' => {'dx': 0.0, 'dy': 0.0},
          _ => null,
        };
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        screenChannel,
        null,
      ),
    );
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_wrap(app, _page()));
    await _pump(tester);
    platform.finishOpen(0);
    await _pump(tester);
    expect(find.byTooltip('窗口置顶（仅本次播放）'), findsOneWidget);
    expect(app.playerSettings.miniWindowDragAnywhere, isTrue);
    await tester.tap(find.byTooltip('小窗播放（始终置顶）'));
    await tester.pump(const Duration(milliseconds: 400));
    await _pump(tester);
    expect(find.byTooltip('回归正常窗口'), findsOneWidget, reason: '$calls');
    expect(find.byTooltip('取消窗口置顶'), findsOneWidget);
    await tester.binding.setSurfaceSize(const Size(480, 292));
    await tester.pump(const Duration(seconds: 3));
    final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await pointer.addPointer(location: const Offset(230, 146));
    await pointer.moveTo(const Offset(240, 146));
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      tester
          .widget<PlayerChromeVisibility>(find.byType(PlayerChromeVisibility))
          .visible,
      isTrue,
    );
    await pointer.down(const Offset(240, 146));
    await tester.pump(const Duration(milliseconds: 700));
    await pointer.moveBy(const Offset(55, 0));
    await tester.pump();
    await pointer.up();
    expect(calls.where((call) => call == 'startDragging'), hasLength(1));
    await pointer.removePointer();
    await tester.tap(find.byTooltip('取消窗口置顶'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byTooltip('窗口置顶（仅本次播放）'), findsOneWidget);
    _expectNoPageException(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('同站自动换线的旧请求在退出后晚到时不创建控制器', (tester) async {
    final http = AppHttp();
    final autoResolve = Completer<PlayResult>();
    final source = _LifecycleSource(
      http,
      (raw) => raw == 'B1'
          ? autoResolve.future
          : Future.value(
              PlayResult(url: 'https://example.invalid/$raw.mp4', flag: 'A'),
            ),
    );
    final app = await _app(source, http);
    await app.setPlayerSettings(
      app.playerSettings.copyWith(autoSwitchLine: true),
    );
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _wrap(
        app,
        _page(
          initialPlay: const PlayResult(
            url: 'https://example.invalid/A1.mp4',
            flag: 'A',
          ),
        ),
      ),
    );
    await _pump(tester);
    platform.finishOpen(0);
    await _pump(tester);

    platform.emitError(0);
    await _pump(tester);
    expect(source.resolveRequests, ['B1']);
    expect(platform.openedUris, hasLength(1));

    await tester.pumpWidget(const SizedBox.shrink());
    await _pump(tester);
    autoResolve.complete(
      const PlayResult(url: 'https://example.invalid/B1.mp4', flag: 'B'),
    );
    await _pump(tester);
    expect(platform.openedUris, hasLength(1));
    _expectNoPageException(tester);
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows 取到 MPD 后内核拒绝，展示换播放器入口且不重复拉起蜘蛛', (tester) async {
    mockDesktopWindow(tester);
    final http = AppHttp();
    addTearDown(http.close);
    final source = _LifecycleSource(
      http,
      (raw) async => const PlayResult(url: ''),
    );
    final app = await _app(source, http);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    final relay = LocalRelay.instance;
    await tester.runAsync(() async {
      await relay.start(
        fileRoot: '',
        driveTokens: () => {},
        rules: () => [],
        purifyEnabled: () => false,
      );
    });
    addTearDown(relay.stop);
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _wrap(
        app,
        _page(
          initialPlay: const PlayResult(
            url: 'http://127.0.0.1:19991/proxy?do=bili&type=mpd',
            flag: 'A',
          ),
        ),
      ),
    );
    await _pump(tester);
    final url = Uri.parse(platform.openedUris.single!);
    PlayResponseWatch.onRequest(url)!(200);
    final watch = PlayResponseWatch.forRequest(url)!;
    watch.media.note('application/dash+xml', PlayContainer.dash);
    watch.media.validManifest = true;
    platform.emitError(0);
    await _pump(tester, 65);
    expect(find.textContaining('已收到 DASH'), findsOneWidget);
    expect(find.text('外部播放器'), findsOneWidget);
    expect(source.resolveRequests, isEmpty);
    expect(platform.openedUris, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows B 站 MP4 中继超时后直连一次，26 秒完成初始化仍可起播', (tester) async {
    mockDesktopWindow(tester);
    final http = AppHttp();
    addTearDown(http.close);
    final source = _LifecycleSource(
      http,
      (raw) async => const PlayResult(url: ''),
    );
    final app = await _app(source, http);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    final relay = LocalRelay.instance;
    await tester.runAsync(() async {
      await relay.start(
        fileRoot: '',
        driveTokens: () => {},
        rules: () => [],
        purifyEnabled: () => false,
      );
    });
    addTearDown(relay.stop);
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const url = 'https://test.bilivideo.com/large.mp4';
    await tester.pumpWidget(
      _wrap(
        app,
        _page(
          initialPlay: const PlayResult(url: url, flag: 'A'),
        ),
      ),
    );
    await _pump(tester);
    expect(Uri.parse(platform.openedUris.single!).path, '/play');
    await tester.pump(const Duration(seconds: 26));
    await _pump(tester, 60);
    expect(platform.openedUris.last, url);
    await tester.pump(const Duration(seconds: 26));
    expect(platform.hasListener(1), isTrue);
    platform.finishOpen(1);
    await _pump(tester);
    expect(platform.playing, contains(1));
    expect(platform.openedUris, hasLength(2));
    expect(source.resolveRequests, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('仍在初始化且未退出时，25 秒超时真正触发并显示加载超时提示', (tester) async {
    mockDesktopWindow(tester);
    final http = AppHttp();
    final source = _LifecycleSource(
      http,
      (raw) async =>
          PlayResult(url: 'https://example.invalid/$raw.mp4', flag: 'A'),
    );
    final app = await _app(source, http);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _wrap(
        app,
        _page(
          initialPlay: const PlayResult(
            url: 'https://example.invalid/A1.mp4',
            flag: 'A',
          ),
        ),
      ),
    );
    await _pump(tester);
    expect(platform.openedUris, hasLength(1));
    expect(platform.hasListener(0), isTrue);

    // 24 秒时还没到 25 秒超时：仍在等待初始化，不显示超时提示。
    await tester.pump(const Duration(seconds: 24));
    expect(find.textContaining('播放器加载超时'), findsNothing);
    expect(platform.subscriptionCancels, isEmpty);

    // 继续推进越过 25 秒：Future.timeout 真正触发，旧控制器被释放并给出提示。
    await tester.pump(const Duration(seconds: 2));
    await _pump(tester);
    expect(find.textContaining('播放器加载超时'), findsOneWidget);
    expect(find.text('外部播放器'), findsOneWidget);
    expect(platform.openedUris, hasLength(1), reason: '不应自动创建第二个控制器');
    expect(platform.subscriptionCancels, [0], reason: '超时后应释放旧控制器订阅');
    expect(platform.disposeCalls, [0]);
    _expectNoPageException(tester);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('初始化中退出会取消事件订阅，25 秒超时落空且不产生未处理异常', (tester) async {
    final http = AppHttp();
    final source = _LifecycleSource(
      http,
      (raw) async =>
          PlayResult(url: 'https://example.invalid/$raw.mp4', flag: 'A'),
    );
    final app = await _app(source, http);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _wrap(
        app,
        _page(
          initialPlay: const PlayResult(
            url: 'https://example.invalid/A1.mp4',
            flag: 'A',
          ),
        ),
      ),
    );
    await _pump(tester);
    expect(platform.openedUris, hasLength(1));
    expect(platform.hasListener(0), isTrue);
    expect(platform.subscriptionCancels, isEmpty);

    // 页面退出：video_player 的 dispose 取消事件订阅并释放平台实例，
    // 因此初始化完成回调已不可能再送达；未完成的 initialize() 只能由超时收尾。
    await tester.pumpWidget(const SizedBox.shrink());
    await _pump(tester);
    expect(platform.callLog, contains('dispose:0'));
    expect(platform.hasListener(0), isFalse, reason: '退出后事件订阅应已取消');
    expect(platform.subscriptionCancels, [0]);
    expect(platform.disposeCalls, [0]);

    // 越过 25 秒：超时异常在 _openEpisode 内被捕获并按 !mounted 静默返回，
    // 不再 setState、不再创建控制器，也不会留下未处理异常。
    await tester.pump(const Duration(seconds: 30));
    await _pump(tester);
    expect(platform.openedUris, hasLength(1));
    expect(platform.disposeCalls, [0], reason: '旧控制器只释放一次');
    expect(platform.subscriptionCancels, [0]);
    _expectNoPageException(tester);
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('续播定位尚未返回时退出，迟到回调不得重新开始播放', (tester) async {
    final http = AppHttp();
    final source = _LifecycleSource(
      http,
      (_) async =>
          const PlayResult(url: 'https://example.invalid/A1.mp4', flag: 'A'),
    );
    final app = await _app(source, http);
    final platform = _LifecycleVideoPlatform();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    final seekGate = platform.seekGates[0] = Completer<void>();
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_wrap(app, _page(startPositionMs: 5000)));
    await _pump(tester);
    platform.finishOpen(0);
    await _pump(tester);
    expect(platform.callLog, contains('seek:0'));
    expect(platform.callLog, isNot(contains('play:0')));
    await tester.pumpWidget(const SizedBox.shrink());
    await _pump(tester);
    seekGate.complete();
    await _pump(tester);
    expect(platform.callLog, isNot(contains('play:0')));
    expect(platform.disposeCalls, [0]);
    _expectNoPageException(tester);
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
