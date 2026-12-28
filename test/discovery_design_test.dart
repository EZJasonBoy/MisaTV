import 'dart:convert';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/models/user_data.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/models/viewer_identity.dart';
import 'package:kniephos/services/viewer/member_runtime.dart';
import 'package:kniephos/services/cms_source.dart';
import 'package:kniephos/services/content_filter.dart';
import 'package:kniephos/services/jar_spider_service.dart';
import 'package:kniephos/services/js_spider_service.dart';
import 'package:kniephos/services/live_service.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/pages/detail_page.dart';
import 'package:kniephos/ui/pages/home_page.dart';
import 'package:kniephos/ui/pages/search_page.dart';
import 'package:kniephos/ui/widgets/family_profiles/family_profiles.dart';
import 'package:kniephos/ui/widgets/poster_card.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _site = SourceBean(
  key: 'demo',
  name: '名称格外长的测试放映室',
  type: 1,
  api: 'https://demo.invalid/api',
  searchable: 1,
);
const _film = VodItem(
  id: '1',
  sourceKey: 'demo',
  name: '远山',
  sourceName: '测试放映室',
  year: '2025',
  remarks: '全 12 集',
);
const _history = HistoryItem(
  key: 'demo|1',
  name: '远山',
  updatedAt: 1,
  sourceKey: 'demo',
  vodId: '1',
  durationMs: 100000,
  positionMs: 42000,
  episodeName: '第二集',
  episodeIndex: 1,
);

class _Source extends SourceService {
  _Source(AppHttp http)
    : super(
        CmsSource(http),
        JsSpiderService(),
        PySpiderService(),
        JarSpiderService(http: http),
      );

  int detailCalls = 0;
  List<VodItem> homeItems = const [
    _film,
    VodItem(id: 'folder', sourceKey: 'demo', name: '剧场', tag: 'folder'),
    VodItem(id: '3', sourceKey: 'demo', name: '木棉'),
  ];

  @override
  Future<CmsResult> home(SourceBean site) async => CmsResult(
    classes: const [SortClass(id: 'movie', name: '电影')],
    items: homeItems,
  );

  @override
  Future<CmsResult> category(
    SourceBean site,
    String tid,
    String pg,
    Map<String, String> filters,
  ) async => const CmsResult(items: [_film], pagecount: 1);

  @override
  Future<VodDetail?> detail(
    SourceBean site,
    String id, {
    String name = '',
  }) async {
    detailCalls++;
    return null;
  }

  @override
  Future<List<VodItem>> search(SourceBean site, String keyword) async => [
    _film,
  ];
}

Future<AppState> _app() async {
  SharedPreferences.setMockInitialValues({});
  final http = AppHttp();
  final source = _Source(http);
  return AppState(
      store: await LocalStore.create(),
      http: http,
      sourceService: source,
      searchService: SearchService(source),
      liveService: LiveService(http, source),
      driveTokens: {},
    )
    ..debugSetConfig(const SiteConfig(sites: [_site]))
    ..showMovieQuotes = false;
}

Widget _wrap(AppState app, Widget page, {double scale = 1}) => AppScope(
  state: app,
  child: MaterialApp(
    home: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: Scaffold(body: page),
      ),
    ),
  ),
);

Future<void> _find(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    '分类文字在高亮与点击区域内居中，首项和海报左对齐',
    (tester) async {
      final app = await _app();
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.view.physicalSize = Size(
        defaultTargetPlatform == TargetPlatform.windows ? 1280 : 360,
        800,
      );
      await tester.pumpWidget(_wrap(app, const HomePage()));
      await tester.pumpAndSettle();
      void checkAlignment() {
        for (final label in ['推荐', '电影']) {
          final tab = find.widgetWithText(InkWell, label);
          expect(tester.getCenter(tab), tester.getCenter(find.text(label)));
        }
        expect(
          tester.getTopLeft(find.text('推荐')).dx,
          tester.getTopLeft(find.byType(PosterCard).first).dx,
        );
      }

      checkAlignment();
      // 文字左边的留白也应归属「电影」，不能触发前一项。
      await tester.tapAt(
        tester.getRect(find.text('电影')).centerLeft - const Offset(6, 0),
      );
      await tester.pumpAndSettle();
      expect(find.byType(PosterCard), findsOneWidget);
      checkAlignment();
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.android,
    }),
  );

  testWidgets('点播窄屏三列，目录系统返回，Ctrl+F 站内搜索与 Esc 收起', (tester) async {
    final app = await _app();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 780);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_wrap(app, const HomePage(), scale: 1.3));
    await tester.pumpAndSettle();
    final cards = find.byType(PosterCard);
    expect(cards, findsNWidgets(3));
    expect(tester.getTopLeft(cards.first).dy, tester.getTopLeft(cards.last).dy);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('剧场'));
    await tester.pumpAndSettle();
    expect(cards, findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(cards, findsNWidgets(3));
    await _find(tester);
    expect(
      tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
      isTrue,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.byTooltip('仅搜索当前站点'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '远山');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(app.pendingSearchSiteKey, 'demo');
    expect(app.pendingSearchKeyword, '远山');
    expect(tester.takeException(), isNull);
  });

  testWidgets('续播仅同源同 ID 且未播完可见，入口复用详情自动播放且不预取', (tester) async {
    final app = await _app();
    final source = app.sourceService as _Source;
    app.history = [
      const HistoryItem(
        key: 'another|1',
        sourceKey: 'another',
        vodId: '1',
        name: '远山',
        updatedAt: 2,
        positionMs: 1,
        durationMs: 100,
      ),
      _history.copyWith(positionMs: _history.durationMs),
    ];
    await tester.pumpWidget(_wrap(app, const HomePage()));
    await tester.pumpAndSettle();
    expect(find.text('继续观看'), findsNothing);
    app.history = [_history];
    await app.setPlayerSettings(app.playerSettings.copyWith(incognito: true));
    await tester.pumpAndSettle();
    expect(find.text('继续观看'), findsNothing);
    await app.setPlayerSettings(app.playerSettings.copyWith(incognito: false));
    await tester.pumpAndSettle();
    expect(find.text('第二集 · 已看 42%'), findsOneWidget);
    expect(source.detailCalls, 0);
    await tester.tap(find.text('继续观看'));
    await tester.pumpAndSettle();
    final detail = tester.widget<DetailPage>(find.byType(DetailPage));
    expect(detail.autoPlay, isTrue);
    expect(detail.item.id, _film.id);
    expect(source.detailCalls, 1);
  });

  testWidgets(
    '普通首页续播条保持单行，长标题、大字号和多条进度可操作',
    (tester) async {
      final app = await _app();
      final source = app.sourceService as _Source;
      source.homeItems = [
        for (var i = 1; i <= 8; i++)
          VodItem(
            id: '$i',
            sourceKey: 'demo',
            name: '很长的片名用于检查截断第$i部',
            pic: 'https://demo.invalid/$i.jpg',
          ),
      ];
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.view.physicalSize = const Size(1440, 900);
      await tester.pumpWidget(_wrap(app, const HomePage()));
      await tester.pumpAndSettle();
      // 推荐列表有足够多的海报也不应把第一张放大。
      expect(find.byKey(const ValueKey('shelf-1')), findsNothing);
      app.history = [
        for (final item in source.homeItems.take(3))
          HistoryItem(
            key: 'demo|${item.id}',
            sourceKey: 'demo',
            vodId: item.id,
            name: item.name,
            updatedAt: 1,
            durationMs: 100000,
            positionMs: 42000,
            episodeIndex: 1,
            episodeName: '第二集',
          ),
      ];
      await app.setPlayerSettings(app.playerSettings.copyWith(incognito: true));
      await app.setPlayerSettings(
        app.playerSettings.copyWith(incognito: false),
      );
      await tester.pumpAndSettle();
      final strip = find.byKey(const Key('home-resume-strip'));
      expect(tester.getSize(strip).height, lessThanOrEqualTo(88));
      expect(find.text('第二集 · 已看 42%'), findsNWidgets(3));
      expect(
        tester.getTopLeft(find.byType(PosterCard).first).dy,
        lessThan(300),
      );
      expect(tester.takeException(), isNull);
      tester.view.physicalSize = const Size(320, 740);
      await tester.pumpWidget(_wrap(app, const HomePage(), scale: 1.6));
      await tester.pumpAndSettle();
      expect(tester.getSize(strip).height, lessThan(115));
      expect(tester.takeException(), isNull);
      await tester.drag(strip, const Offset(-600, 0));
      await tester.pumpAndSettle();
      expect(source.detailCalls, 0);
      await tester.tap(
        find.descendant(of: strip, matching: find.byTooltip('查看详情')).last,
      );
      await tester.pumpAndSettle();
      final detail = tester.widget<DetailPage>(find.byType(DetailPage));
      expect(detail.item.id, '3');
      expect(detail.autoPlay, isFalse);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.android,
    }),
  );

  testWidgets('macOS 首页保留原续播布局', (tester) async {
    final app = await _app();
    app.history = [_history];
    await tester.pumpWidget(_wrap(app, const HomePage()));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('home-resume-strip')), findsNothing);
    expect(find.text('第二集 · 已看 42%'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('#117 功能权限只限制对应入口，关闭或清空关键词后恢复首页与分类', (tester) async {
    final app = await _app();
    app.viewerRuntime = await ViewerMemberRuntime.bootstrap(app.store);
    final member = app.activeViewerMember!;
    (app.sourceService as _Source).homeItems = [
      for (var i = 0; i < 20; i++)
        VodItem(id: '$i', name: '远山$i', sourceKey: 'demo'),
    ];
    await app.setContentFilter(
      const ContentFilterSettings(enabled: false, keywords: []),
    );
    await tester.pumpWidget(_wrap(app, const HomePage()));
    await tester.pumpAndSettle();
    expect(find.byType(PosterCard), findsWidgets);
    for (final search in [true, false]) {
      await app.updateViewerMember(
        ViewerMemberRecord(
          id: member.id,
          displayName: member.displayName,
          allowSearch: search,
          allowDownloads: !search,
        ),
      );
      await tester.pumpAndSettle();
      expect(app.familyAllowsVod(_film, surface: 'search'), search);
      expect(app.familyAllowsVod(_film, surface: 'download'), !search);
      expect(find.byType(PosterCard), findsWidgets);
      expect(find.textContaining('屏蔽词'), findsNothing);
    }
    await app.setContentFilter(
      const ContentFilterSettings(enabled: true, keywords: ['远山']),
    );
    await tester.pumpAndSettle();
    expect(find.byType(PosterCard), findsNothing);
    expect(find.textContaining('20 条内容命中了屏蔽词'), findsOneWidget);
    await app.setContentFilter(
      const ContentFilterSettings(enabled: false, keywords: ['远山']),
    );
    await tester.pumpAndSettle();
    expect(find.byType(PosterCard), findsWidgets);
    await app.setContentFilter(
      const ContentFilterSettings(enabled: true, keywords: []),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('电影'));
    await tester.pumpAndSettle();
    expect(find.byType(PosterCard), findsOneWidget);
    expect(find.textContaining('屏蔽词'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('#117 同一档案仅改变分级时刷新首页，区分分级与屏蔽词', (tester) async {
    final app = await _app();
    app.viewerRuntime = await ViewerMemberRuntime.bootstrap(app.store);
    final member = app.activeViewerMember!;
    Future<void> setRating(int rating) async {
      await app.updateViewerMember(
        ViewerMemberRecord(
          id: member.id,
          displayName: member.displayName,
          maxRating: rating,
          allowSearch: false,
        ),
      );
      await tester.pumpAndSettle();
    }

    await setRating(12);
    await tester.pumpWidget(_wrap(app, const HomePage()));
    await tester.pumpAndSettle();
    expect(find.byType(PosterCard), findsNothing);
    expect(find.textContaining('家庭档案'), findsWidgets);
    expect(find.textContaining('屏蔽词'), findsNothing);
    await app.setContentFilter(
      const ContentFilterSettings(enabled: true, keywords: ['远山']),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('1 条内容命中了屏蔽词'), findsOneWidget);
    expect(find.textContaining('家庭档案'), findsWidgets);
    await setRating(18);
    expect(find.byType(PosterCard), findsNWidgets(2));
    await setRating(12);
    expect(find.byType(PosterCard), findsNothing);
  });

  testWidgets('#117 儿童同档案授权后自动展示，撤回许可立即隐藏', (tester) async {
    final app = await _app();
    app.viewerRuntime = await ViewerMemberRuntime.bootstrap(app.store);
    app.activeProfileId = 'sub1';
    const child = ViewerId('kid');
    await app.createViewerMember(
      id: child.value,
      displayName: '小童',
      kind: ViewerKind.child,
    );
    await app.switchViewerMember(child);
    await tester.pumpWidget(_wrap(app, const HomePage()));
    await tester.pumpAndSettle();
    expect(find.byType(PosterCard), findsNothing);
    Future<void> update(FamilyAllowanceBook book) async {
      await app.store.writeRawMeta(
        AppState.kFamilyAllowanceStoreKey,
        jsonEncode(book.toJson()),
      );
      app.refreshFamilyVisibility();
      await tester.pumpAndSettle();
    }

    await update(
      FamilyAllowanceBook.empty().grant((
        memberId: child.value,
        profileId: 'sub1',
        workId: AppState.workKeyForVod(_film),
        grantedAtMs: 1,
      )),
    );
    expect(find.byType(PosterCard), findsOneWidget);
    expect(find.text('远山'), findsOneWidget);
    await update(FamilyAllowanceBook.empty());
    expect(find.byType(PosterCard), findsNothing);
  });

  testWidgets('#117 档案权限隐藏搜索结果时不提示调整内容过滤', (tester) async {
    final app = await _app();
    app.viewerRuntime = await ViewerMemberRuntime.bootstrap(app.store);
    final member = app.activeViewerMember!;
    await app.updateViewerMember(
      ViewerMemberRecord(
        id: member.id,
        displayName: member.displayName,
        allowSearch: false,
      ),
    );
    await tester.pumpWidget(_wrap(app, const SearchPage()));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '远山');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.byType(PosterCard), findsNothing);
    expect(find.textContaining('当前档案未开启搜索'), findsOneWidget);
    expect(find.textContaining('内容过滤'), findsNothing);
  });

  testWidgets('成人切换至儿童的首帧不保留旧目录或进度，切回恢复', (tester) async {
    final app = await _app();
    final runtime = await ViewerMemberRuntime.bootstrap(app.store);
    app.viewerRuntime = runtime;
    final adult = app.activeViewerId = runtime.activeViewerId;
    const child = ViewerId('cinema-child');
    await app.createViewerMember(
      id: child.value,
      displayName: '小童',
      kind: ViewerKind.child,
      maxRating: 10,
      allowSearch: false,
      allowDownloads: false,
    );
    app.history = [_history];
    await tester.pumpWidget(_wrap(app, const HomePage()));
    await tester.pumpAndSettle();
    expect(find.text('第二集 · 已看 42%'), findsOneWidget);
    expect(await app.switchViewerMember(child), isTrue);
    await tester.pump();
    expect(app.familyRestrictedActive, isTrue);
    expect(find.text('远山'), findsNothing);
    expect(find.byType(PosterCard), findsNothing);
    expect(find.text('第二集 · 已看 42%'), findsNothing);
    await tester.pumpAndSettle();
    expect(find.byType(PosterCard), findsNothing);
    expect(find.textContaining('家庭档案'), findsWidgets);
    expect(find.textContaining('屏蔽词'), findsNothing);
    expect(await app.switchViewerMember(adult), isTrue);
    await tester.pumpAndSettle();
    expect(find.byType(PosterCard), findsNWidgets(3));
  });

  testWidgets('站点选择、窄屏搜索、系统返回保留搜索记录，不把事件交给隐藏首页', (tester) async {
    final app = await _app();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 780);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _wrap(
        app,
        const IndexedStack(
          index: 1,
          children: [
            TickerMode(enabled: false, child: HomePage()),
            SearchPage(),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _find(tester);
    expect(
      tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
      isTrue,
    );
    tester.view.viewInsets = FakeViewPadding(
      bottom: 340 * tester.view.devicePixelRatio,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('选择搜索站点'));
    await tester.pumpAndSettle();
    expect(find.text('选择搜索源'), findsOneWidget);
    expect(tester.getBottomLeft(find.text(_site.name)).dy, lessThan(440));
    await tester.tap(find.text(_site.name));
    await tester.pumpAndSettle();
    expect(find.byTooltip('取消指定站点'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '远山');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.byType(PosterCard), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('最近搜索'), findsOneWidget);
    expect(find.byType(PosterCard), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窗口跨越宽窄断点仍保留手动列数，文字缩放后海报比例不变', (tester) async {
    final app = await _app();
    app.homeColumns = 4;
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final width in [320.0, 720.0, 1280.0]) {
      await tester.binding.setSurfaceSize(Size(width, 900));
      await tester.pumpWidget(_wrap(app, const HomePage(), scale: 1.6));
      await tester.pumpAndSettle();
      final grid = tester.widget<SliverGrid>(find.byType(SliverGrid));
      final delegate =
          grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
      expect(delegate.crossAxisCount, 4);
      final card = find.byType(PosterCard).first;
      final size = tester.getSize(card);
      final posterHeight =
          size.height - tester.widget<PosterCard>(card).captionHeight!;
      expect(posterHeight, closeTo(size.width * 1.5, 0.1));
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('海报 Tab 后回车打开，跨源按钮独立响应触控', (tester) async {
    int opened = 0;
    int variants = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 140,
            height: 260,
            child: PosterCard(
              item: const VodItem(id: '1', name: '远山', sameFromOtherSources: 3),
              onTap: () => opened++,
              onShowSources: () => variants++,
              captionHeight: 48,
            ),
          ),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(opened, 1);
    await tester.tap(find.text('另有 3 个源'));
    await tester.pumpAndSettle();
    expect(variants, 1);
    expect(opened, 1);
    await tester.pump(const Duration(milliseconds: 400));
  });
}
