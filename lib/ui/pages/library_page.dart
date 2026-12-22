import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app.dart';
import '../../core/theme/app_theme.dart';
import '../widgets/library_tabs.dart';
import 'favorites_page.dart';
import 'follow_center_page.dart';
import 'history_page.dart';
import 'media_library_page.dart';
import 'viewing_stats_host_page.dart';

/// 追片：把原本分开的「历史」与「收藏」合并成一个底部导航页。
///
/// 两者本来就是同一件事的两面 —— 历史是「看过的」，收藏是「想看的」；
/// 拆成两个 Tab 时用户要在底部横条上二选一，合并后同一屏内一键切换。
///
/// 用 [IndexedStack] 而不是按需构建：两个分页都要读 AppState 的列表，
/// 切换时保留各自的滚动位置与搜索框内容，来回点不会重置状态。
class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  LibraryTab _tab = LibraryTab.history;

  void _select(LibraryTab tab) {
    if (_tab == tab) return;
    setState(() => _tab = tab);
    // 只在真正打开「收藏」时静默检查更新：进入追片页就查会在后台占着
    // 源站 / 详情请求，用户马上点历史时会被拖慢。
    if (tab == LibraryTab.favorites) {
      unawaited(AppScope.of(context).checkFavoriteUpdates());
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final theme = Theme.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final narrow =
            constraints.maxWidth < 720 ||
            constraints.maxWidth < MediaQuery.textScalerOf(context).scale(590);
        final gutter = AppTheme.pageGutter(constraints.maxWidth);
        final counts = {
          LibraryTab.history: app.history.where(app.familyAllowsHistory).length,
          LibraryTab.favorites: app.favorites
              .where(app.familyAllowsFavorite)
              .length,
        };
        Widget section(LibraryTab tab) {
          final selected = _tab == tab;
          final count = counts[tab] ?? 0;
          return Semantics(
            selected: selected,
            button: true,
            child: InkWell(
              onTap: () => _select(tab),
              child: Container(
                constraints: const BoxConstraints(minHeight: 48),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: selected
                          ? theme.colorScheme.primary
                          : Colors.transparent,
                      width: 2,
                    ),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      tab.label,
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontSize: narrow ? 21 : 24,
                        color: selected
                            ? theme.colorScheme.onSurface
                            : theme.colorScheme.onSurfaceVariant,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                      ),
                    ),
                    if (count > 0) ...[
                      const SizedBox(width: 6),
                      Text(
                        '$count',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        }

        Widget action(
          String id,
          IconData icon,
          String label,
          VoidCallback tap,
        ) {
          final key = Key(id);
          if (narrow) {
            return IconButton(
              key: key,
              tooltip: label,
              onPressed: tap,
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              icon: Icon(icon, size: 22),
            );
          }
          return TextButton.icon(
            key: key,
            style: TextButton.styleFrom(
              foregroundColor: theme.colorScheme.onSurfaceVariant,
            ),
            onPressed: tap,
            icon: Icon(icon, size: 18),
            label: Text(label),
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(gutter, narrow ? 8 : 20, gutter, 8),
              child: Row(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          section(LibraryTab.history),
                          const SizedBox(width: 24),
                          section(LibraryTab.favorites),
                        ],
                      ),
                    ),
                  ),
                  action(
                    'library-open-media',
                    Icons.video_library_outlined,
                    '本地媒体库',
                    () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            const MediaLibraryPage(initialLocal: true),
                      ),
                    ),
                  ),
                  action(
                    'library-open-viewing-stats',
                    Icons.insights_rounded,
                    '年度报告',
                    () => openViewingStatsPage(context),
                  ),
                  action(
                    'library-open-follow',
                    Icons.playlist_play_rounded,
                    '追剧中心',
                    () => openFollowCenterPage(context),
                  ),
                ],
              ),
            ),
            Expanded(
              child: IndexedStack(
                key: ValueKey((
                  app.activeMemberKey,
                  app.activeProfileId,
                  app.familyRestrictedActive,
                )),
                index: _tab == LibraryTab.history ? 0 : 1,
                children: const [
                  HistoryPage(embedded: true),
                  FavoritesPage(embedded: true),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}
