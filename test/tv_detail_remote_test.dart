import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/cms_source.dart';
import 'package:kniephos/services/jar_spider_service.dart';
import 'package:kniephos/services/js_spider_service.dart';
import 'package:kniephos/services/live_service.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/tv_detail_page.dart';
import 'package:kniephos/ui/pages/detail_page.dart';
import 'package:kniephos/models/tv_assist_contract.dart';
import 'package:kniephos/services/tv_assist_host/tv_assist_navigation_intent.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _site = SourceBean(
  key: 'tv-detail-remote',
  name: '测试片库',
  type: 0,
  api: 'https://example.invalid/api.php/provide/vod',
);

/// 主线 20 集（走横向货架），备用 2 集（走网格）。
final _detail = VodDetail(
  id: 'vod-1',
  name: '长剧集测试',
  year: '2026',
  area: '中国大陆',
  type: '剧情',
  des: '用于验证集数横向货架与菜单键切线路。',
  flags: const ['主线', '备用'],
  episodes: {
    '主线': [
      for (var i = 1; i <= 20; i++)
        Episode(name: '第 $i 集', url: 'https://example.invalid/a-$i'),
    ],
    '备用': [
      Episode(name: '备用 1', url: 'https://example.invalid/b-1'),
      Episode(name: '备用 2', url: 'https://example.invalid/b-2'),
    ],
  },
  sourceKey: 'tv-detail-remote',
);

class _LongSeriesSourceService extends SourceService {
  _LongSeriesSourceService(AppHttp http)
    : super(
        CmsSource(http),
        JsSpiderService(),
        PySpiderService(),
        JarSpiderService(http: http),
      );

  VodDetail data = _detail;
  final calls = <(String, String)>[];

  final folders = <String>[];

  @override
  Future<CmsResult> category(
    SourceBean site,
    String tid,
    String pg,
    Map<String, String> filters,
  ) async {
    folders.add(tid);
    return const CmsResult(
      items: [VodItem(id: 'season-1', name: '第一季', tag: 'folder')],
    );
  }

  @override
  Future<PlayResult> resolvePlay({
    required SourceBean site,
    required SiteConfig config,
    required String flag,
    required String rawUrl,
    bool jarReady = false,
  }) async {
    calls.add((flag, rawUrl));
    throw StateError('测试取链失败');
  }

  @override
  Future<VodDetail?> detail(
    SourceBean site,
    String id, {
    String name = '',
  }) async => data;
}

Future<AppState> _app() async {
  final http = AppHttp();
  final source = _LongSeriesSourceService(http);
  return AppState(
    store: await LocalStore.create(),
    http: http,
    sourceService: source,
    searchService: SearchService(source),
    liveService: LiveService(http, source),
    driveTokens: <String, String>{},
  );
}

Widget _wrap(AppState app, Widget home) => AppScope(
  state: app,
  child: MaterialApp(theme: ThemeData.dark(useMaterial3: true), home: home),
);

Future<void> _surface(WidgetTester tester, Size size) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  await tester.binding.setSurfaceSize(size);
  addTearDown(() async {
    await tester.binding.setSurfaceSize(null);
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Finder _horizontalList() => find.byWidgetPredicate(
  (widget) => widget is ListView && widget.scrollDirection == Axis.horizontal,
);

Finder _grid() => find.byType(GridView);

/// 详情页背景走横图补图服务：测试环境没有网络，会留下超时定时器。
Future<void> _flushTimers(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(seconds: 1));
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<_LongSeriesSourceService> pumpDetail(
    WidgetTester tester, {
    bool immersive = false,
    bool history = false,
    Size size = const Size(1920, 1080),
    VodDetail? detail,
  }) async {
    final support = Directory.systemTemp.createTempSync('kniephos-tv-remote-');
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (_) async => support.path);
    addTearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProvider, null);
      await support.delete(recursive: true);
    });

    final app = await _app();
    // 详情页要按 sourceKey 找站点，必须先导入带该站点的订阅。
    await tester.runAsync(() async {
      await app.importFromJson(
        jsonEncode({
          'sites': [_site.toJson()],
        }),
      );
    });
    app.playerSettings = app.playerSettings.copyWith(immersiveMode: immersive);
    final service = app.sourceService as _LongSeriesSourceService;
    service.data = detail ?? _detail;
    if (history) {
      await tester.runAsync(
        () => app.recordHistory(
          detail: _detail,
          site: _site,
          flag: '主线',
          episodeName: '第 7 集',
          episodeIndex: 6,
          url: _detail.episodeList('主线')[6].url,
          positionMs: 30000,
          durationMs: 300000,
        ),
      );
    }
    await _surface(tester, size);
    const item = VodItem(
      id: 'vod-1',
      name: '长剧集测试',
      sourceKey: 'tv-detail-remote',
    );
    await tester.pumpWidget(
      _wrap(
        app,
        immersive
            ? const DetailPage(item: item)
            : const TvDetailPage(item: item),
      ),
    );
    await tester.pumpAndSettle();
    return service;
  }

  String? focus() => FocusManager.instance.primaryFocus?.debugLabel;
  Future<void> remote(
    WidgetTester tester, [
    TvAssistDirection? direction,
  ]) async {
    final intent = direction == null
        ? TvAssistNavigationIntent.confirm
        : TvAssistNavigationIntent.direction(direction);
    expect(intent.dispatch(), isTrue, reason: '焦点 ${focus()} 未处理 $direction');
    await tester.pumpAndSettle();
  }

  const down = TvAssistDirection.down;
  const right = TvAssistDirection.right;
  const up = TvAssistDirection.up;

  testWidgets('沉浸详情手机遥控可切线、选集、确认，取链失败关闭后焦点回到原集', (tester) async {
    final service = await pumpDetail(
      tester,
      immersive: true,
      size: const Size(960, 540),
    );
    expect(focus(), 'immersive-detail-play');
    await remote(tester, down);
    expect(focus(), 'immersive-detail-line-0');
    await remote(tester, right);
    await remote(tester);
    expect(find.text('备用 2'), findsOneWidget);
    await remote(tester, down);
    await remote(tester, right);
    expect(focus(), 'immersive-detail-episode-1');
    await remote(tester);
    expect(service.calls, [('备用', _detail.episodeList('备用')[1].url)]);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.textContaining('测试取链失败'), findsOneWidget);
    Actions.invoke(primaryFocus!.context!, const ActivateIntent());
    await tester.pumpAndSettle();
    expect(find.textContaining('测试取链失败'), findsNothing);
    expect(focus(), 'immersive-detail-episode-1');
    await _flushTimers(tester);
  });

  testWidgets('沉浸详情已有历史时，切换线路后立即播放使用新线路', (tester) async {
    final service = await pumpDetail(tester, immersive: true, history: true);
    expect(find.text('继续播放'), findsOneWidget);
    await remote(tester, down);
    await remote(tester, right);
    await remote(tester);
    await remote(tester, up);
    expect(focus(), 'immersive-detail-play');
    expect(find.text('立即播放'), findsOneWidget);
    await remote(tester);
    expect(service.calls, [('备用', _detail.episodeList('备用')[0].url)]);
    await _flushTimers(tester);
  });

  testWidgets('窄屏倒序分组按源集名导航，聚焦的集滚入视口', (tester) async {
    final detail = VodDetail(
      id: _detail.id,
      name: _detail.name,
      sourceKey: _detail.sourceKey,
      flags: const ['主线'],
      episodes: {
        '主线': [
          for (var i = 48; i > 0; i--) Episode(name: '$i', url: 'item-$i'),
        ],
      },
    );
    final service = await pumpDetail(
      tester,
      immersive: true,
      detail: detail,
      size: const Size(360, 640),
    );
    await remote(tester, down);
    await remote(tester, right);
    expect(focus(), 'immersive-detail-page-1');
    await remote(tester);
    expect(find.text('48'), findsNothing);
    await remote(tester, down);
    for (var i = 0; i < 11; i++) {
      await remote(tester, down);
    }
    await remote(tester, right);
    expect(focus(), 'immersive-detail-episode-47');
    expect(find.text('1').hitTestable(), findsOneWidget);
    await remote(tester);
    expect(service.calls, [('主线', 'item-1')]);
    await _flushTimers(tester);
  });

  testWidgets('TV 独立详情也响应手机选线、选集和确认', (tester) async {
    final service = await pumpDetail(tester);
    expect(focus(), 'tv-detail-play');
    await remote(tester, down);
    await remote(tester, right);
    await remote(tester);
    expect(focus(), 'tv-line-备用');
    await remote(tester, down);
    expect(focus(), 'tv-episode-0');
    await remote(tester, up);
    expect(focus(), 'tv-line-备用');
    await remote(tester, down);
    await remote(tester, right);
    expect(focus(), 'tv-episode-1');
    await remote(tester);
    expect(service.calls, [('备用', _detail.episodeList('备用')[1].url)]);
    await _flushTimers(tester);
  });

  testWidgets('只有资源目录时手机可以连续进入下级目录', (tester) async {
    final service = await pumpDetail(
      tester,
      immersive: true,
      detail: const VodDetail(
        id: 'vod-1',
        name: '长剧集测试',
        sourceKey: 'tv-detail-remote',
        folders: [VodItem(id: 'series', name: '剧集', tag: 'folder')],
      ),
    );
    expect(focus(), 'immersive-detail-folder-0');
    await remote(tester);
    expect(service.folders, ['series']);
    await remote(tester);
    expect(service.folders, ['series', 'season-1']);
    await _flushTimers(tester);
  });

  testWidgets('TV 长剧集手机方向键跨出首屏后仍能确认播放', (tester) async {
    final service = await pumpDetail(tester);
    await remote(tester, down);
    await remote(tester, down);
    for (var i = 0; i < 19; i++) {
      await remote(tester, right);
    }
    expect(focus(), 'tv-episode-19');
    expect(find.text('第 20 集').hitTestable(), findsOneWidget);
    await remote(tester);
    expect(service.calls, [('主线', _detail.episodeList('主线').last.url)]);
    await _flushTimers(tester);
  });

  testWidgets('集数超过 12 集时选集改成横向货架', (tester) async {
    await pumpDetail(tester);

    expect(tester.takeException(), isNull);
    expect(find.text('20 集'), findsOneWidget);
    expect(_horizontalList(), findsOneWidget);
    expect(_grid(), findsNothing);
    // 货架首屏可见第一集；懒加载下后面的集不要求同时存在。
    expect(find.text('第 1 集'), findsOneWidget);

    await _flushTimers(tester);
  });

  testWidgets('货架左右键逐集移动，焦点不出货架，到两端停住', (tester) async {
    await pumpDetail(tester);

    final tile0 = find.byWidgetPredicate(
      (w) => w is Focus && w.focusNode?.debugLabel == 'tv-episode-0',
    );
    expect(tile0, findsOneWidget);
    tester.widget<Focus>(tile0).focusNode!.requestFocus();
    await tester.pump();

    String? label() => FocusManager.instance.primaryFocus?.debugLabel;

    // 右键一次只走一集；即使目标卡片还没构建（懒加载）也要走到。
    for (var i = 1; i <= 19; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(label(), 'tv-episode-$i');
    }
    // 到最后一集后停住，焦点不能跳出货架。
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(label(), 'tv-episode-19');
    }
    // 聚焦卡片必须滚进视口，不能停在看不见的地方。
    final shelf = _horizontalList();
    final shelfRect = tester.getRect(shelf.first);
    final focusedBox =
        FocusManager.instance.primaryFocus!.context!.findRenderObject()!
            as RenderBox;
    expect(shelfRect.contains(focusedBox.localToGlobal(Offset.zero)), isTrue);

    // 左键一路回到第一集，同样停在货架里。
    for (var i = 18; i >= 0; i--) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(label(), 'tv-episode-$i');
    }
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(label(), 'tv-episode-0');
    }

    await _flushTimers(tester);
  });

  testWidgets('上下键仍能离开货架', (tester) async {
    await pumpDetail(tester);

    final tile0 = find.byWidgetPredicate(
      (w) => w is Focus && w.focusNode?.debugLabel == 'tv-episode-0',
    );
    tester.widget<Focus>(tile0).focusNode!.requestFocus();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'tv-episode-0');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      isNot(startsWith('tv-episode-')),
    );

    await _flushTimers(tester);
  });

  testWidgets('菜单键呼出线路选择器并切换到备用线路', (tester) async {
    await pumpDetail(tester);

    expect(find.text('切换播放线路'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
    await tester.pumpAndSettle();
    expect(find.text('切换播放线路'), findsOneWidget);

    // 焦点落在当前线路（主线），下移一项选中备用。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(find.text('切换播放线路'), findsNothing);
    // 备用线路只有 2 集：回到网格，横向货架消失。
    expect(find.text('2 集'), findsOneWidget);
    expect(find.text('备用 2'), findsOneWidget);
    expect(_horizontalList(), findsNothing);
    expect(_grid(), findsOneWidget);

    await _flushTimers(tester);
  });

  testWidgets('返回键先关闭线路选择器而不退出详情页', (tester) async {
    await pumpDetail(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
    await tester.pumpAndSettle();
    expect(find.text('切换播放线路'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('切换播放线路'), findsNothing);
    // 详情页还在，线路没变。
    expect(find.text('20 集'), findsOneWidget);

    await _flushTimers(tester);
  });
}
