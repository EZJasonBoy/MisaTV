import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../core/app_variant.dart';
import '../../services/tv_assist_host/tv_assist_navigation_intent.dart';
import 'tv_vertical_focus.dart';

/// 根 Navigator 新开的详情页、弹窗不在首页的 Actions 树中。
/// 手机按键仅沿当前页面的焦点链传递，复用实体遥控器的处理逻辑。
class ImmersiveRemoteScope extends StatelessWidget {
  const ImmersiveRemoteScope({
    super.key,
    required this.child,
    this.onKeyEvent,
    this.onBack,
  });

  final Widget child;
  final FocusOnKeyEventCallback? onKeyEvent;
  final bool Function()? onBack;

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: (root, event) {
      final result = onKeyEvent?.call(root, event) ?? KeyEventResult.ignored;
      if (!kMisaTv || result != KeyEventResult.ignored || event is KeyUpEvent) {
        return result;
      }
      final key = event.logicalKey;
      if (key != LogicalKeyboardKey.arrowDown &&
          key != LogicalKeyboardKey.arrowUp) {
        return result;
      }
      return moveTvRow(root, down: key == LogicalKeyboardKey.arrowDown)
          ? KeyEventResult.handled
          : result;
    },
    child: Builder(
      builder: (context) {
        final root = Focus.of(context, createDependency: false);
        return Actions(
          actions: {
            TvAssistNavigationIntent: CallbackAction<TvAssistNavigationIntent>(
              onInvoke: (intent) {
                final event = intent.keyEvent;
                final focus = primaryFocus;
                if (focus == null ||
                    !root.hasFocus ||
                    ModalRoute.isCurrentOf(context) != true) {
                  return false;
                }
                if (event == null) return onBack?.call() ?? false;
                for (final node in [focus, ...focus.ancestors]) {
                  final result = node.onKeyEvent?.call(node, event);
                  if (result != null && result != KeyEventResult.ignored) {
                    return true;
                  }
                  if (node == root) break;
                }
                // 标准按钮与默认方向遍历仍交给手机协助宿主。
                return false;
              },
            ),
          },
          child: child,
        );
      },
    ),
  );
}
