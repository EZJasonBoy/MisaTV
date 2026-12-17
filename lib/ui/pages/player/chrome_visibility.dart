import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// Windows 上淡出时保留无障碍节点，避免每次点击都移除再重建整组控件。
/// 隐藏状态仍需告知读屏器，并禁止透明控件接收指针事件。
class PlayerChromeVisibility extends StatelessWidget {
  const PlayerChromeVisibility({
    super.key,
    required this.visible,
    required this.child,
  });

  final bool visible;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final windows = !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
    final controls = IgnorePointer(ignoring: !visible, child: child);
    return AnimatedOpacity(
      opacity: visible ? 1 : 0,
      duration: const Duration(milliseconds: 220),
      alwaysIncludeSemantics: windows,
      child: windows
          ? Semantics(container: true, hidden: !visible, child: controls)
          : controls,
    );
  }
}
