import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/platform/window_service.dart';
import '../../models/vod.dart';
import '../../services/discover/discover_models.dart';
import '../widgets/hover_marquee_text.dart';
import '../widgets/mouse_drag_scroll.dart';
import 'immersive_metrics.dart';
import 'immersive_remote_scope.dart';
import 'immersive_tokens.dart';
import 'immersive_widgets.dart';
import 'tv_keys.dart';

/// 普通版沉浸详情。页面只管理焦点与分组，线路、取链和进度由 DetailPage 持有。
class ImmersiveDetail extends StatefulWidget {
  const ImmersiveDetail({
    super.key,
    required this.title,
    required this.source,
    required this.backdrop,
    required this.metadata,
    required this.intro,
    required this.cast,
    required this.recommendations,
    required this.detail,
    required this.flag,
    required this.currentIndex,
    required this.positionMs,
    required this.favorite,
    required this.onFavorite,
    required this.onSearch,
    required this.onFolder,
    required this.onFlag,
    required this.onPlay,
  });

  final String title, source, metadata, intro, flag;
  final Widget backdrop;
  final List<DoubanCastMember> cast;
  final List<DoubanExtraItem> recommendations;
  final VodDetail detail;
  final int currentIndex, positionMs;
  final bool favorite;
  final VoidCallback onFavorite;
  final ValueChanged<String> onSearch, onFlag;
  final ValueChanged<VodItem> onFolder;
  final void Function(int index, bool fromStart) onPlay;

  @override
  State<ImmersiveDetail> createState() => _ImmersiveDetailState();
}

class _ImmersiveDetailState extends State<ImmersiveDetail> {
  static const _pageSize = 24;
  final _nodes = <String, FocusNode>{};
  late int _page = _resumePage;
  bool _expanded = false;
  int get _resumePage => math.max(0, widget.currentIndex) ~/ _pageSize;
  FocusNode _node(String id) => _nodes.putIfAbsent(
    id,
    () => FocusNode(debugLabel: 'immersive-detail-$id'),
  );

  @override
  void didUpdateWidget(ImmersiveDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.flag != oldWidget.flag || widget.detail != oldWidget.detail) {
      _page = _resumePage;
    }
  }

  @override
  void dispose() {
    for (final node in _nodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _reveal(String id) {
    final target = _node(id).context;
    if (target == null) return;
    // 先处理左/上边界，再处理右/下边界。已在视口中的焦点不引起页面跳动。
    for (final policy in [
      ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
    ]) {
      unawaited(Scrollable.ensureVisible(target, alignmentPolicy: policy));
    }
  }

  /// 焦点按实际可见的行移动，避免方向遍历跳过偏右的线路或进入隐藏的分组。
  KeyEventResult _navigate(KeyEvent event, List<List<String>> rows, int line) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final intent = tvIntentOf(event.logicalKey, tvSemantics: true);
    if (intent == TvIntent.menu && line >= 0) {
      _node('line-$line').requestFocus();
      return KeyEventResult.handled;
    }
    final dy = intent == TvIntent.up
        ? -1
        : intent == TvIntent.down
        ? 1
        : 0;
    final dx = intent == TvIntent.left
        ? -1
        : intent == TvIntent.right
        ? 1
        : 0;
    if (dy == 0 && dx == 0) return KeyEventResult.ignored;
    for (var y = 0; y < rows.length; y++) {
      final x = rows[y].indexWhere((id) => _nodes[id]?.hasPrimaryFocus == true);
      if (x < 0) continue;
      final row = rows[(y + dy).clamp(0, rows.length - 1)];
      var target = row[(x + dx).clamp(0, row.length - 1)];
      if (dy != 0) {
        if (row.contains('play')) target = 'play';
        if (row.contains('line-$line')) target = 'line-$line';
        if (row.contains('page-$_page')) target = 'page-$_page';
        if (dy > 0 &&
            row.first.startsWith('episode-') &&
            !rows[y].first.startsWith('episode-')) {
          final remembered = 'episode-${widget.currentIndex}';
          target = _page == _resumePage && widget.currentIndex >= 0
              ? remembered
              : row.first;
        }
      }
      _node(target).requestFocus();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _button(
    String id,
    String label,
    VoidCallback onTap, {
    IconData? icon,
    bool selected = false,
    bool primary = false,
    bool autofocus = false,
    bool iconOnly = false,
  }) {
    final accent = Theme.of(context).colorScheme.primary;
    final button = ImmersiveFocusable(
      key: ValueKey(id),
      focusNode: _node(id),
      autofocus: autofocus,
      onTap: onTap,
      onFocusChange: (focused) {
        if (focused) _reveal(id);
      },
      builder: (context, active) {
        // 鼠标停在另一张卡上时，白底始终只指示遥控器的真实落点。
        final focused = Focus.of(context).hasPrimaryFocus;
        final leading = focused && id.startsWith('episode-')
            ? Icons.play_arrow_rounded
            : icon;
        final foreground = focused || primary
            ? ImmersiveTokens.canvas
            : selected
            ? accent
            : Colors.white;
        return AnimatedContainer(
          duration: ImmersiveTokens.focusDuration,
          constraints: BoxConstraints(
            minHeight: primary ? 50 : 44,
            minWidth: 44,
          ),
          padding: EdgeInsets.symmetric(
            horizontal: iconOnly
                ? 0
                : primary
                ? 18
                : 10,
            vertical: 6,
          ),
          decoration: BoxDecoration(
            color: focused
                ? Colors.white
                : primary
                ? accent
                : active
                ? Colors.white24
                : selected
                ? accent.withValues(alpha: .18)
                : const Color(0xD924282F),
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              width: 2,
              color: focused
                  ? accent
                  : active
                  ? Colors.white54
                  : selected
                  ? accent.withValues(alpha: .5)
                  : Colors.transparent,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (leading != null) Icon(leading, size: 21, color: foreground),
              if (!iconOnly) ...[
                if (leading != null) const SizedBox(width: 6),
                Flexible(
                  child: HoverMarqueeText(
                    label,
                    externalHover: active,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: primary ? 17 : 15,
                      height: 1.3,
                      fontWeight: focused || selected || primary
                          ? FontWeight.w700
                          : FontWeight.w500,
                      color: foreground,
                    ),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
    return Tooltip(
      message: label,
      excludeFromSemantics: !iconOnly,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: math.min(340, MediaQuery.sizeOf(context).width * .8),
        ),
        child: button,
      ),
    );
  }

  Widget _strip(List<Widget> children) => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    child: Row(
      children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i != 0) const SizedBox(width: 10),
          children[i],
        ],
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final detail = widget.detail;
    final episodes = detail.episodeList(widget.flag);
    final folders = detail.folders;
    final line = detail.flags.indexOf(widget.flag);
    final canResume = widget.currentIndex >= 0 && widget.positionMs > 0;
    final m = ImmersiveMetrics.of(context);
    final tight = m.compact || m.size.height < 640;
    final inset = m.compact
        ? 16.0
        : tight
        ? 28.0
        : m.gutter;
    final accent = Theme.of(context).colorScheme.primary;
    final groups = (episodes.length + _pageSize - 1) ~/ _pageSize;
    final start = _page * _pageSize;
    final end = math.min(start + _pageSize, episodes.length);
    final hasInfo = widget.intro.isNotEmpty || widget.cast.isNotEmpty;
    final play = episodes.isNotEmpty;
    final actions = [
      if (play) 'play',
      if (canResume) 'restart',
      if (hasInfo) 'info',
    ];
    final hasLines = detail.flags.length > 1;
    final recs = widget.recommendations;
    final rows = <List<String>>[
      ['back', 'search', 'favorite'],
      if (actions.isNotEmpty) actions,
      if (hasLines) [for (var i = 0; i < detail.flags.length; i++) 'line-$i'],
      if (groups > 1) [for (var i = 0; i < groups; i++) 'page-$i'],
    ];

    String episodeName(int i) {
      final label = episodes[i].name.trim();
      return label.isEmpty ? '第 ${i + 1} 集' : label;
    }

    Widget grid(
      int first,
      int limit,
      String prefix,
      Widget Function(int) buildItem,
    ) {
      final width = m.size.width - m.padding.horizontal - inset * 2;
      final unit = MediaQuery.textScalerOf(context)
          .scale(prefix == 'folder' ? 210 : 120);
      // 24 集一组，整行排满，避免孤零零的尾列。
      final available = (width / unit).floor();
      final columns = prefix == 'folder'
          ? available.clamp(1, 8)
          : const [
              12,
              8,
              6,
              4,
              3,
              2,
              1,
            ].firstWhere((n) => n <= available, orElse: () => 1);
      final children = <Widget>[];
      for (var i = first; i < limit; i += columns) {
        final stop = math.min(limit, i + columns);
        rows.add([for (var j = i; j < stop; j++) '$prefix-$j']);
        if (i != first) children.add(const SizedBox(height: 10));
        children.add(
          Row(
            children: [
              for (var j = i; j < i + columns; j++) ...[
                if (j != i) const SizedBox(width: 10),
                Expanded(
                  child: j < stop ? buildItem(j) : const SizedBox.shrink(),
                ),
              ],
            ],
          ),
        );
      }
      return Column(children: children);
    }

    Widget heading(String label, [String hint = '']) => Padding(
      padding: const EdgeInsets.only(top: 18, bottom: 10),
      child: Row(
        children: [
          Text(
            label,
            style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              hint,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white60, fontSize: 14),
            ),
          ),
        ],
      ),
    );

    final episodeGrid = grid(
      start,
      end,
      'episode',
      (i) => _button(
        'episode-$i',
        episodeName(i),
        () => widget.onPlay(i, false),
        selected: i == widget.currentIndex,
      ),
    );
    final folderGrid = grid(
      0,
      folders.length,
      'folder',
      (i) => _button(
        'folder-$i',
        folders[i].name,
        () => widget.onFolder(folders[i]),
        icon: Icons.folder_open_rounded,
        autofocus: !play && !hasLines && i == 0,
      ),
    );
    if (recs.isNotEmpty) {
      rows.add([for (var i = 0; i < recs.length; i++) 'rec-$i']);
    }

    final overview = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(height: tight ? 12 : 36),
        Text(
          widget.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: tight ? 28 : 46,
            height: 1.15,
            fontWeight: FontWeight.w800,
          ),
        ),
        if (widget.metadata.isNotEmpty) ...[
          const SizedBox(height: 10),
          Text(
            widget.metadata,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: accent,
              fontWeight: FontWeight.w600,
              fontSize: 15,
            ),
          ),
        ],
        if (widget.intro.isNotEmpty && !tight && !_expanded) ...[
          const SizedBox(height: 12),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: Text(
              widget.intro,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 15,
                height: 1.6,
                color: Colors.white70,
              ),
            ),
          ),
        ],
        if (actions.isNotEmpty) ...[
          SizedBox(height: tight ? 14 : 24),
          _strip([
            if (play)
              _button(
                'play',
                canResume ? '继续播放' : '立即播放',
                () => widget.onPlay(
                  canResume ? widget.currentIndex : 0,
                  !canResume,
                ),
                icon: Icons.play_arrow_rounded,
                primary: true,
                autofocus: true,
              ),
            if (canResume)
              _button(
                'restart',
                '从头播放',
                () => widget.onPlay(0, true),
                icon: Icons.replay_rounded,
              ),
            if (hasInfo)
              _button(
                'info',
                _expanded ? '收起简介' : '影片简介',
                () => setState(() => _expanded = !_expanded),
                icon: Icons.info_outline_rounded,
              ),
          ]),
        ],
        if (_expanded && widget.intro.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(
              widget.intro,
              style: const TextStyle(
                fontSize: 15,
                height: 1.6,
                color: Colors.white70,
              ),
            ),
          ),
        if (_expanded && widget.cast.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              '演职员   ${widget.cast.map((c) => c.role.isEmpty ? c.name : "${c.name} · ${c.role}").join("    ")}',
              style: const TextStyle(color: Colors.white70, height: 1.5),
            ),
          ),
        if (canResume)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(
              '上次看到  ${episodeName(widget.currentIndex)}   ·   ${immersivePosition(widget.positionMs)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white70),
            ),
          ),
        SizedBox(height: tight ? 18 : 32),
      ],
    );

    return ImmersiveRemoteScope(
      onKeyEvent: (_, event) => _navigate(event, rows, hasLines ? line : -1),
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.backdrop,
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  Color(0xFA101216),
                  Color(0x99101216),
                  Color(0x40101216),
                ],
                stops: [0, .55, 1],
              ),
            ),
          ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Color(0x66000000),
                  Color(0x00101216),
                  ImmersiveTokens.canvas,
                ],
                stops: [0, .22, .74],
              ),
            ),
          ),
          SafeArea(
            child: ScrollConfiguration(
              behavior: const MouseDragScrollBehavior(),
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(inset, tight ? 10 : 18, inset, 32),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    windowDragArea(
                      Row(
                        children: [
                          _button(
                            'back',
                            '返回',
                            () => Navigator.of(context).maybePop(),
                            icon: Icons.arrow_back_rounded,
                            iconOnly: true,
                            autofocus: !play && !hasLines && folders.isEmpty,
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Text(
                              widget.source,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 15,
                                color: Colors.white70,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          _button(
                            'search',
                            '换源',
                            () => widget.onSearch(widget.title),
                            icon: Icons.swap_horiz_rounded,
                            iconOnly: m.compact,
                          ),
                          const SizedBox(width: 10),
                          _button(
                            'favorite',
                            widget.favorite ? '已收藏' : '收藏',
                            widget.onFavorite,
                            selected: widget.favorite,
                            icon: widget.favorite
                                ? Icons.star_rounded
                                : Icons.star_border_rounded,
                            iconOnly: m.compact,
                          ),
                        ],
                      ),
                    ),
                    overview,
                    const Divider(color: Colors.white24, height: 1),
                    if (hasLines) ...[
                      heading('播放线路', '共 ${detail.flags.length} 条'),
                      _strip([
                        for (final (i, flag) in detail.flags.indexed)
                          _button(
                            'line-$i',
                            flag.isEmpty ? '默认线路' : flag,
                            () => widget.onFlag(flag),
                            selected: i == line,
                            autofocus: !play && i == line,
                            icon: i == line ? Icons.check_rounded : null,
                          ),
                      ]),
                    ],
                    if (play || folders.isEmpty) ...[
                      heading(
                        '选集',
                        [
                          if (play) '共 ${episodes.length} 集',
                          if (widget.flag.isNotEmpty) widget.flag,
                        ].join('   ·   '),
                      ),
                      if (groups > 1) ...[
                        _strip([
                          for (var i = 0; i < groups; i++)
                            _button(
                              'page-$i',
                              '${episodeName(i * _pageSize)} – ${episodeName(math.min((i + 1) * _pageSize, episodes.length) - 1)}',
                              () => setState(() => _page = i),
                              selected: i == _page,
                            ),
                        ]),
                        const SizedBox(height: 12),
                      ],
                      if (play)
                        episodeGrid
                      else
                        const Text(
                          '该线路没有可播放的剧集',
                          style: TextStyle(color: Colors.white60),
                        ),
                    ],
                    if (folders.isNotEmpty) ...[heading('资源目录'), folderGrid],
                    if (recs.isNotEmpty) ...[
                      heading('相关推荐'),
                      _strip([
                        for (final (i, item) in recs.indexed)
                          ImmersiveCard(
                            title: item.title,
                            year: item.year?.toString() ?? '',
                            fallback: item.posterUrl,
                            width: tight ? 116 : 154,
                            focusNode: _node('rec-$i'),
                            onFocus: () => _reveal('rec-$i'),
                            onTap: () => widget.onSearch(item.title),
                          ),
                      ]),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
