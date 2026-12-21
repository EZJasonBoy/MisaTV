import 'package:material_ui/material_ui.dart';

import 'immersive_metrics.dart';
import 'immersive_tokens.dart';
import 'immersive_widgets.dart';

/// 沉浸观影 / TV 版的左侧导航栏。
///
/// 大屏上把导航从顶部挪到左侧：内容区拿到整幅高度，Hero 与货架不再被顶栏压住，
/// 导航也更像客厅观影软件。窄屏 / 矮屏仍由 `ImmersiveShell` 回落到顶部紧凑栏。
///
/// 交互约定（遥控器与鼠标一致）：
///   · 上 / 下键在导航项之间移动（几何遍历，天然正确）；
///   · 左键收起导航栏；
///   · 右键展开并把焦点交给内容区（返回 ignored，交给焦点遍历）；
///   · 焦点进入导航栏或鼠标悬停时展开，离开后收起成图标栏。
///
/// 收起态始终保留：导航不会像旧顶栏那样整个滑出屏幕，焦点也就不会落到
/// 看不见的地方。
class ImmersiveRail extends StatelessWidget {
  const ImmersiveRail({
    super.key,
    required this.items,
    required this.index,
    required this.time,
    required this.metrics,
    required this.tabNodes,
    required this.expanded,
    required this.onSelect,
    required this.onExpandedChanged,
    required this.onExit,
    this.exitFocusNode,
    this.tvMode = false,
  });

  final List<({IconData icon, String label})> items;
  final int index;
  final String time;
  final ImmersiveMetrics metrics;
  final List<FocusNode> tabNodes;
  final bool expanded;
  final ValueChanged<int> onSelect;
  final ValueChanged<bool> onExpandedChanged;
  final VoidCallback onExit;
  final FocusNode? exitFocusNode;
  final bool tvMode;

  /// 宽度达到这个值才显示文字。
  ///
  /// 内容形态按**当前动画宽度**判断而不是按 [expanded]：宽度还在过渡时提前
  /// 摆出展开态内容会横向溢出。
  static const double _wideThreshold = 160;

  @override
  Widget build(BuildContext context) {
    final width = metrics.railWidth(expanded);
    return AnimatedContainer(
      key: const Key('immersive-rail'),
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      width: width + metrics.railSafeLeft,
      decoration: const BoxDecoration(
        color: ImmersiveTokens.canvas,
        border: Border(right: BorderSide(color: ImmersiveTokens.stroke)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide =
              constraints.maxWidth - metrics.railSafeLeft >= _wideThreshold;
          final tight = constraints.maxHeight - metrics.topPadding < 610;
          return Padding(
            padding: EdgeInsets.only(
              left: metrics.railSafeLeft + (wide ? 16 : 12),
              right: 12,
              top: metrics.topPadding + (tight ? 12 : 24),
              bottom: tight ? 12 : 24,
            ),
            child: Column(
              crossAxisAlignment: wide
                  ? CrossAxisAlignment.stretch
                  : CrossAxisAlignment.center,
              children: [
                _Brand(expanded: wide, tvMode: tvMode),
                SizedBox(height: tight ? 12 : 32),
                Expanded(
                  child: SingleChildScrollView(
                    child: Column(
                      children: [
                        for (var i = 0; i < items.length; i++) ...[
                          if (i == 4)
                            Divider(
                              height: tight ? 12 : 28,
                              color: ImmersiveTokens.stroke,
                            ),
                          _RailItem(
                            tight: tight,
                            item: items[i],
                            selected: i == index,
                            expanded: wide,
                            focusNode: tabNodes[i],
                            onTap: () => onSelect(i),
                            onHorizontalStep: (direction) {
                              if (direction < 0) {
                                if (!expanded) return false;
                                onExpandedChanged(false);
                                return true;
                              }
                              if (!expanded) onExpandedChanged(true);
                              // 返回 false：让焦点遍历把焦点带进右侧内容区。
                              return false;
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                _Clock(time: time, expanded: wide),
                if (!tvMode) ...[
                  const SizedBox(height: 12),
                  IconButton(
                    focusNode: exitFocusNode,
                    tooltip: '退出沉浸观影',
                    onPressed: onExit,
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.white.withValues(alpha: 0.08),
                      minimumSize: const Size(40, 40),
                    ),
                    icon: Icon(
                      Icons.fullscreen_exit_rounded,
                      color: Colors.white.withValues(alpha: 0.86),
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

class _Brand extends StatelessWidget {
  const _Brand({required this.expanded, required this.tvMode});

  final bool expanded;
  final bool tvMode;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final logo = Container(
      width: 38,
      height: 38,
      decoration: BoxDecoration(
        color: theme.colorScheme.primary,
        borderRadius: BorderRadius.circular(ImmersiveTokens.radiusButton),
      ),
      child: Icon(
        Icons.play_arrow_rounded,
        color: theme.colorScheme.onPrimary,
        size: 25,
      ),
    );

    if (!expanded) return Center(child: logo);

    return Row(
      children: [
        logo,
        const SizedBox(width: 11),
        Expanded(
          child: Text(
            'MisaTV',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w900,
              letterSpacing: -0.6,
            ),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withValues(alpha: 0.16),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: theme.colorScheme.primary.withValues(alpha: 0.24),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            child: Text(
              tvMode ? 'TV' : '沉浸观影',
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.w800,
                letterSpacing: 1,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _RailItem extends StatelessWidget {
  const _RailItem({
    required this.item,
    required this.tight,
    required this.selected,
    required this.expanded,
    required this.focusNode,
    required this.onTap,
    required this.onHorizontalStep,
  });

  final ({IconData icon, String label}) item;
  final bool tight;
  final bool selected;
  final bool expanded;
  final FocusNode focusNode;
  final VoidCallback onTap;
  final bool Function(int direction) onHorizontalStep;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    return ImmersiveFocusable(
      focusNode: focusNode,
      onTap: onTap,
      onHorizontalStep: onHorizontalStep,
      builder: (context, active) {
        final color = active
            ? theme.colorScheme.onPrimary
            : (selected ? accent : Colors.white70);
        return AnimatedScale(
          scale: active ? ImmersiveTokens.scaleButton : 1,
          duration: ImmersiveTokens.focusDuration,
          curve: ImmersiveTokens.focusCurve,
          child: Container(
            margin: EdgeInsets.symmetric(
              vertical: tight ? 2 : 4,
              horizontal: 2,
            ),
            padding: EdgeInsets.symmetric(
              horizontal: expanded ? 14 : 0,
              vertical: tight ? 8 : 12,
            ),
            decoration: BoxDecoration(
              color: active
                  ? accent
                  : (selected ? accent.withValues(alpha: 0.14) : null),
              borderRadius: BorderRadius.circular(ImmersiveTokens.radiusButton),
            ),
            child: expanded
                ? Row(
                    children: [
                      Icon(item.icon, size: 22, color: color),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          item.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontSize: ImmersiveTokens.fontBody,
                            color: color,
                            fontWeight: selected
                                ? FontWeight.w800
                                : FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  )
                : Center(
                    child: Icon(
                      item.icon,
                      semanticLabel: item.label,
                      size: 24,
                      color: color,
                    ),
                  ),
          ),
        );
      },
    );
  }
}

class _Clock extends StatelessWidget {
  const _Clock({required this.time, required this.expanded});

  final String time;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: expanded ? Alignment.centerLeft : Alignment.center,
      child: Text(
        time,
        textAlign: expanded ? TextAlign.left : TextAlign.center,
        style: theme.textTheme.titleMedium?.copyWith(
          color: Colors.white.withValues(alpha: 0.56),
          fontWeight: FontWeight.w600,
          letterSpacing: 1.4,
        ),
      ),
    );
  }
}
