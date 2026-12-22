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
import 'package:kniephos/services/matching/source_ranking.dart';
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/immersive/immersive_search_page.dart';
import 'package:kniephos/ui/pages/search_page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Sources extends SourceService {
  _Sources({this.delay = const Duration(seconds: 2), this.empty = const {}})
    : super(
        CmsSource(AppHttp()),
        JsSpiderService(),
        PySpiderService(),
        JarSpiderService(),
      );

  final Duration delay;
  final Set<String> empty;
  final calls = <String>[];
  int active = 0;
  int peak = 0;

  @override
  Future<List<VodItem>> search(SourceBean site, String keyword) async {
    calls.add(site.key);
    active++;
    if (active > peak) peak = active;
    await Future<void>.delayed(delay);
    active--;
    if (empty.contains(site.key)) return [];
    return [
      VodItem(
        id: site.key,
        name: '影片 ${site.key}',
        sourceKey: site.key,
        year: '2026',
      ),
    ];
  }
}

List<SourceBean> _sites(int count, {int type = 3, String api = 'test.js'}) => [
  for (var i = 0; i < count; i++)
    SourceBean(key: 's$i', name: '源$i', type: type, api: api),
];

void main() {
  for (final immersive in [false, true]) {
    testWidgets('${immersive ? "沉浸" : "常规"}搜索可停止并保留已返回的结果', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final source = _Sources();
      final app = AppState(
        store: await LocalStore.create(),
        http: source.cms.http,
        sourceService: source,
        searchService: SearchService(source),
        liveService: LiveService(source.cms.http, source),
        driveTokens: {},
      );
      app.debugSetConfig(SiteConfig(sites: _sites(50, type: 1, api: 'cms')));
      app.requestSearch('影片');
      await tester.binding.setSurfaceSize(
        immersive ? const Size(960, 600) : const Size(360, 720),
      );
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        AppScope(
          state: app,
          child: MaterialApp(
            home: Scaffold(
              body: immersive
                  ? const ImmersiveSearchPage()
                  : const SearchPage(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 2200));
      expect(find.textContaining('16/50'), findsOneWidget);
      await tester.tap(find.byTooltip('停止搜索并保留结果'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      expect(find.byTooltip('停止搜索并保留结果'), findsNothing);
      expect(find.textContaining('16 条结果'), findsOneWidget);
      expect(source.calls, hasLength(32));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('300 个蜘蛛源分批返回，先显示首批，保留第 100 个之后的结果', (tester) async {
    final source = _Sources();
    final events = <SearchProgress>[];
    SearchService(source).search('影片', _sites(300)).listen(events.add);
    await tester.pump(const Duration(seconds: 3));
    expect(events.last.done, 32);
    expect(events.last.finished, isFalse);
    await tester.pump(const Duration(seconds: 20));
    expect(events.last.done, 300);
    expect(events.last.finished, isTrue);
    expect(events.last.timedOut, isFalse);
    expect(events.last.aggregatedItems, hasLength(300));
    expect(events.last.sourceItems.keys, contains('s299'));
    expect(source.calls.toSet(), hasLength(300));
    expect(source.peak, 32);
  });

  testWidgets('300 个 CMS 源排队超过 35 秒，每个源都能轮到', (tester) async {
    final events = <SearchProgress>[];
    final source = _Sources();
    SearchService(source)
        .search('影片', _sites(300, type: 1, api: 'cms'))
        .listen(events.add);
    await tester.pump(const Duration(seconds: 40));
    expect(events.last.done, 300);
    expect(events.last.aggregatedItems, hasLength(300));
    expect(source.peak, 16);
  });

  testWidgets('300 个共享 JAR 的源，空结果和冷却不截断其余源', (tester) async {
    final source = _Sources(empty: {for (int i = 0; i < 100; i++) 's$i'});
    final service = SearchService(source);
    final sites = _sites(300, api: 'csp_Test');
    service.markSiteFailed(sites[100], '失败');
    service.markSiteFailed(sites[100], '失败');
    SearchProgress? last;
    service.search('影片', sites).listen((event) => last = event);
    await tester.pump(const Duration(seconds: 205));
    expect(last!.finished, isTrue);
    expect(last!.done, 300);
    expect(last!.skipped, 1);
    expect(source.calls.toSet(), hasLength(299));
    expect(last!.aggregatedItems, hasLength(199));
    expect(last!.sourceItems['s299'], isNotEmpty);
  });

  testWidgets('播放器自动换源仍受整轮时间限制', (tester) async {
    final source = _Sources();
    SearchProgress? last;
    SearchService(source)
        .search(
          '影片',
          _sites(300, type: 1, api: 'cms'),
          autoFilter: AutoSwitchSearchFilter(
            titleKeyOf: (name) => name,
            sourceTitleKey: '影片',
          ),
        )
        .listen((event) => last = event);
    await tester.pump(const Duration(seconds: 40));
    expect(last!.timedOut, isTrue);
    expect(last!.done, 272);
    expect(source.calls.length, lessThan(300));
  });

  testWidgets('同一个 JAR 排队不消耗单源超时，不阻塞其他 JAR', (tester) async {
    final source = _Sources();
    source.jar.setServePoolSize(3);
    final events = <SearchProgress>[];
    final sites = [
      ..._sites(81, api: 'csp_Test'),
      const SourceBean(
        key: 'other',
        name: '独立源',
        type: 3,
        api: 'csp_Other',
        jar: 'other.jar',
      ),
    ];
    SearchService(source).search('影片', sites).listen(events.add);
    await tester.pump(const Duration(seconds: 60));
    expect(source.calls.take(4), contains('other'));
    expect(source.peak, 4);
    expect(events.last.done, 82);
    expect(events.last.aggregatedItems, hasLength(82));
  });

  testWidgets('主动取消后不再派发，迟到结果不写缓存或清除失败记录', (tester) async {
    final source = _Sources();
    final service = SearchService(source);
    final sites = _sites(300);
    final events = <SearchProgress>[];
    service.search('影片', sites).listen(events.add);
    await tester.pump(const Duration(seconds: 3));
    service.cancelActiveRound();
    final key = SearchService.healthKeyOf(sites[32]);
    service.breaker.recordFailure(key, '新记录');
    await tester.pump(const Duration(seconds: 20));
    expect(events.last.done, 32);
    expect(events.last.timedOut, isTrue);
    expect(source.calls, hasLength(64));
    expect(service.breaker.failureCount(key), 1);
    service.search('影片', [sites[32]]).listen(events.add);
    await tester.pump(const Duration(seconds: 3));
    expect(source.calls, hasLength(65));
  });

  test('手动搜索不会因其他关键词连续为空而跳过，去掉年份条件后能恢复条目', () async {
    final source = _Sources(delay: Duration.zero);
    final service = SearchService(source);
    final sites = _sites(1);
    final key = SearchService.healthKeyOf(sites.first);
    for (var i = 0; i < 10; i++) {
      service.breaker.recordEmpty(key);
    }
    final filtered = await service.search('影片 year:2025', sites).last;
    expect(filtered.aggregatedItems, isEmpty);
    expect(source.calls, hasLength(1));
    final all = await service.search('影片', sites).last;
    expect(all.aggregatedItems, hasLength(1));
    expect(all.filterSummary, isEmpty);
    expect(source.calls, hasLength(1));
  });
}
