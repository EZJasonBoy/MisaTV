import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/ui/widgets/danmaku_overlay.dart';

class _ObservedLine extends DanmakuLine {
  _ObservedLine(this.measured, int second, {super.type = 'scroll'})
    : super(time: second.toDouble(), text: second.toString());

  final List<String> measured;

  @override
  String get color {
    measured.add(text);
    return super.color;
  }
}

void main() {
  testWidgets('两万条乱序弹幕只排版当前窗口，缩放、快进和回退后仍能命中', (tester) async {
    final measured = <String>[];
    final items = List.generate(
      20000,
      (i) => _ObservedLine(measured, 19999 - i),
    );
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Future<void> show(int second, {bool enabled = true}) async {
      measured.clear();
      await tester.pumpWidget(
        DanmakuOverlay(
          items: items,
          playing: false,
          enabled: enabled,
          position: Duration(seconds: second),
        ),
      );
      expect(tester.takeException(), isNull);
      if (!enabled) {
        expect(measured, isEmpty);
        return;
      }
      expect(measured, contains(second.toString()));
      expect(measured.length, lessThan(80));
    }

    await tester.binding.setSurfaceSize(const Size(960, 540));
    await show(10000);
    await show(10001);
    expect(measured, ['10001']);
    await tester.binding.setSurfaceSize(const Size(1920, 1080));
    await show(10001);
    await show(15000);
    await show(10);
    await show(10, enabled: false);
    await show(10);
  });

  testWidgets('同一时刻大量固定弹幕只测量有空轨的条目', (tester) async {
    final measured = <String>[];
    await tester.pumpWidget(
      DanmakuOverlay(
        items: List.generate(
          1000,
          (_) => _ObservedLine(measured, 5, type: 'top'),
        ),
        playing: false,
        position: const Duration(seconds: 5),
      ),
    );
    expect(measured.length, 3);
  });
}
