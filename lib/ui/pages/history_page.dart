import 'package:material_ui/material_ui.dart';

import '../../app.dart';
import '../../core/theme/app_theme.dart';
import '../../core/utils/text_utils.dart';
import '../../models/site_config.dart';
import '../../models/user_data.dart';
import '../../models/vod.dart';
import '../../models/viewer_identity.dart' show AssociationState;
import '../../services/matching/association_store.dart';
import '../../services/player/history_resume.dart';
import '../../state/app_state.dart';
import '../open_player.dart';
import '../raw_play.dart';
import '../widgets/empty_state.dart';
import '../widgets/hover_marquee_text.dart';
import '../widgets/library_entry.dart';
import '../widgets/poster_image.dart';
import '../widgets/secondary_long_press.dart';
import 'player_page.dart';

/// 观看历史：支持关键词搜索与按源筛选。
///
/// 作为「追片」页的一个分页使用时传 [embedded] = true：此时不再绘制自己的
/// 大标题与副标题，标题层级交给外层（追片 → 历史 / 收藏）。
class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key, this.embedded = false});

  /// 嵌入「追片」页时隐藏本页自己的标题区。
  final bool embedded;

  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  final _searchController = TextEditingController();
  String _query = '';

  /// null = 全部来源。
  String? _sourceKey;

  /// 续播请求进行中：连续点击历史卡片时只拉起一个播放器。
  bool _resuming = false;

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  bool _matches(HistoryItem item, String? sourceKey) {
    if (sourceKey != null && item.sourceKey != sourceKey) return false;
    final query = _query.trim().toLowerCase();
    if (query.isEmpty) return true;
    return [
      item.name,
      item.episodeName,
      item.remarks,
      item.sourceName,
    ].any((value) => value.toLowerCase().contains(query));
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final theme = Theme.of(context);
    final all = app.history.where(app.familyAllowsHistory).toList();
    final sourceNames = <String, String>{};
    final sourceCounts = <String, int>{};
    for (final item in all) {
      sourceNames.putIfAbsent(
        item.sourceKey,
        () => item.sourceName.isEmpty ? '未知来源' : item.sourceName,
      );
      sourceCounts.update(item.sourceKey, (v) => v + 1, ifAbsent: () => 1);
    }
    // 记录被删光后，之前选中的来源可能已不存在：按「全部」处理。
    final activeSource =
        _sourceKey != null && sourceNames.containsKey(_sourceKey)
        ? _sourceKey
        : null;
    final filtered = all.where((h) => _matches(h, activeSource)).toList();
    final filtering = _query.trim().isNotEmpty || activeSource != null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final gutter = AppTheme.pageGutter(constraints.maxWidth);
        final maxWidth = constraints.maxWidth;
        final compact =
            maxWidth < 680 || MediaQuery.textScalerOf(context).scale(14) > 18;
        final colors = theme.colorScheme;
        Widget tile(BuildContext context, int index, {bool list = false}) {
          final item = filtered[index];
          return _HistoryTile(
            key: ValueKey((app.activeMemberKey, item.key)),
            list: list,
            item: item,
            onTap: () => _resume(context, item),
            onSecondaryLongPress: () => app.requestSearch(item.name),
            onDelete: () => app.removeHistory(item.key),
          );
        }

        return CustomScrollView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          slivers: [
            if (!widget.embedded)
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(gutter, 16, gutter, 8),
                  child: Text('观看历史', style: theme.textTheme.headlineSmall),
                ),
              ),
            SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  gutter,
                  4,
                  gutter,
                  compact ? 16 : 24,
                ),
                child: Row(
                  children: [
                    if (all.isNotEmpty) ...[
                      Flexible(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 360),
                          child: TextField(
                            controller: _searchController,
                            onChanged: (v) => setState(() => _query = v),
                            decoration: InputDecoration(
                              hintText: compact ? '搜索记录' : '搜索剧名、集名、备注或来源',
                              prefixIcon: const Icon(
                                Icons.search_rounded,
                                size: 20,
                              ),
                              suffixIcon: _query.isEmpty
                                  ? null
                                  : IconButton(
                                      tooltip: '清除',
                                      onPressed: () {
                                        _searchController.clear();
                                        setState(() => _query = '');
                                      },
                                      icon: const Icon(
                                        Icons.close_rounded,
                                        size: 18,
                                      ),
                                    ),
                              isDense: true,
                              filled: true,
                              fillColor: colors.surfaceContainerHighest
                                  .withValues(alpha: 0.38),
                              enabledBorder: OutlineInputBorder(
                                borderSide: BorderSide.none,
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      IconButton(
                        tooltip: activeSource == null ? '全部来源' : '按来源筛选',
                        isSelected: activeSource != null,
                        onPressed: () => _pickSource(
                          activeSource,
                          sourceNames,
                          sourceCounts,
                          all.length,
                        ),
                        icon: const Icon(Icons.tune_rounded, size: 20),
                        selectedIcon: Icon(
                          Icons.tune_rounded,
                          size: 20,
                          color: colors.primary,
                        ),
                      ),
                    ] else
                      const Spacer(),
                    if (!compact && all.isNotEmpty) ...[
                      const Spacer(),
                      if (!filtering)
                        Text(
                          '进度保存在本机',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      const SizedBox(width: 12),
                    ],
                    IconButton(
                      key: const Key('history-associations-button'),
                      tooltip: '来源关联',
                      onPressed: () => showDialog<void>(
                        context: context,
                        builder: (_) => _AssociationManagerDialog(app: app),
                      ),
                      icon: const Icon(Icons.hub_outlined, size: 20),
                    ),
                    if (all.isNotEmpty)
                      IconButton(
                        tooltip: '清空历史',
                        onPressed: () async {
                          final ok = await _confirm(
                            context,
                            '清空全部历史？',
                            '此操作不可恢复',
                          );
                          if (ok == true && mounted) await app.clearHistory();
                        },
                        icon: const Icon(Icons.delete_sweep_outlined, size: 21),
                      ),
                  ],
                ),
              ),
            ),
            if (filtering && all.isNotEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(gutter, 0, gutter, 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          [
                            if (activeSource != null)
                              sourceNames[activeSource]!,
                            '${filtered.length} / ${all.length} 条记录',
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium,
                        ),
                      ),
                      TextButton(
                        onPressed: () {
                          _searchController.clear();
                          setState(() {
                            _query = '';
                            _sourceKey = null;
                          });
                        },
                        child: const Text('重置筛选'),
                      ),
                    ],
                  ),
                ),
              ),
            if (all.isEmpty)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: EmptyState(
                  icon: Icons.history_rounded,
                  title: '还没有观看记录',
                  message: '开始播放后，进度会自动保存在本机',
                ),
              )
            else if (filtered.isEmpty)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: EmptyState(
                  icon: Icons.search_off_rounded,
                  title: '没有匹配的记录',
                  message: '换个关键词，或切换上方来源试试',
                ),
              )
            else
              SliverPadding(
                padding: EdgeInsets.fromLTRB(gutter, 0, gutter, 12),
                sliver: useCompactLibrary
                    ? LibraryEntryGrid(
                        itemCount: filtered.length,
                        itemBuilder: tile,
                      )
                    : SliverLayoutBuilder(
                        builder: (context, layout) {
                          final count = ((layout.crossAxisExtent + 20) / 292)
                              .floor()
                              .clamp(1, 6);
                          final scaler = MediaQuery.textScalerOf(context);
                          final list = count == 1 || scaler.scale(14) > 20;
                          if (list) {
                            return SliverList.separated(
                              itemCount: filtered.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(height: 18),
                              itemBuilder: (context, index) =>
                                  tile(context, index, list: true),
                            );
                          }
                          return SliverGrid.builder(
                            itemCount: filtered.length,
                            itemBuilder: tile,
                            gridDelegate:
                                SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: count,
                                  mainAxisExtent:
                                      (layout.crossAxisExtent -
                                              (count - 1) * 20) /
                                          count *
                                          9 /
                                          16 +
                                      24 +
                                      (scaler.scale(16) +
                                              scaler.scale(13) * 2) *
                                          1.5,
                                  crossAxisSpacing: 20,
                                  mainAxisSpacing: 20,
                                ),
                          );
                        },
                      ),
              ),
            const SliverToBoxAdapter(child: SizedBox(height: 30)),
          ],
        );
      },
    );
  }

  Future<void> _pickSource(
    String? activeSource,
    Map<String, String> sourceNames,
    Map<String, int> sourceCounts,
    int allCount,
  ) async {
    final theme = Theme.of(context);
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 480),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 12, 4),
                child: Row(
                  children: [
                    Icon(
                      Icons.filter_alt_outlined,
                      size: 20,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text('按来源筛选', style: theme.textTheme.titleMedium),
                    ),
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('取消'),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    ListTile(
                      selected: activeSource == null,
                      leading: const Icon(Icons.all_inbox_rounded),
                      title: const Text('全部来源'),
                      trailing: Text('$allCount'),
                      onTap: () => Navigator.pop(ctx, ''),
                    ),
                    for (final entry in sourceNames.entries)
                      ListTile(
                        selected: activeSource == entry.key,
                        leading: const Icon(Icons.dns_rounded),
                        title: Text(
                          entry.value,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: Text('${sourceCounts[entry.key] ?? 0}'),
                        onTap: () => Navigator.pop(ctx, entry.key),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || picked == null) return;
    setState(() => _sourceKey = picked.isEmpty ? null : picked);
  }

  Future<void> _resume(BuildContext context, HistoryItem item) async {
    if (_resuming) return;
    _resuming = true;
    try {
      await _resumeInner(context, item);
    } finally {
      _resuming = false;
    }
  }

  Future<void> _resumeInner(BuildContext context, HistoryItem item) async {
    if (item.sourceKey.startsWith('media:')) {
      return openMediaServerHistory(
        context,
        sourceKey: item.sourceKey,
        itemId: item.vodId,
      );
    }
    final app = AppScope.of(context);
    final site = _siteOf(app, item.sourceKey);
    if (site == null) {
      _toast(context, '找不到这条记录对应的站点');
      return;
    }
    VodDetail synthetic(String episodeUrl) => VodDetail(
      id: item.vodId,
      detailRequestId: item.detailRequestId,
      name: item.name,
      pic: item.pic,
      remarks: item.remarks,
      sourceKey: item.sourceKey,
      flags: [item.flag],
      episodes: {
        item.flag: [
          Episode(
            name: item.episodeName.isEmpty ? '正片' : item.episodeName,
            url: episodeUrl,
          ),
        ],
      },
    );

    final raw = splitUrlHeadersClean(item.url);
    final storedRaw = item.rawUrl.trim();
    // 已经失效的本机取流地址（加固壳 JVM 重启后端口就没了，/play 的 token
    // 也只在本进程有效）。
    final staleLocal =
        (raw.contains('127.0.0.1') || raw.contains('localhost')) &&
        RegExp(r'/chunk|/proxy|/play').hasMatch(raw);

    // 快速续播：不再先 `await` 一次详情（JAR / 加固壳详情可能几十秒）。
    // 先把当前集交给播放器立即起播，完整选集由播放器后台补全。
    Future<VodDetail?> loadFull() =>
        app.sourceService.detail(site, item.detailLookupId, name: item.name);

    // 1) 新版记录带原始集数地址：交给播放器重新取链（网盘临时地址不复用）。
    if (storedRaw.isNotEmpty) {
      final detail = synthetic(storedRaw);
      await openVodPlayer(
        context,
        app,
        PlayerSession(
          detail: detail,
          site: site,
          flag: item.flag,
          episodeIndex: 0,
          episodes: detail.episodeList(item.flag),
          startPositionMs: item.positionMs,
          loadFullDetail: loadFull,
          historyEpisodeIndex: item.episodeIndex,
        ),
      );
      return;
    }

    // 2) 已解析直链未失效：带着直链立即起播，不用等详情。
    if (!staleLocal && raw.startsWith('http')) {
      final detail = synthetic(raw);
      await openVodPlayer(
        context,
        app,
        PlayerSession(
          detail: detail,
          site: site,
          flag: item.flag,
          episodeIndex: 0,
          episodes: detail.episodeList(item.flag),
          initialPlay: PlayResult(
            url: raw,
            flag: item.flag,
            // 直链往往依赖 Referer / UA：历史里存过就原样带上，
            // 旧记录没存时退回 URL 里内嵌的 `|` 头。
            headers: item.headers.isNotEmpty
                ? item.headers
                : splitUrlHeaders(item.url),
          ),
          startPositionMs: item.positionMs,
          loadFullDetail: loadFull,
          historyEpisodeIndex: item.episodeIndex,
        ),
      );
      return;
    }

    // 旧记录里是本机临时取流地址：重新拉一次详情，拿回原始集数地址。
    _toast(context, '取流地址已失效，正在重新获取播放地址…');
    VodDetail? fresh;
    try {
      fresh = await loadFull();
    } catch (_) {
      fresh = null;
    }
    if (!context.mounted) return;
    final freshDetail = fresh;
    if (freshDetail == null || freshDetail.flags.isEmpty) {
      _toast(context, '重新获取失败，请回到详情页重新播放');
      return;
    }
    final decision = resolveHistoryResume(
      freshDetail: freshDetail,
      oldFlag: item.flag,
      episodeName: item.episodeName,
      rawUrl: storedRaw,
      historyIndex: item.episodeIndex,
      profileId: app.activeProfileId,
      siteKey: site.key,
    );
    if (!decision.playable) {
      // 明确错季、缺集、歧义或旧线路失效：不自动开播，也不按旧下标猜。
      _toast(context, decision.message);
      return;
    }
    final episodes = freshDetail.episodeList(decision.flag);
    await openVodPlayer(
      context,
      app,
      PlayerSession(
        detail: freshDetail.copyWith(id: item.vodId),
        site: site,
        flag: decision.flag,
        episodeIndex: decision.index,
        episodes: episodes,
        startPositionMs: item.positionMs,
      ),
    );
  }

  SourceBean? _siteOf(AppState app, String key) {
    final sites = app.config?.sites ?? const <SourceBean>[];
    for (final s in sites) {
      if (s.key == key) return s;
    }
    return null;
  }

  Future<bool?> _confirm(BuildContext context, String title, String message) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认'),
          ),
        ],
      ),
    );
  }

  void _toast(BuildContext context, String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}

/// 跨源历史聚合与关联决定管理：查看原始来源、拒绝、拆分、撤销。
class _AssociationManagerDialog extends StatefulWidget {
  const _AssociationManagerDialog({required this.app});
  final AppState app;

  @override
  State<_AssociationManagerDialog> createState() =>
      _AssociationManagerDialogState();
}

class _AssociationManagerDialogState extends State<_AssociationManagerDialog> {
  String? _expandedId;

  String get _subscriptionKey => widget.app.activeProfileId ?? '';

  String _normName(String name) =>
      name.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');

  Future<void> _update(Future<AssociationStoreData> future) async {
    await future;
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final store = AssociationStore(widget.app.store);
    final data = store.loadSync();
    final decisions = data.decisions
        .where(
          (d) =>
              d.memberKey == widget.app.activeMemberKey &&
              d.subscriptionKey == _subscriptionKey,
        )
        .toList();
    // 跨源历史聚合：按作品名归一聚合不同来源的观看记录。
    final groups = <String, List<HistoryItem>>{};
    for (final item in widget.app.history.where(
      widget.app.familyAllowsHistory,
    )) {
      groups.putIfAbsent(_normName(item.name), () => []).add(item);
    }
    final multiSource = groups.entries
        .where((e) => e.value.map((h) => h.sourceKey).toSet().length > 1)
        .toList();
    return AlertDialog(
      title: const Text('来源关联与跨源历史'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('跨源历史聚合', style: theme.textTheme.titleSmall),
              if (multiSource.isEmpty)
                const Text('当前历史没有同名跨源条目。')
              else
                for (final g in multiSource)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '${g.value.first.name}：${g.value.length} 条 · '
                      '${g.value.map((h) => h.sourceName.isEmpty ? h.sourceKey : h.sourceName).toSet().join(' / ')}',
                    ),
                  ),
              const Divider(),
              Text('关联决定（按成员与订阅隔离）', style: theme.textTheme.titleSmall),
              if (decisions.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: Text('暂无关联决定；可在播放器跨源确认弹窗中拒绝关联。'),
                ),
              for (final d in decisions) ...[
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${d.sourceTitle} · ${d.siteKey}/${d.flag} · ${d.episodeName} · '
                        '${switch (d.state) {
                          AssociationState.rejected => '已拒绝',
                          AssociationState.split => '已拆分',
                          AssociationState.confirmed => '已确认',
                          AssociationState.candidate => '候选',
                        }}',
                      ),
                    ),
                    TextButton(
                      key: ValueKey('assoc-source-${d.id}'),
                      onPressed: () => setState(
                        () => _expandedId = _expandedId == d.id ? null : d.id,
                      ),
                      child: const Text('原始来源'),
                    ),
                  ],
                ),
                if (_expandedId == d.id)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6, left: 8),
                    child: Text(
                      '原始来源：${d.sourceSiteKey.isEmpty ? d.siteKey : d.sourceSiteKey}'
                      ' · ${d.sourceFlag.isEmpty ? (d.flag.isEmpty ? '默认线路' : d.flag) : d.sourceFlag}'
                      ' · ${d.sourceEpisodeName.isEmpty ? d.episodeName : d.sourceEpisodeName}'
                      ' → 候选：${d.siteKey} · ${d.flag.isEmpty ? '默认线路' : d.flag} · ${d.episodeName}'
                      '${d.originalTargetKey == null ? '' : ' · 原始目标 ${d.originalTargetKey}'}',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                Wrap(
                  spacing: 8,
                  children: [
                    if (d.state != AssociationState.rejected)
                      OutlinedButton(
                        key: ValueKey('assoc-reject-${d.id}'),
                        onPressed: () => _update(
                          store.humanDecision(
                            AssociationDecision(
                              id: d.id,
                              memberKey: d.memberKey,
                              subscriptionKey: d.subscriptionKey,
                              canonicalKey: d.canonicalKey,
                              pairKey: d.pairKey,
                              siteKey: d.siteKey,
                              flag: d.flag,
                              episodeName: d.episodeName,
                              sourceTitle: d.sourceTitle,
                              sourceSiteKey: d.sourceSiteKey,
                              sourceFlag: d.sourceFlag,
                              sourceEpisodeName: d.sourceEpisodeName,
                              state: AssociationState.rejected,
                              decidedBy: d.decidedBy,
                              updatedAtMs: d.updatedAtMs,
                            ),
                          ),
                        ),
                        child: const Text('拒绝'),
                      ),
                    if (d.state != AssociationState.split)
                      OutlinedButton(
                        key: ValueKey('assoc-split-${d.id}'),
                        onPressed: () => _update(
                          store.humanDecision(
                            d.copyWith(state: AssociationState.split),
                          ),
                        ),
                        child: const Text('拆分'),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('assoc-undo'),
          onPressed: data.undoStack.isEmpty
              ? null
              : () => _update(store.undo()),
          child: const Text('撤销'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

class _HistoryTile extends StatelessWidget {
  const _HistoryTile({
    super.key,
    required this.list,
    required this.item,
    required this.onTap,
    required this.onSecondaryLongPress,
    required this.onDelete,
  });
  final bool list;
  final HistoryItem item;
  final VoidCallback onTap;
  final VoidCallback onSecondaryLongPress;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final episode = item.episodeName.isEmpty ? item.remarks : item.episodeName;
    final subtitle = [
      episode,
      item.sourceName,
    ].where((s) => s.isNotEmpty).join(' · ');
    final status = item.progress > 0.01
        ? '已看 ${(item.progress * 100).round()}% · ${_timeAgo(item.updatedAt)}'
        : _timeAgo(item.updatedAt);
    final remove = IconButton(
      tooltip: '移除此记录',
      onPressed: onDelete,
      icon: const Icon(Icons.close_rounded, size: 18),
    );
    final poster = PosterImage(
      name: item.name,
      year: '',
      sources: [(item.pic, const {})],
      cacheWidth: useCompactLibrary
          ? 200
          : list
          ? 320
          : 640,
      placeholder: ColoredBox(
        color: colors.surfaceContainerHighest,
        child: const Center(child: Icon(Icons.movie_outlined)),
      ),
    );
    if (useCompactLibrary) {
      return LibraryEntryCard(
        title: item.name,
        poster: poster,
        subtitle: subtitle,
        status: status,
        progress: item.progress,
        action: remove,
        onTap: onTap,
        onSecondaryLongPress: onSecondaryLongPress,
      );
    }
    final cover = AspectRatio(
      aspectRatio: 16 / 9,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Stack(
          fit: StackFit.expand,
          children: [
            poster,
            Align(
              alignment: Alignment.bottomLeft,
              child: Padding(
                padding: EdgeInsets.all(list ? 8 : 14),
                child: DecoratedBox(
                  decoration: const BoxDecoration(
                    color: Colors.black54,
                    shape: BoxShape.circle,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      Icons.play_arrow_rounded,
                      size: list ? 16 : 22,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
            ),
            if (item.progress > 0)
              Align(
                alignment: Alignment.bottomCenter,
                child: LinearProgressIndicator(
                  value: item.progress,
                  minHeight: 4,
                  backgroundColor: Colors.black54,
                  color: colors.primary,
                ),
              ),
          ],
        ),
      ),
    );
    final meta = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );
    final caption = Row(
      children: [
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              HoverMarqueeText(item.name, style: theme.textTheme.titleMedium),
              const SizedBox(height: 4),
              if (episode.isNotEmpty || item.sourceName.isNotEmpty)
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: meta,
                ),
              Text(
                status,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: meta,
              ),
            ],
          ),
        ),
        remove,
      ],
    );
    return SecondaryLongPressDetector(
      onLongPress: onSecondaryLongPress,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: list
            ? Row(
                children: [
                  Flexible(
                    flex: 2,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 216),
                      child: cover,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(flex: 3, child: caption),
                ],
              )
            : Column(children: [cover, const SizedBox(height: 10), caption]),
      ),
    );
  }

  String _timeAgo(int ms) {
    final diff = DateTime.now().millisecondsSinceEpoch - ms;
    if (diff < 60000) return '刚刚';
    if (diff < 3600000) return '${diff ~/ 60000} 分钟前';
    if (diff < 86400000) return '${diff ~/ 3600000} 小时前';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${d.month}-${d.day}';
  }
}
