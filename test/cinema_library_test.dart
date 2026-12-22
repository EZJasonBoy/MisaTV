import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/core/platform/window_service.dart';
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
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/pages/favorites_page.dart';
import 'package:kniephos/ui/pages/history_page.dart';
import 'package:kniephos/ui/pages/search_page.dart';
import 'package:kniephos/ui/widgets/poster_card.dart';
import 'package:kniephos/ui/widgets/poster_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:kniephos/models/viewer_identity.dart';
import 'package:kniephos/services/viewer/member_runtime.dart';
import 'package:kniephos/ui/pages/library_page.dart';
import 'package:kniephos/ui/pages/media_library_page.dart';
import 'package:kniephos/ui/pages/media_library_index_page.dart';
import 'package:kniephos/ui/pages/sync_page.dart';
import 'package:kniephos/ui/pages/video_downloads_page.dart';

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
  name: '远山的另一边有一条弯弯曲曲的小路沿着山脊通向海边',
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

  @override
  Future<List<VodItem>> search(SourceBean site, String keyword) async => [
    _film,
  ];
}

Future<AppState> _app() async {
  SharedPreferences.setMockInitialValues({});
  final http = AppHttp();
  final source = _Source(http);
  final app =
      AppState(
          store: await LocalStore.create(),
          http: http,
          sourceService: source,
          searchService: SearchService(source),
          liveService: LiveService(http, source),
          driveTokens: {},
        )
        ..debugSetConfig(const SiteConfig(sites: [_site]))
        ..showMovieQuotes = false;
  app.viewerRuntime = await ViewerMemberRuntime.bootstrap(app.store);
  await app.createViewerMember(
    id: 'child',
    displayName: '儿童',
    kind: ViewerKind.child,
    maxRating: 10,
  );
  return app;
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

void main() {
  testWidgets(
    '从追片打开年度报告、追剧和提醒只显示一个返回按钮，Windows 顶栏可拖动',
    (tester) async {
      final app = await _app();
      app.playerSettings = app.playerSettings.copyWith(
        checkUpdatesOnStartup: false,
      );
      final windows = defaultTargetPlatform == TargetPlatform.windows;
      final chrome = windows && hasCustomWindowChrome;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(windows ? 1024 : 360, 780);
      addTearDown(tester.view.reset);
      const channel = MethodChannel('window_manager');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'isMaximized' || call.method == 'isFullScreen') {
          return false;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        KniephosApp(
          state: app,
          rootBuilder: () => const Scaffold(body: LibraryPage()),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> tap(Finder finder) async {
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      Future<void> checkBar(String title) async {
        expect(appTitleBarVisible.value, isFalse);
        expect(find.byType(AppBar), findsOneWidget);
        expect(find.byType(BackButton), findsOneWidget);
        expect(find.text(title), findsOneWidget);
        final bar = find.byType(AppBar);
        expect(
          find.descendant(of: bar, matching: find.byIcon(Icons.remove_rounded)),
          chrome ? findsOneWidget : findsNothing,
        );
        calls.clear();
        await tester.dragFrom(
          tester.getCenter(bar),
          const Offset(50, 0),
          kind: PointerDeviceKind.mouse,
        );
        await tester.pumpAndSettle();
        expect(
          calls.where((c) => c == 'startDragging'),
          hasLength(chrome ? 1 : 0),
        );
        if (chrome) {
          for (final (icon, method) in [
            (Icons.remove_rounded, 'minimize'),
            (Icons.crop_square_rounded, 'maximize'),
            (Icons.close_rounded, 'close'),
          ]) {
            await tap(find.descendant(of: bar, matching: find.byIcon(icon)));
            expect(calls, contains(method));
          }
        }
        expect(tester.takeException(), isNull);
      }

      for (final (page, title) in [
        (const SyncPage(), '多端同步'),
        (const VideoDownloadsPage(), '下载管理'),
        (const MediaLibraryPage(), '媒体库'),
        (const MediaLibraryIndexPage(), '私人媒体库'),
      ]) {
        appNavigatorKey.currentState!.push(
          MaterialPageRoute<void>(builder: (_) => page),
        );
        await tester.pumpAndSettle();
        await checkBar(title);
        await tap(find.byType(BackButton));
      }

      await tap(find.byKey(const Key('library-open-viewing-stats')));
      await checkBar('年度观看报告');
      await tap(find.byKey(const Key('viewing-stats-refresh')));
      expect(find.byKey(const Key('viewing-stats-page')), findsOneWidget);
      await tap(find.byType(BackButton));
      expect(appTitleBarVisible.value, isTrue);

      await tap(find.byKey(const Key('library-open-follow')));
      await checkBar('追剧中心');
      final reminders = find.byKey(const Key('follow-reminders-entry'));
      await tap(reminders);
      await checkBar('更新提醒');
      await tap(find.byType(BackButton));
      expect(reminders, findsOneWidget);
      await tap(reminders);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(reminders, findsOneWidget);
      await tap(find.byType(BackButton));
      expect(find.byType(LibraryPage), findsOneWidget);
      expect(appTitleBarVisible.value, isTrue);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.android,
    }),
  );

  testWidgets(
    '历史与收藏使用等大竖封面，宽屏多列、窄屏大字单列，管理操作独立响应',
    (tester) async {
      final app = await _app();
      app.history = [
        _history,
        const HistoryItem(key: 'demo|2', name: '第二部', updatedAt: 2),
      ];
      app.favorites = const [
        FavoriteItem(
          key: 'demo|1',
          name: '远山',
          title: '我的远山',
          year: '2025',
          type: '剧情',
          sourceName: '测试放映室',
          hasUpdate: true,
          updateNote: '更新至第六集',
          createdAt: 1,
          updatedAt: 1,
        ),
        FavoriteItem(
          key: 'demo|2',
          name: '第二部',
          note: '周末再看',
          createdAt: 2,
          updatedAt: 2,
        ),
      ];
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final page in [
        const HistoryPage(embedded: true),
        const FavoritesPage(embedded: true),
      ]) {
        final history = page is HistoryPage;
        for (final wide in [true, false]) {
          tester.view.physicalSize = Size(wide ? 1440 : 320, 800);
          await tester.pumpWidget(_wrap(app, page, scale: wide ? 1 : 1.8));
          await tester.pumpAndSettle();
          final posters = find.byType(PosterImage);
          expect(posters, findsNWidgets(2));
          final first = tester.getRect(posters.first);
          final last = tester.getRect(posters.last);
          expect(first.size, const Size(68, 102));
          expect(last.size, first.size);
          expect(wide ? last.top : last.left, wide ? first.top : first.left);
          final title = find.text(history ? _history.name : '我的远山');
          expect(tester.getTopLeft(title).dx, greaterThan(first.right));
          if (history) {
            final bar = find.byType(LinearProgressIndicator);
            expect(tester.widget<LinearProgressIndicator>(bar).value, .42);
            expect(tester.getTopLeft(bar).dx, greaterThan(first.right));
          } else {
            expect(find.text('有更新 · 更新至第六集'), findsOneWidget);
            expect(find.text('周末再看'), findsOneWidget);
          }
          expect(tester.takeException(), isNull);
        }
        if (history) {
          await tester.tap(find.byTooltip('移除此记录').last);
          await tester.pumpAndSettle();
          expect(app.history.single.key, _history.key);
        } else {
          await tester.tap(find.byTooltip('管理收藏').first);
          await tester.pumpAndSettle();
          expect(find.text('编辑标题与备注'), findsOneWidget);
          expect(find.text('取消收藏'), findsOneWidget);
          expect(app.favorites.first.hasUpdate, isTrue);
          await tester.tap(find.text('编辑标题与备注'));
          await tester.pumpAndSettle();
          await tester.enterText(find.byType(TextField).first, '远山新标题');
          await tester.tap(find.text('保存'));
          await tester.pumpAndSettle();
          expect(find.text('远山新标题'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      }
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.android,
    }),
  );

  testWidgets('窄屏清晰度菜单和搜索结果切到儿童首帧清空', (tester) async {
    final app = await _app();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 720);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_wrap(app, const SearchPage()));
    await tester.enterText(find.byType(TextField), '远山');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.byType(PosterCard), findsOneWidget);
    await tester.tap(find.byTooltip('按清晰度筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('clarity-filter-uhd4k')));
    await tester.pumpAndSettle();
    expect(find.text('此清晰度下没有结果'), findsOneWidget);
    await tester.tap(find.text('显示全部清晰度'));
    await tester.pumpAndSettle();
    expect(find.byType(PosterCard), findsOneWidget);
    await app.switchViewerMember(const ViewerId('child'));
    await tester.pump();
    expect(find.text('远山'), findsNothing);
    expect(find.byType(PosterCard), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('历史与收藏换页、缩放和儿童档案隔离', (tester) async {
    final app = await _app();
    app.history = [_history];
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final width in [1280.0, 720.0, 320.0]) {
      tester.view.physicalSize = Size(width, 800);
      await tester.pumpWidget(_wrap(app, const LibraryPage(), scale: 1.25));
      await tester.pumpAndSettle();
      expect(find.text(_history.name), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
    await tester.enterText(find.byType(TextField), '远山');
    await tester.pumpAndSettle();
    await tester.tap(find.text('收藏'));
    await tester.pumpAndSettle();
    expect(find.text('还没有收藏'), findsOneWidget);
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    expect(find.text('远山'), findsOneWidget);
    await app.switchViewerMember(const ViewerId('child'));
    await tester.pump();
    expect(find.text('远山'), findsNothing);
    expect(find.text(_history.name), findsNothing);
    expect(find.text('还没有观看记录'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
