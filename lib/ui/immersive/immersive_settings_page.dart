import 'package:flutter/material.dart';

import '../../app.dart';
import '../../state/app_state.dart';
import 'immersive_metrics.dart';
import 'immersive_settings_widgets.dart';
import 'immersive_tokens.dart';
import 'immersive_widgets.dart';
import 'settings/group_about.dart';
import 'settings/group_appearance.dart';
import 'settings/group_content.dart';
import 'settings/group_data.dart';
import 'settings/group_picture.dart';
import 'settings/group_playback.dart';
import 'settings/group_subtitle.dart';

/// 大屏 / TV 版设置页。
///
/// 桌面设置页（[SettingsPage]）是横向分页 + 可折叠卡片 + 下拉框那套鼠标语言，
/// 遥控器上几乎没法用。这里换成「顶部分类胶囊 + 单列大条目」：每个条目都能聚焦，
/// OK 键激活，值的选择走可聚焦的列表弹窗或左右键步进。
///
/// 分类内容按 [TvGroup] 声明，见 `settings/` 目录；本页只负责导航与渲染。
class ImmersiveSettingsPage extends StatefulWidget {
  const ImmersiveSettingsPage({super.key});

  @override
  State<ImmersiveSettingsPage> createState() => _ImmersiveSettingsPageState();
}

class _ImmersiveSettingsPageState extends State<ImmersiveSettingsPage> {
  int _group = 0;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final theme = Theme.of(context);
    final m = ImmersiveMetrics.of(context);
    // 监听 AppState：条目里的 read() 每次 build 现算，外层刷新即可同步，
    // 不需要每个条目自己 setState。
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final groups = _groups(app);
        final group = groups[_group.clamp(0, groups.length - 1)];
        return Padding(
          padding: EdgeInsets.fromLTRB(m.gutter, m.contentTop, m.gutter, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '设置',
                style: theme.textTheme.displaySmall?.copyWith(
                  fontWeight: FontWeight.w900,
                  letterSpacing: -1,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '所有数据都只存在这台设备上',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: Colors.white.withValues(alpha: 0.48),
                ),
              ),
              const SizedBox(height: 18),
              // 分类胶囊：遥控器左右键在胶囊间移动，确定键切换分类。
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  for (var i = 0; i < groups.length; i++)
                    _CategoryPill(
                      group: groups[i],
                      selected: i == _group,
                      onTap: () => setState(() => _group = i),
                    ),
                ],
              ),
              const SizedBox(height: 18),
              Expanded(
                child: ListView.separated(
                  padding: const EdgeInsets.only(bottom: 24),
                  itemCount: group.items.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 10),
                  itemBuilder: (context, index) =>
                      TvItemRow(item: group.items[index]),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  List<TvGroup> _groups(AppState app) => [
    ...contentGroups(app),
    appearanceGroup(app),
    interfaceGroup(app),
    playbackGroup(app),
    bufferGroup(app),
    pictureNetworkGroup(app),
    subtitleDanmakuGroup(app),
    driveGroup(app),
    dataGroup(app),
    runtimeGroup(app),
    aboutGroup(app),
  ];
}

/// 分类胶囊：与追片页的分页胶囊同一套视觉，聚焦时描边 + 高亮。
class _CategoryPill extends StatelessWidget {
  const _CategoryPill({
    required this.group,
    required this.selected,
    required this.onTap,
  });

  final TvGroup group;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ImmersiveFocusable(
      onTap: onTap,
      builder: (context, active) => AnimatedContainer(
        duration: ImmersiveTokens.focusDuration,
        curve: ImmersiveTokens.focusCurve,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
        decoration: BoxDecoration(
          color: selected
              ? theme.colorScheme.primary.withValues(alpha: 0.18)
              : (active ? Colors.white.withValues(alpha: 0.10) : null),
          borderRadius: BorderRadius.circular(ImmersiveTokens.radiusButton),
          border: Border.all(
            color: active
                ? ImmersiveTokens.focusRing(theme.colorScheme.primary)
                : Colors.transparent,
            width: active ? ImmersiveTokens.ringWidth : 1,
          ),
          boxShadow: active
              ? ImmersiveTokens.focusShadow(theme.colorScheme.primary)
              : const <BoxShadow>[],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              group.icon,
              size: 20,
              color: selected
                  ? theme.colorScheme.primary
                  : Colors.white.withValues(alpha: active ? 0.96 : 0.58),
            ),
            const SizedBox(width: 9),
            Text(
              group.title,
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                color: selected
                    ? theme.colorScheme.primary
                    : Colors.white.withValues(alpha: active ? 0.96 : 0.62),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
