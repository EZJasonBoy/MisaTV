import 'package:flutter/material.dart';

import '../../app.dart';
import '../widgets/content_filter_panel.dart';
import '../widgets/glass.dart';

/// 功能页：集中放置「一次设置、长期生效」的功能开关。
///
/// 之所以从设置页里独立出一个顶部导航页：设置页收纳的是「配置」（订阅、外观、
/// 网盘、快捷键…），而内容过滤这类功能是**日常会用到、状态需要一眼看到**的，
/// 埋在设置第三层折叠里既不好找也不好确认是否生效。
///
/// 目前只有内容过滤一项，后续同类功能（实施清单里的「功能」）都放这里。
class FeaturesPage extends StatelessWidget {
  const FeaturesPage({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final theme = Theme.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final narrow = constraints.maxWidth < 760;
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1000),
            child: ListView(
              padding: EdgeInsets.fromLTRB(
                narrow ? 18 : 28,
                8,
                narrow ? 18 : 28,
                120,
              ),
              children: [
                Text(
                  '功能',
                  style: theme.textTheme.headlineSmall?.copyWith(fontSize: 26),
                ),
                const SizedBox(height: 3),
                Text(
                  '这里的功能一次设置、长期生效，状态一眼可见',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                  ),
                ),
                const SizedBox(height: 18),
                _FeatureCard(
                  title: '内容过滤',
                  icon: Icons.shield_outlined,
                  trailing: Text(
                    app.contentFilter.enabled ? '已开启' : '已关闭',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: app.contentFilter.enabled
                          ? theme.colorScheme.primary
                          : theme.colorScheme.onSurface.withValues(alpha: 0.6),
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  child: ContentFilterSection(app: app),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 功能区卡片：与设置页的 _SettingsCard 同一套玻璃拟态，但属于本页私有，
/// 不复用设置页的私有 part（那会把整棵设置页拖进功能页的编译单元）。
class _FeatureCard extends StatelessWidget {
  const _FeatureCard({
    required this.title,
    required this.icon,
    required this.child,
    this.trailing,
  });

  final String title;
  final IconData icon;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return GlassPanel(
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 14),
      borderRadius: 24,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(0, 10, 0, 6),
            child: Row(
              children: [
                Icon(icon, size: 20, color: theme.colorScheme.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    title,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                ?trailing,
              ],
            ),
          ),
          const Divider(height: 12),
          child,
        ],
      ),
    );
  }
}
