import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/models/user_data.dart';
import 'package:kniephos/services/update/update_service.dart';
import 'package:kniephos/ui/widgets/update_gate.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('升级保留启动检查默认值，明确关闭后可持久化', () {
    final old = PlayerSettings.fromJson({});
    expect(old.checkUpdatesOnStartup, isTrue);
    final off = old.copyWith(checkUpdatesOnStartup: false);
    final restored = PlayerSettings.fromJson(off.toJson());
    expect(restored.copyWith(speed: 1.5).checkUpdatesOnStartup, isFalse);
    expect(
      restored.copyWith(checkUpdatesOnStartup: true).checkUpdatesOnStartup,
      true,
    );
  });

  for (final enabled in [false, true]) {
    testWidgets('启动检查开关 $enabled 控制实际请求，关闭后不弹迟到的结果', (tester) async {
      final pending = Completer<AppRelease?>();
      var calls = 0;
      Widget page(bool active) => MaterialApp(
        home: UpdateGate(
          enabled: active,
          check: () {
            calls++;
            return pending.future;
          },
          child: const Scaffold(body: Text('首页')),
        ),
      );
      await tester.pumpWidget(page(enabled));
      await tester.pump(const Duration(seconds: 4));
      expect(calls, enabled ? 1 : 0);
      await tester.pumpWidget(page(false));
      pending.complete(
        const AppRelease(
          version: '9.9.9',
          tag: 'v9.9.9',
          notes: '测试更新',
          htmlUrl: 'https://example.org',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('测试更新'), findsNothing);
    });
  }
}
