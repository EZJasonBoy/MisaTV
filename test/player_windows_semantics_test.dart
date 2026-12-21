@TestOn('windows')
library;

import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/ui/pages/player/chrome_visibility.dart';
import 'package:material_ui/material_ui.dart';

// Windows 的无障碍桥要求增量更新中的节点能从根沿遍历树到达。
// 只在本测试的绑定中观察框架发出的节点，不依赖机器是否打开读屏软件。
class _Binding extends AutomatedTestWidgetsFlutterBinding {
  final children = <int, List<int>>{};
  final orphans = <int>{};
  final missingChildren = <int>{};
  int updates = 0;

  @override
  ui.SemanticsUpdateBuilder createSemanticsUpdateBuilder() => _Batch(this);
}

class _Batch implements ui.SemanticsUpdateBuilder {
  _Batch(this.binding);
  final _Binding binding;
  final dirty = <int>{};

  @override
  dynamic noSuchMethod(Invocation call) {
    // 不依赖 Flutter 各版 updateNode 的可选属性签名。
    if (call.memberName == #updateNode) {
      final id = call.namedArguments[#id] as int;
      dirty.add(id);
      binding.children[id] =
          call.namedArguments[#childrenInTraversalOrder] as List<int>;
      return null;
    }
    if (call.memberName == #updateCustomAction) return null;
    return super.noSuchMethod(call);
  }

  @override
  ui.SemanticsUpdate build() {
    final tree = binding.children;
    final seen = <int>{};
    void visit(int id) {
      if (!seen.add(id)) return;
      final children = tree[id];
      if (children == null) {
        // 父节点仍引用已被移除的子节点时，Windows 命中测试会找不到它。
        binding.missingChildren.add(id);
        return;
      }
      for (final child in children) {
        visit(child);
      }
    }

    if (tree.isNotEmpty) visit(0);
    binding.orphans.addAll(dirty.difference(seen));
    tree.removeWhere((id, _) => !seen.contains(id));
    binding.updates += dirty.length;
    return ui.SemanticsUpdateBuilder().build();
  }
}

void main() {
  final binding = _Binding();
  testWidgets('Windows 从详情页打开进度条，显隐、拖动再返回，不发送孤立语义节点', (tester) async {
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        home: const Scaffold(body: Text('详情')),
      ),
    );
    await tester.pumpAndSettle();
    final before = binding.updates;
    final visible = ValueNotifier(true);
    addTearDown(visible.dispose);
    double progress = 0.3;
    nav.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: visible,
            builder: (_, show, child) =>
                PlayerChromeVisibility(visible: show, child: child!),
            child: StatefulBuilder(
              builder: (_, change) => Slider(
                value: progress,
                onChanged: (v) => change(() => progress = v),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final show in [false, true]) {
      visible.value = show;
      await tester.pumpAndSettle();
    }
    await tester.drag(find.byType(Slider), const Offset(90, 0));
    await tester.pumpAndSettle();
    expect(progress, greaterThan(0.3));
    nav.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.text('详情'), findsOneWidget);
    expect(binding.updates, greaterThan(before));
    expect(binding.orphans, isEmpty);
    expect(binding.missingChildren, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
