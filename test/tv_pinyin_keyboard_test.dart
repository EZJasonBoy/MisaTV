import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kniephos/core/app_variant.dart';
import 'package:kniephos/ui/immersive/tv_pinyin_keyboard.dart';
import 'package:kniephos/ui/immersive/immersive_remote_scope.dart';
import 'package:kniephos/models/user_data.dart';

void main() {
  test('支持首字母、全拼、混输、数字和多音字', () {
    final index = TvTitleIndex(['西游记', '重庆森林', '流浪地球2', '西游记', '三体']);
    expect(index.matches('XYJ'), ['西游记']);
    expect(index.matches('xiYouJi'), ['西游记']);
    expect(index.matches('yj', prefix: '西'), ['西游记']);
    expect(index.matches('CQSL'), ['重庆森林']);
    expect(index.matches('chongqing'), ['重庆森林']);
    expect(index.matches('llDQ2'), ['流浪地球2']);
    expect(index.matches('santi'), ['三体']);
    expect(index.matches(''), isEmpty);
    expect(index.matches('unknown'), isEmpty);
  });

  test('电视渲染上限可保存，旧配置保留原始分辨率', () {
    expect(PlayerSettings.fromJson({}).tvRenderHeight, 0);
    final value = const PlayerSettings().copyWith(tvRenderHeight: 720);
    expect(PlayerSettings.fromJson(value.toJson()).tvRenderHeight, 720);
    expect(PlayerSettings.fromJson({'tvRenderHeight': -1}).tvRenderHeight, 0);
  });

  testWidgets('遥控上下跨越列宽不同的两排，避开禁用项', (tester) async {
    final a = FocusNode();
    final b = FocusNode();
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImmersiveRemoteScope(
            child: Column(
              children: [
                Row(
                  children: [
                    TextButton(
                      autofocus: true,
                      focusNode: a,
                      onPressed: () {},
                      child: const Text('上'),
                    ),
                  ],
                ),
                Row(
                  children: [
                    const TextButton(onPressed: null, child: Text('不可用')),
                    const SizedBox(width: 280),
                    TextButton(
                      focusNode: b,
                      onPressed: () {},
                      child: const Text('下'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(primaryFocus, a);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(primaryFocus, b);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(primaryFocus, a);
  }, skip: !kMisaTv);

  testWidgets('小屏电视按键选片名、拼音选字和提交', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(640, 360);
    addTearDown(tester.view.reset);
    String? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await showDialog<String>(
                  context: context,
                  builder: (_) => const TvPinyinKeyboard(titles: ['西游记']),
                );
              },
              child: const Text('键盘'),
            ),
          ),
        ),
      ),
    );
    Future<void> tap(String key) async {
      await tester.tap(find.text(key));
      await tester.pumpAndSettle();
    }

    await tap('键盘');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.text('  J'), findsOneWidget);
    await tap('清空');
    for (final c in 'XYJ'.split('')) {
      await tap(c);
    }
    await tap('西游记');
    expect(result, '西游记');
    await tap('键盘');
    await tap('S');
    await tap('A');
    await tap('N');
    await tap('三');
    await tap('2');
    await tap('退格');
    await tap('搜索');
    expect(result, '三');
  }, skip: !kMisaTv);
}
