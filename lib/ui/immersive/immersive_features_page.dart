import 'package:flutter/material.dart';

import '../../app.dart';
import 'immersive_metrics.dart';
import 'immersive_settings_widgets.dart';
import 'settings/group_features.dart';

/// 大屏 / TV 版功能页。
///
/// 桌面版 `FeaturesPage` 用玻璃卡片 + `SwitchListTile` / `ListTile`，大屏上字小、
/// 说明文字一整段挤在一起。这里换成与设置页同一套 [TvItem]：一屏一条大条目，
/// OK 激活，遥控器方向键上下走。
class ImmersiveFeaturesPage extends StatelessWidget {
  const ImmersiveFeaturesPage({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final theme = Theme.of(context);
    final m = ImmersiveMetrics.of(context);
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) => Padding(
        padding: EdgeInsets.fromLTRB(m.gutter, m.contentTop, m.gutter, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '功能',
              style: theme.textTheme.displaySmall?.copyWith(
                fontWeight: FontWeight.w900,
                letterSpacing: -1,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '这里的功能一次设置、长期生效，状态一眼可见',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: Colors.white.withValues(alpha: 0.48),
              ),
            ),
            const SizedBox(height: 18),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.only(bottom: 24),
                children: [
                  for (final group in featuresGroups(app))
                    TvGroupCard(group: group),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
