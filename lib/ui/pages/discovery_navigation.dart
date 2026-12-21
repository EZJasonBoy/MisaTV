import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// 点击侧栏后键盘焦点仍在外壳，快捷键需要覆盖当前页面而非仅限输入框。
/// 同一时间只监听可见且位于栈顶的页面，防止后台页拦截播放器或弹窗。
class DiscoveryNavigation extends StatefulWidget {
  const DiscoveryNavigation({
    super.key,
    required this.child,
    required this.canGoBack,
    required this.onBack,
    required this.onFind,
  });

  final Widget child;
  final bool canGoBack;
  final VoidCallback onBack;
  final VoidCallback? onFind;

  @override
  State<DiscoveryNavigation> createState() => _DiscoveryNavigationState();
}

class _DiscoveryNavigationState extends State<DiscoveryNavigation> {
  bool _active = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active =
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.isCurrentOf(context) ?? true);
    if (active == _active) return;
    _active = active;
    if (active) {
      FocusManager.instance.addEarlyKeyEventHandler(_onKey);
    } else {
      FocusManager.instance.removeEarlyKeyEventHandler(_onKey);
    }
  }

  @override
  void dispose() {
    if (_active) FocusManager.instance.removeEarlyKeyEventHandler(_onKey);
    super.dispose();
  }

  KeyEventResult _onKey(KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    if (keys.isAltPressed || keys.isMetaPressed || keys.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyF &&
        keys.isControlPressed &&
        widget.onFind != null) {
      widget.onFind!();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape &&
        !keys.isControlPressed &&
        widget.canGoBack) {
      widget.onBack();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final intercept = _active && widget.canGoBack;
    return PopScope(
      canPop: !intercept,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && intercept) widget.onBack();
      },
      child: widget.child,
    );
  }
}
