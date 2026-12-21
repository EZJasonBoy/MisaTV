import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../models/tv_assist_contract.dart';

/// 只向当前焦点所在页面派发手机导航，不经过系统键盘或全局快捷键。
class TvAssistNavigationIntent extends Intent {
  const TvAssistNavigationIntent._(this._key);

  static const back = TvAssistNavigationIntent._(null);
  static const confirm = TvAssistNavigationIntent._((
    LogicalKeyboardKey.enter,
    PhysicalKeyboardKey.enter,
  ));

  factory TvAssistNavigationIntent.direction(TvAssistDirection direction) =>
      TvAssistNavigationIntent._(switch (direction) {
        TvAssistDirection.left => (
          LogicalKeyboardKey.arrowLeft,
          PhysicalKeyboardKey.arrowLeft,
        ),
        TvAssistDirection.right => (
          LogicalKeyboardKey.arrowRight,
          PhysicalKeyboardKey.arrowRight,
        ),
        TvAssistDirection.up => (
          LogicalKeyboardKey.arrowUp,
          PhysicalKeyboardKey.arrowUp,
        ),
        TvAssistDirection.down => (
          LogicalKeyboardKey.arrowDown,
          PhysicalKeyboardKey.arrowDown,
        ),
      });

  final (LogicalKeyboardKey, PhysicalKeyboardKey)? _key;

  /// 返回是页面级操作，不模拟 Esc，以免触发退出应用。
  KeyDownEvent? get keyEvent {
    final key = _key;
    if (key == null) return null;
    return KeyDownEvent(
      logicalKey: key.$1,
      physicalKey: key.$2,
      timeStamp: Duration.zero,
    );
  }

  bool dispatch() {
    final context = primaryFocus?.context;
    return context != null &&
        context.mounted &&
        Actions.maybeInvoke(context, this) == true;
  }
}
