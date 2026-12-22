import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_theme.dart';
import 'hover_marquee_text.dart';
import 'poster_image.dart';
import 'secondary_long_press.dart';

/// 普通版追片页共用的紧凑布局。TV 的沉浸页独立渲染。
bool get useCompactLibrary =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.android);

class LibraryEntryGrid extends StatelessWidget {
  const LibraryEntryGrid({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
  });

  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  @override
  Widget build(BuildContext context) => SliverLayoutBuilder(
    builder: (context, layout) {
      final scaler = MediaQuery.textScalerOf(context);
      const gap = 14.0;
      final minWidth = 320 + math.max(0.0, scaler.scale(14) - 14) * 10;
      final columns = ((layout.crossAxisExtent + gap) / (minWidth + gap))
          .floor()
          .clamp(1, 6);
      // 卡片只随文字放大，宽窗口增加列数，封面不跟着拉伸。
      final textHeight =
          math.max(40.0, scaler.scale(16) * 1.35) +
          (scaler.scale(13) + scaler.scale(12)) * 1.35 +
          19;
      return SliverGrid.builder(
        itemCount: itemCount,
        itemBuilder: itemBuilder,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          crossAxisSpacing: gap,
          mainAxisSpacing: gap,
          mainAxisExtent: math.max(102.0, textHeight) + 20,
        ),
      );
    },
  );
}

class LibraryEntryCard extends StatelessWidget {
  const LibraryEntryCard({
    super.key,
    required this.title,
    required this.poster,
    required this.subtitle,
    required this.status,
    required this.action,
    required this.onTap,
    required this.onSecondaryLongPress,
    this.onLongPress,
    this.progress,
    this.hasUpdate = false,
  });

  final String title;
  final PosterImage poster;
  final String subtitle;
  final String status;
  final Widget action;
  final VoidCallback onTap;
  final VoidCallback onSecondaryLongPress;
  final VoidCallback? onLongPress;
  final double? progress;
  final bool hasUpdate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final accent = AppTheme.accentForeground(colors);
    final meta = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
      fontSize: 12,
      height: 1.35,
    );
    return SecondaryLongPressDetector(
      onTap: onLongPress,
      onLongPress: onSecondaryLongPress,
      child: Material(
        color: colors.surfaceContainer,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Row(
              children: [
                SizedBox(
                  width: 68,
                  height: 102,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(7),
                    child: poster,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: HoverMarqueeText(
                              title,
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontSize: 16,
                                height: 1.35,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          IconButtonTheme(
                            data: IconButtonThemeData(
                              style: IconButton.styleFrom(
                                foregroundColor: colors.onSurfaceVariant,
                                minimumSize: const Size.square(40),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                            ),
                            child: action,
                          ),
                        ],
                      ),
                      if (subtitle.isNotEmpty)
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: meta?.copyWith(fontSize: 13),
                        ),
                      if (status.isNotEmpty) ...[
                        const SizedBox(height: 5),
                        Row(
                          children: [
                            if (progress != null) ...[
                              Icon(
                                Icons.play_circle_fill_rounded,
                                size: 16,
                                color: accent,
                              ),
                              const SizedBox(width: 5),
                            ],
                            Expanded(
                              child: Text(
                                status,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: hasUpdate
                                    ? meta?.copyWith(color: accent)
                                    : meta,
                              ),
                            ),
                          ],
                        ),
                      ],
                      if ((progress ?? 0) > 0) ...[
                        const SizedBox(height: 8),
                        LinearProgressIndicator(
                          value: progress,
                          color: accent,
                          backgroundColor: colors.onSurface.withValues(
                            alpha: .12,
                          ),
                          borderRadius: BorderRadius.circular(2),
                          minHeight: 3,
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
