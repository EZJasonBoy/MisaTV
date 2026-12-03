import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/services/cms_source.dart';
import 'package:kniephos/services/jar_spider_service.dart';
import 'package:kniephos/services/js_spider_service.dart';
import 'package:kniephos/services/live_service.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/pages/features_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<AppState> _app() async {
  final http = AppHttp();
  final source = SourceService(
    CmsSource(http),
    JsSpiderService(),
    PySpiderService(),
    JarSpiderService(http: http),
  );
  return AppState(
    store: await LocalStore.create(),
    http: http,
    sourceService: source,
    searchService: SearchService(source),
    liveService: LiveService(http, source),
    driveTokens: <String, String>{},
  );
}

/// 生产环境里功能页始终挂在 AppShell / ImmersiveShell 的 Scaffold 下，
/// ListTile 依赖它提供 Material 祖先；测试里补一个同样的外壳。
Widget _wrap(AppState app, Widget home) => AppScope(
  state: app,
  child: MaterialApp(
    theme: ThemeData.dark(useMaterial3: true),
    home: Scaffold(body: home),
  ),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('功能页承载内容过滤，默认关闭', (tester) async {
    final app = await _app();
    await tester.pumpWidget(_wrap(app, const FeaturesPage()));
    await tester.pump();

    expect(find.text('功能'), findsOneWidget);
    expect(find.text('内容过滤'), findsOneWidget);
    expect(find.text('已关闭'), findsOneWidget);
    expect(find.text('屏蔽 R18 / 成人内容'), findsOneWidget);
    expect(find.text('屏蔽关键词'), findsOneWidget);
  });

  testWidgets('开启后状态与开关同步', (tester) async {
    final app = await _app();
    // 直接写入已开启且带密码的配置，绕过密码弹窗（弹窗本身由人工流程覆盖）。
    await app.setContentFilter(
      app.contentFilter.copyWith(enabled: true, passwordHash: 'scrypt\$x\$y'),
    );
    await tester.pumpWidget(_wrap(app, const FeaturesPage()));
    await tester.pump();

    expect(find.text('已开启'), findsOneWidget);
    final tile = tester.widget<SwitchListTile>(
      find.byType(SwitchListTile).first,
    );
    expect(tile.value, isTrue);
  });

  testWidgets('窄屏与宽屏都不溢出', (tester) async {
    final app = await _app();
    await tester.pumpWidget(_wrap(app, const FeaturesPage()));
    await tester.pump();

    for (final size in const [
      Size(1920, 1080),
      Size(800, 600),
      Size(390, 844),
    ]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(tester.takeException(), isNull, reason: 'size=$size');
    }
    await tester.binding.setSurfaceSize(null);
  });
}
