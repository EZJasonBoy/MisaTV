import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/core/theme/app_theme.dart';
import 'package:kniephos/models/nav_bar_position.dart';
import 'package:kniephos/models/windows_render.dart';
import 'package:kniephos/services/cms_source.dart';
import 'package:kniephos/services/jar_spider_service.dart';
import 'package:kniephos/services/js_spider_service.dart';
import 'package:kniephos/services/live_service.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/pages/home_page.dart';
import 'package:kniephos/ui/pages/live_page.dart';
import 'package:kniephos/ui/pages/settings_page.dart';
import 'package:kniephos/ui/shell/app_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _bar = find.byKey(const ValueKey('main-navigation'));
Finder _item(String name) =>
    find.descendant(of: _bar, matching: find.text(name));

Future<AppState> _shell(WidgetTester tester, {bool autoHide = false}) async {
  await tester.binding.setSurfaceSize(const Size(1280, 850));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final http = AppHttp();
  final source = SourceService(
    CmsSource(http),
    JsSpiderService(),
    PySpiderService(),
    JarSpiderService(http: http),
  );
  final app =
      AppState(
          store: await LocalStore.create(),
          http: http,
          sourceService: source,
          searchService: SearchService(source),
          liveService: LiveService(http, source),
          driveTokens: {},
        )
        ..eulaAccepted = true
        ..navBarAutoHide = autoHide;
  app.navBarPosition = app.store.navBarPosition;
  await tester.pumpWidget(
    AppScope(
      state: app,
      child: MaterialApp(
        theme: AppTheme.build(app.accentColor, Brightness.dark),
        home: const AppShell(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return app;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  final windows = TargetPlatformVariant.only(TargetPlatform.windows);

  testWidgets('Windows 播放与外观可设置解码及纹理，重读和恢复默认', (tester) async {
    final app = await _shell(tester);
    await tester.tap(_item('设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('播放与外观').first);
    await tester.pumpAndSettle();
    Future<void> tap(String label) async {
      final item = find.text(label).last;
      await tester.ensureVisible(item);
      await tester.pumpAndSettle();
      await tester.tap(item);
      await tester.pumpAndSettle();
    }

    await tap('视频渲染');
    await tap('自动');
    await tap('D3D11 优先');
    await tap('原始尺寸');
    await tap('最高 720p');
    await tap('复用未变化的纹理（实验性）');
    final settings = (await LocalStore.create())
        .loadPlayerSettings()
        .windowsRender;
    expect(settings.decoder, WindowsDecoder.d3d11);
    expect(settings.limit, TextureLimit.hd);
    expect(settings.reuse, isTrue);
    await tap('恢复渲染默认值');
    expect(
      app.playerSettings.windowsRender.toJson(),
      const WindowsRender().toJson(),
    );
    await tester.pumpWidget(const SizedBox());
  }, variant: windows);

  testWidgets('桌面快捷键切换导航，缩窄侧栏后设置分类仍可访问', (tester) async {
    final app = await _shell(tester);
    await app.setNavBarPosition(NavBarPosition.left);
    await tester.pumpAndSettle();
    final expandedWidth = tester.getSize(_bar).width;
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit6);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);
    await tester.tap(find.text('播放与外观'));
    await tester.pumpAndSettle();
    await tester.binding.setSurfaceSize(const Size(760, 560));
    await tester.pumpAndSettle();
    expect(tester.getSize(_bar).width, lessThan(expandedWidth));
    expect(find.text('外观'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: windows);

  testWidgets('安卓 360 宽追片与自动隐藏导航可用触屏打开', (tester) async {
    await _shell(tester, autoHide: true);
    await tester.binding.setSurfaceSize(const Size(360, 740));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('展开导航'));
    await tester.pumpAndSettle();
    await tester.tap(_item('追片'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('年度报告'), findsOneWidget);
    expect(find.byTooltip('追剧中心'), findsOneWidget);
    expect(find.text('还没有观看记录'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('导航切换按需挂载，保留已访问页并暂停后台动画', (tester) async {
    await _shell(tester);
    final home = find.byType(HomePage, skipOffstage: false);
    final settings = find.byType(SettingsPage, skipOffstage: false);
    final original = tester.state(home);
    expect(settings, findsNothing);
    expect(find.byType(LivePage, skipOffstage: false), findsNothing);
    await tester.tap(_item('设置'));
    await tester.pumpAndSettle();
    expect(settings, findsOneWidget);
    expect(TickerMode.valuesOf(tester.element(home)).enabled, isFalse);
    await tester.tap(_item('首页'));
    await tester.pumpAndSettle();
    expect(tester.state(home), same(original));
    expect(TickerMode.valuesOf(tester.element(home)).enabled, isTrue);
    expect(TickerMode.valuesOf(tester.element(settings)).enabled, isFalse);
    await tester.pumpWidget(const SizedBox());
  }, variant: windows);

  testWidgets('普通状态变化仍送达页面，只在窗口配置变化时重建主题', (tester) async {
    final app = await _shell(tester);
    var builds = 0;
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: WindowSettingsBuilder(
          state: app,
          builder: (_) {
            builds++;
            return Builder(
              builder: (context) => Text(
                AppScope.of(context).navBarPosition.name,
                textDirection: TextDirection.ltr,
              ),
            );
          },
        ),
      ),
    );
    await app.setNavBarPosition(NavBarPosition.right);
    await tester.pump();
    expect(find.text('right'), findsOneWidget);
    expect(builds, 1);
    await app.setThemeMode(ThemeMode.light);
    await tester.pump();
    expect(builds, 2);
    await tester.pumpWidget(const SizedBox());
  }, variant: windows);

  testWidgets('外观设置可实时切换底部、左侧、右侧，设置页不重置，偏好写入本地及备份', (tester) async {
    final app = await _shell(tester);
    expect(tester.getCenter(_bar).dy, greaterThan(750));
    expect(
      tester.getCenter(_item('首页')).dx,
      lessThan(tester.getCenter(_item('设置')).dx),
    );
    await tester.tap(_item('设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('播放与外观').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('外观').first);
    await tester.pumpAndSettle();
    for (final pos in [
      NavBarPosition.left,
      NavBarPosition.right,
      NavBarPosition.bottom,
    ]) {
      final chip = find.byKey(ValueKey('nav-position-${pos.name}'));
      await tester.ensureVisible(chip);
      await tester.tap(chip);
      await tester.pumpAndSettle();
      expect(tester.widget<ChoiceChip>(chip).selected, isTrue);
      expect(app.navBarPosition, pos);
      expect((await LocalStore.create()).navBarPosition, pos);
      expect(app.buildBackupData()['navBarPosition'], pos.name);
      final center = tester.getCenter(_bar);
      if (pos == NavBarPosition.bottom) {
        expect(center.dy, greaterThan(750));
      } else {
        expect(
          center.dx,
          pos == NavBarPosition.left ? lessThan(100) : greaterThan(1180),
        );
        expect(
          tester.getCenter(_item('首页')).dy,
          lessThan(tester.getCenter(_item('设置')).dy),
        );
      }
    }
    await tester.pumpWidget(const SizedBox());
  }, variant: windows);

  testWidgets('自动隐藏从所选边缘唤出，鼠标离开后收起，矮窗口仍可访问六个入口', (tester) async {
    SharedPreferences.setMockInitialValues({
      LocalStore.kNavBarPosition: 'right',
    });
    final app = await _shell(tester, autoHide: true);
    expect(tester.getTopLeft(_bar).dx, greaterThanOrEqualTo(1280));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(600, 400));
    addTearDown(mouse.removePointer);
    await mouse.moveTo(const Offset(1, 400));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(_bar).dx, greaterThanOrEqualTo(1280));
    await mouse.moveTo(const Offset(1279, 400));
    await tester.pumpAndSettle();
    expect(tester.getTopRight(_bar).dx, lessThan(1280));
    await tester.tap(_item('设置'));
    await tester.pumpAndSettle();
    expect(find.text('播放与外观'), findsOneWidget);
    await mouse.moveTo(const Offset(600, 400));
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(_bar).dx, greaterThanOrEqualTo(1280));
    await app.setNavBarPosition(NavBarPosition.left);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(tester.getTopRight(_bar).dx, lessThanOrEqualTo(0));
    await mouse.moveTo(const Offset(1, 400));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(_bar).dx, greaterThan(0));
    await app.setNavBarAutoHide(false);
    await app.setNavBarSize(3);
    await tester.binding.setSurfaceSize(const Size(960, 300));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: _bar, matching: find.byType(InkWell)),
      findsNWidgets(6),
    );
    expect(find.byTooltip('首页'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: windows);

  testWidgets('移动端保留桌面偏好，实际导航仍在底部', (tester) async {
    SharedPreferences.setMockInitialValues({
      LocalStore.kNavBarPosition: 'left',
    });
    final app = await _shell(tester);
    expect(app.navBarPosition, NavBarPosition.left);
    expect(tester.getCenter(_bar).dy, greaterThan(750));
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  test('旧数据及未知位置默认在底部', () async {
    expect(NavBarPosition.parse(null), NavBarPosition.bottom);
    SharedPreferences.setMockInitialValues({
      LocalStore.kNavBarPosition: 'unknown',
    });
    expect((await LocalStore.create()).navBarPosition, NavBarPosition.bottom);
  });
}
