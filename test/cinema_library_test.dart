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
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/pages/search_page.dart';
import 'package:kniephos/ui/widgets/poster_card.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:kniephos/models/viewer_identity.dart';
import 'package:kniephos/services/viewer/member_runtime.dart';
import 'package:kniephos/ui/pages/library_page.dart';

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
