import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/core/app_variant.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/core/theme/app_theme.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/live_service.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/pages/detail_page.dart';
import 'package:kniephos/ui/pages/player/player_sheet.dart';
import 'package:kniephos/ui/widgets/poster_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'misa_06_02/support.dart' show TestSource;

const _site = SourceBean(
  key: 'sample',
  name: '测试片库',
  type: 0,
  api: 'https://example.invalid/vod',
);

final _series = VodDetail(
  id: 'demo',
  name: '山海之间',
  year: '2026',
  area: '中国大陆',
  type: '自然 / 纪录片',
  director: '江川',
  actor: '黄河，长江',
  des: '沿着河流一路走进山谷，寻找四季的颜色。' * 32,
  flags: const ['主线', '备用'],
  episodes: {
    '主线': [
      for (var i = 1; i <= 72; i++)
        Episode(name: '第$i集', url: 'https://example.invalid/$i.mp4'),
    ],
    '备用': const [
      Episode(name: '特别篇', url: 'https://example.invalid/extra.mp4'),
    ],
  },
  sourceKey: _site.key,
);

class _Source extends TestSource {
  _Source(super.http, this.longTitle);
  final bool longTitle;

  @override
  Future<VodDetail?> detail(
    SourceBean site,
    String id, {
    String name = '',
  }) async => longTitle
      ? VodDetail.fromJson({..._series.toJson(), 'name': '穿越山海之间寻找四季的颜色' * 8})
      : _series;
}

Future<AppState> _app({bool longTitle = false, bool withHistory = true}) async {
  SharedPreferences.setMockInitialValues({});
  final http = AppHttp();
  final source = _Source(http, longTitle);
  final app = AppState(
    store: await LocalStore.create(),
    http: http,
    sourceService: source,
    searchService: SearchService(source),
    liveService: LiveService(http, source),
    driveTokens: <String, String>{},
  );
  app.debugSetConfig(const SiteConfig(sites: [_site]));
  if (!withHistory) return app;
  await app.recordHistory(
    detail: _series,
    site: _site,
    flag: '主线',
    episodeName: '第71集',
    episodeIndex: 70,
    url: 'https://example.invalid/71.mp4',
    positionMs: 300000,
    durationMs: 1200000,
  );
  return app;
}

void main() {
  for (final (platform, size, brightness, scale) in const [
    (TargetPlatform.android, Size(360, 740), Brightness.dark, 1.3),
    (TargetPlatform.windows, Size(840, 600), Brightness.dark, 1.3),
    (TargetPlatform.android, Size(360, 800), Brightness.light, 1.4),
    (TargetPlatform.windows, Size(480, 620), Brightness.dark, 1.0),
    (TargetPlatform.windows, Size(960, 640), Brightness.light, 1.6),
  ]) {
    testWidgets(
      '详情 $size 单幅画面，续播先于简介，焦点定位历史分页',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.reset);
        final app = await _app(longTitle: scale == 1.3);
        await tester.pumpWidget(
          AppScope(
            state: app,
            child: MaterialApp(
              theme: AppTheme.build(const Color(0xffa3cba4), brightness),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(scale)),
                child: child!,
              ),
              home: const DetailPage(
                item: VodItem(id: 'demo', name: '山海之间', sourceKey: 'sample'),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final play = find.byKey(const ValueKey('detail-play'));
        final jump = find.byKey(const ValueKey('detail-jump-episodes'));
        final art = tester.getRect(find.byType(PosterImage));
        final title = tester.getRect(find.textContaining('山海之间'));
        if (size.width < 760) {
          expect(art.width, size.width);
          expect(art.bottom, lessThan(tester.getRect(play).top));
          expect(
            tester.getRect(jump).bottom,
            lessThan(tester.getRect(find.text(_series.des)).top),
          );
        } else {
          expect(art.right, lessThan(title.left));
          expect(tester.getRect(jump).left, title.left);
        }
        expect(find.text('继续播放'), findsOneWidget);
        expect(find.textContaining('已看 25%'), findsOneWidget);
        expect(tester.getRect(play).bottom, lessThan(size.height));
        expect(
          tester.getRect(play).bottom,
          lessThan(tester.getRect(find.text(_series.des)).top),
        );
        expect(tester.getRect(jump).height, greaterThanOrEqualTo(48));
        await tester.ensureVisible(jump);
        await tester.pumpAndSettle();
        await tester.tap(jump);
        await tester.pumpAndSettle();
        expect(
          FocusManager.instance.primaryFocus?.debugLabel,
          'detail-episode-entry',
        );
        expect(find.text('第71集').hitTestable(), findsOneWidget);
        expect(find.text('第1集'), findsNothing);
        await tester.ensureVisible(find.text('备用'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('备用'));
        await tester.pumpAndSettle();
        expect(find.text('特别篇'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('detail-jump-episodes')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
      },
      variant: TargetPlatformVariant.only(platform),
      skip: kMisaTv,
    );
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    testWidgets(
      '空历史详情在宽窄布局间切换保留线路，系统返回只退出详情',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(360, 740);
        addTearDown(tester.view.reset);
        final app = await _app(withHistory: false);
        await tester.pumpWidget(
          AppScope(
            state: app,
            child: MaterialApp(
              theme: AppTheme.build(const Color(0xffa3cba4), Brightness.dark),
              home: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const DetailPage(
                          item: VodItem(
                            id: 'demo',
                            name: '山海之间',
                            sourceKey: 'sample',
                          ),
                        ),
                      ),
                    ),
                    child: const Text('打开详情'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开详情'));
        await tester.pumpAndSettle();
        expect(find.text('播放').hitTestable(), findsOneWidget);
        expect(find.text('继续播放'), findsNothing);
        expect(find.textContaining('已看'), findsNothing);
        expect(find.text('第1集').hitTestable(), findsOneWidget);
        await tester.tap(find.text('备用'));
        await tester.pumpAndSettle();
        for (final size in const [Size(840, 600), Size(480, 620)]) {
          tester.view.physicalSize = size;
          await tester.pumpAndSettle();
          expect(find.text('特别篇'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.text('打开详情').hitTestable(), findsOneWidget);
        expect(find.byType(DetailPage), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
      },
      variant: TargetPlatformVariant.only(platform),
      skip: kMisaTv,
    );
  }

  testWidgets('播放面板首焦点仍是操作项，Esc 和关闭按钮都只退出当前面板', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(480, 292);
    addTearDown(tester.view.reset);
    final entry = FocusNode();
    final first = FocusNode();
    addTearDown(entry.dispose);
    addTearDown(first.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              focusNode: entry,
              autofocus: true,
              onPressed: () => showPlayerSheet<void>(
                context,
                title: '画面与播放设置',
                rightDrawer: true,
                restoreFocus: entry,
                builder: (context) => SingleChildScrollView(
                  child: Column(
                    children: [
                      PlayerSheetTile(
                        focusNode: first,
                        leading: const Icon(Icons.high_quality_outlined),
                        title: '清晰度',
                        subtitle: '自动',
                        onTap: () {},
                      ),
                      PlayerSheetTile(
                        leading: const Icon(Icons.speed),
                        title: '倍速',
                        onTap: () {},
                      ),
                    ],
                  ),
                ),
              ),
              child: const Text('更多'),
            ),
          ),
        ),
      ),
    );
    for (final escape in [true, false]) {
      await tester.tap(find.text('更多'));
      await tester.pumpAndSettle();
      expect(first.hasPrimaryFocus, isTrue);
      expect(playerSheetDepth.value, 1);
      if (escape) {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      } else {
        await tester.tap(find.byTooltip('关闭面板'));
      }
      await tester.pumpAndSettle();
      expect(find.text('清晰度'), findsNothing);
      expect(entry.hasPrimaryFocus, isTrue);
      expect(playerSheetDepth.value, 0);
    }
  });
}
