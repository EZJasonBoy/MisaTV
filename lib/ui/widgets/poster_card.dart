import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_theme.dart';
import '../../models/vod.dart';
import 'hover_marquee_text.dart';
import 'poster_image.dart';
import 'secondary_long_press.dart';

/// 封面和骨架共用相同的列宽与标题区，窗口缩放时图片保持 2:3。
class PosterGridLayout {
  PosterGridLayout(BuildContext context, double width, {int columns = 0})
    : padding = AppTheme.pageGutter(width) {
    final available = math.max(1.0, width - 2 * padding);
    final count = columns >= 2
        ? columns
        : width < 310
        ? 2
        : math.max(3, ((available + 16) / 204).ceil());
    final gap = math.min(width < 600 ? 12.0 : 16.0, available / count / 5);
    final cardWidth = (available - (count - 1) * gap) / count;
    final scaler = MediaQuery.textScalerOf(context);
    captionHeight = math.max(
      38.0,
      12 + (scaler.scale(14) + scaler.scale(12)) * 1.35,
    );
    delegate = SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: count,
      mainAxisExtent: cardWidth * 1.5 + captionHeight,
      crossAxisSpacing: gap,
      mainAxisSpacing: width < 600 ? 16 : 24,
    );
  }

  final double padding;
  late final double captionHeight;
  late final SliverGridDelegateWithFixedCrossAxisCount delegate;

  Widget skeleton(BuildContext context) {
    final color = Theme.of(context).colorScheme.surfaceContainerHighest
        .withValues(alpha: 0.6);
    return SliverGrid(
      gridDelegate: delegate,
      delegate: SliverChildBuilderDelegate(
        (_, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: _posterRadius,
                ),
                child: const SizedBox.expand(),
              ),
            ),
            SizedBox(
              height: captionHeight,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: 10),
                  FractionallySizedBox(
                    widthFactor: 0.72,
                    child: Container(height: 12, color: color),
                  ),
                  const SizedBox(height: 8),
                  FractionallySizedBox(
                    widthFactor: 0.46,
                    child: Container(height: 8, color: color),
                  ),
                ],
              ),
            ),
          ],
        ),
        childCount: delegate.crossAxisCount * 2,
      ),
    );
  }
}

const _posterRadius = BorderRadius.all(Radius.circular(10));

class PosterCard extends StatefulWidget {
  const PosterCard({
    super.key,
    required this.item,
    required this.onTap,
    this.onLongPress,
    this.onSecondaryLongPress,
    this.onShowSources,
    this.showSource = false,
    this.heroTag,
    this.badge = '',
    this.captionHeight,
  });

  final VodItem item;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  /// 鼠标右键按住一段时间（默认 600ms）触发；用于全源聚合搜索。
  final VoidCallback? onSecondaryLongPress;

  /// 点「另有 N 个源」时展开同名跨源候选；null = 只显示文字。
  final VoidCallback? onShowSources;
  final bool showSource;
  final String? heroTag;

  /// 右上角提醒徽标（如收藏有更新）；空 = 不显示。
  final String badge;

  /// 首页与搜索页统一保留两行标题区，其他紧凑列表仍使用单行标题。
  final double? captionHeight;

  @override
  State<PosterCard> createState() => _PosterCardState();
}

class _PosterCardState extends State<PosterCard> {
  // 悬停和键盘焦点只改外框、遮罩与标题。慢图仍复用同一个图片子树。
  final _active = ValueNotifier<bool>(false);
  bool _hover = false;
  bool _focus = false;

  @override
  void dispose() {
    _active.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final item = widget.item;
    final accent = AppTheme.accentForeground(theme.colorScheme);
    final subtitle = [
      if (item.year.isNotEmpty) item.year,
      if (widget.showSource && item.sourceName.isNotEmpty)
        item.sourceName
      else ...[
        if (item.type.isNotEmpty) item.type,
        if (item.area.isNotEmpty) item.area,
      ],
    ].join(' · ');
    final compact = widget.captionHeight == null;
    final poster = Stack(
      fit: StackFit.expand,
      children: [
        PosterImage(
          name: item.name,
          year: item.year,
          sources: [(item.cleanPic, item.picHeaders)],
          placeholder: _Placeholder(folder: item.isFolder),
        ),
        if (item.remarks.isNotEmpty)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: DecoratedBox(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Color(0xD9000000)],
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 20, 8, 7),
                child: Text(
                  item.remarks,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        if (compact || widget.badge.isNotEmpty)
          Positioned(
            top: 6,
            left: 6,
            right: 6,
            child: Row(
              children: [
                if (compact && subtitle.isNotEmpty)
                  Flexible(child: _Badge(text: subtitle)),
                if (widget.badge.isNotEmpty) ...[
                  const Spacer(),
                  Flexible(child: _Badge(text: widget.badge, highlight: true)),
                ],
              ],
            ),
          ),
      ],
    );

    final card = Semantics(
      button: true,
      child: InkWell(
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        onHover: (v) {
          _hover = v;
          _active.value = _hover || _focus;
        },
        onFocusChange: (v) {
          _focus = v;
          _active.value = _hover || _focus;
        },
        borderRadius: _posterRadius,
        hoverColor: Colors.transparent,
        focusColor: Colors.transparent,
        child: ValueListenableBuilder<bool>(
          valueListenable: _active,
          child: poster,
          builder: (context, active, posterChild) {
            final posterArea = ClipRRect(
              borderRadius: _posterRadius,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  posterChild!,
                  if (active)
                    DecoratedBox(
                      decoration: BoxDecoration(
                        border: Border.all(
                          color: theme.colorScheme.primary,
                          width: 3,
                        ),
                        borderRadius: _posterRadius,
                        color: Colors.black26,
                      ),
                      child: Center(
                        child: CircleAvatar(
                          backgroundColor: Colors.black54,
                          radius: 22,
                          child: Icon(
                            item.isFolder
                                ? Icons.folder_rounded
                                : item.isAction
                                ? Icons.open_in_new_rounded
                                : Icons.play_arrow_rounded,
                            color: Colors.white,
                            size: 28,
                          ),
                        ),
                      ),
                    ),
                  if (!compact && item.sameFromOtherSources > 0)
                    Positioned(
                      left: 0,
                      right: 0,
                      top: 0,
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: _SourceCountLabel(
                          count: item.sameFromOtherSources,
                          onTap: widget.onShowSources,
                        ),
                      ),
                    ),
                ],
              ),
            );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: widget.heroTag == null
                      ? posterArea
                      : Hero(tag: widget.heroTag!, child: posterArea),
                ),
                SizedBox(
                  height: widget.captionHeight,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 8),
                      HoverMarqueeText(
                        item.name,
                        externalHover:
                            active && !MediaQuery.disableAnimationsOf(context),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: active ? accent : theme.colorScheme.onSurface,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          height: 1.3,
                        ),
                      ),
                      if (!compact && subtitle.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontSize: 12,
                            height: 1.3,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                      if (compact && item.sameFromOtherSources > 0)
                        _SourceCountLabel(
                          count: item.sameFromOtherSources,
                          onTap: widget.onShowSources,
                          compact: true,
                        ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );

    // 网格中不再逐卡片播放入场动画：一屏几十个隐式动画会同时驱动重绘。
    final withSecondary =
        (widget.onLongPress != null || widget.onSecondaryLongPress != null)
        ? SecondaryLongPressDetector(
            onLongPress: widget.onSecondaryLongPress,
            // 短按右键保持原有行为（收藏菜单等）；长按右键则改为聚合搜索。
            onTap: widget.onLongPress,
            child: card,
          )
        : card;
    return RepaintBoundary(child: withSecondary);
  }
}

class _Placeholder extends StatelessWidget {
  const _Placeholder({required this.folder});
  final bool folder;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ColoredBox(
      color: colors.surfaceContainerHigh,
      child: Center(
        child: Icon(
          folder ? Icons.folder_outlined : Icons.movie_outlined,
          size: 32,
          color: colors.onSurfaceVariant.withValues(alpha: 0.55),
        ),
      ),
    );
  }
}

class _SourceCountLabel extends StatelessWidget {
  const _SourceCountLabel({
    required this.count,
    this.onTap,
    this.compact = false,
  });

  final int count;
  final VoidCallback? onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final label = '另有 $count 个源';
    final child = compact
        ? Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelSmall,
          )
        : Padding(
            padding: const EdgeInsets.fromLTRB(6, 6, 6, 12),
            child: _Badge(text: label),
          );
    if (onTap == null) return child;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: compact ? 0 : 48),
          child: child,
        ),
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.text, this.highlight = false});
  final String text;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: highlight
            ? colors.primary
            : Colors.black.withValues(alpha: 0.75),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: highlight ? colors.onPrimary : Colors.white,
        ),
      ),
    );
  }
}
