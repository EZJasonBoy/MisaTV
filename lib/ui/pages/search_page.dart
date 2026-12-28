import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app.dart';
import '../../core/theme/app_theme.dart';
import '../../models/site_config.dart';
import '../../models/vod.dart';
import '../../services/matching/source_ranking.dart';
import '../../services/matching/title_matching.dart';
import '../../state/app_state.dart';
import '../spider_action_opener.dart';
import '../widgets/empty_state.dart';
import '../widgets/glass.dart';
import '../widgets/import_sheet.dart';
import '../widgets/mouse_drag_scroll.dart';
import '../widgets/poster_card.dart';
import '../widgets/source_variants_sheet.dart';
import 'detail_page.dart';
import 'discovery_navigation.dart';
import 'folder_page.dart';

class SearchPage extends StatefulWidget {
  const SearchPage({super.key});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  var _controller = TextEditingController();
  String? _member;
  bool _restricted = false;
  final _scroll = ScrollController();
  final _focusNode = FocusNode();
  StreamSubscription<SearchProgress>? _sub;
  SearchProgress? _progress;
  bool _searching = false;
  String _keyword = '';

  /// 非 null 时只显示该源的结果；null 表示显示各源原始结果的汇总。
  String? _filterSourceKey;

  /// 结果页清晰度筛选（未知独立成桶；全部含未知项）。
  ClarityFilter _clarityFilter = ClarityFilter.all;

  /// 输入 `关键词@` 后选定的「置顶源」：后续搜索只查它。
  String? _pinnedSiteKey;

  /// 详情页发起的搜索请求序号；变化时执行一次。
  int _handledSearchSeq = 0;

  /// `@` 源选择浮层锚点。
  final _fieldLink = LayerLink();
  final _fieldKey = GlobalKey();
  OverlayEntry? _sourceOverlay;

  /// 输入联想：本地（历史 / 收藏 / 最近观看）立即出，豆瓣标题防抖后补。
  Timer? _suggestTimer;
  int _suggestSeq = 0;
  List<_SearchSuggestion> _suggestions = const [];
  String _lastText = '';

  @override
  void initState() {
    super.initState();
    _lastText = _controller.text;
    _controller.addListener(_onQueryChanged);
    _focusNode.addListener(_onFocusChanged);
  }

  @override
  void dispose() {
    _sub?.cancel();
    _suggestTimer?.cancel();
    _hideSourceOverlay();
    _focusNode.removeListener(_onFocusChanged);
    _controller.removeListener(_onQueryChanged);
    _controller.dispose();
    _scroll.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context);
    final restricted = app.familyRestrictedActive;
    if (_member != null &&
        (_member != app.activeMemberKey || restricted != _restricted)) {
      // 联想里有观看和收藏信息。切档时取消尚未返回的联想，不能跨档复用。
      _suggestTimer?.cancel();
      _suggestSeq++;
      _suggestions = const [];
      _hideSourceOverlay();
      if (restricted ||
          _restricted ||
          _progress == null ||
          _controller.text != _keyword) {
        // 两个普通成人档案沿用已提交的公共结果，儿童档案从空白页开始。
        _sub?.cancel();
        _sub = null;
        _progress = null;
        _searching = false;
        _keyword = '';
        _pinnedSiteKey = null;
        _filterSourceKey = null;
        _clarityFilter = ClarityFilter.all;
        _lastText = '';
        final old = _controller..removeListener(_onQueryChanged);
        _controller = TextEditingController()..addListener(_onQueryChanged);
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
    }
    _member = app.activeMemberKey;
    _restricted = restricted;
    if (!TickerMode.valuesOf(context).enabled && _sourceOverlay != null) {
      _hideSourceOverlay();
    }
  }

  /// 搜索范围内的源：可用、可搜索、且未被内容过滤屏蔽。
  List<SourceBean> _searchableSites(AppState app) {
    final filter = app.contentFilter;
    final sites = filter.active
        ? app.usableSites.where((s) => !filter.blocksSource(s)).toList()
        : app.usableSites;
    return sites.where((s) => s.searchable == 1).toList();
  }

  SourceBean? _pinnedSite(List<SourceBean> sites) {
    final key = _pinnedSiteKey;
    if (key == null) return null;
    for (final site in sites) {
      if (site.key == key) return site;
    }
    return null;
  }

  /// 兼容直接输入 `关键词@源名` 后回车：名称 / key 精确命中优先，只有一个
  /// 模糊命中时也直接采用，其余情况让用户从浮层里选。
  SourceBean? _matchSite(List<SourceBean> sites, String filter) {
    final q = filter.trim().toLowerCase();
    if (q.isEmpty) return null;
    for (final site in sites) {
      if (site.displayName.toLowerCase() == q || site.key.toLowerCase() == q) {
        return site;
      }
    }
    final hits = [
      for (final site in sites)
        if (site.displayName.toLowerCase().contains(q) ||
            site.key.toLowerCase().contains(q))
          site,
    ];
    return hits.length == 1 ? hits.first : null;
  }

  String _atFilter() {
    final text = _controller.text;
    final at = text.lastIndexOf('@');
    return at < 0 ? '' : text.substring(at + 1);
  }

  /// 同名跨源候选：用 `sourceItems`（未去重原始结果）按片名 + 年份归组。
  ///
  /// 合并结果只保留一条代表条目，`sourceItems` 里才有其它源的原始 id，
  /// 换源进详情时必须用后者，否则会把 A 源的 id 带到 B 源。
  List<VodItem> _variantsFor(VodItem item) {
    final progress = _progress;
    if (progress == null) return [item];
    final key = searchDedupeKey(item.name, year: item.year);
    final out = <VodItem>[];
    final seen = <String>{};
    for (final list in progress.sourceItems.values) {
      for (final candidate in list) {
        if (searchDedupeKey(candidate.name, year: candidate.year) != key) {
          continue;
        }
        final id = '${candidate.sourceKey}\u0000${candidate.id}';
        if (seen.add(id)) out.add(candidate);
      }
    }
    if (out.isEmpty) return [item];
    out.sort((a, b) {
      final bySource = a.sourceName.compareTo(b.sourceName);
      if (bySource != 0) return bySource;
      return a.remarks.compareTo(b.remarks);
    });
    return out;
  }

  void _showVariants(VodItem item) {
    final variants = _variantsFor(item);
    if (variants.length <= 1) return;
    showSourceVariantsSheet(
      context,
      variants: variants,
      currentSourceKey: item.sourceKey,
      onOpen: (picked) async {
        if (!mounted) return;
        if (picked.isFolder) {
          openFolderBrowse(context, picked);
          return;
        }
        if (await tryHandleSpiderAction(context, picked)) return;
        if (!mounted) return;
        Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => DetailPage(item: picked)));
      },
    );
  }

  /// 搜索结果卡片的稳定标识：同一部片换位置时沿用原来的卡片状态。
  String _posterKey(VodItem item) =>
      '${item.sourceKey}\u0000${item.id}\u0000${item.name}\u0000${item.year}';

  void _onFocusChanged() {
    if (mounted) setState(() {});
    if (_focusNode.hasFocus && _controller.text.contains('@')) {
      _syncSourceOverlay();
    }
  }

  void _onQueryChanged() {
    final text = _controller.text;
    if (text == _lastText || !mounted) return;
    _lastText = text;
    _suggestTimer?.cancel();
    final seq = ++_suggestSeq;
    final app = AppScope.of(context);
    final local = _localSuggestions(app, text);
    setState(() => _suggestions = local);
    if (text.contains('@')) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncSourceOverlay();
      });
      return;
    }
    _hideSourceOverlay();
    // 已经搜过同一个词时不再弹联想，避免遮住刚出来的结果。
    final settled = _progress != null && text.trim() == _keyword;
    if (settled || text.trim().isEmpty) return;
    _suggestTimer = Timer(const Duration(milliseconds: 320), () async {
      final online = await _onlineSuggestions(app, text);
      if (!mounted || seq != _suggestSeq) return;
      setState(() {
        _suggestions = _mergeSuggestions(local, online);
      });
    });
  }

  List<_SearchSuggestion> _localSuggestions(AppState app, String raw) {
    final query = raw.trim().toLowerCase();
    if (query.isEmpty) return const [];
    final rows = <(int, _SearchSuggestion)>[];
    final seen = <String>{};

    void collect(
      Iterable<String> values,
      String kind,
      IconData icon,
      int baseRank,
    ) {
      for (final value in values) {
        final text = value.trim();
        if (text.isEmpty) continue;
        final lower = text.toLowerCase();
        if (lower == query || !lower.contains(query)) continue;
        if (!seen.add(lower)) continue;
        final rank = baseRank * 2 + (lower.startsWith(query) ? 0 : 1);
        rows.add((rank, _SearchSuggestion(text: text, kind: kind, icon: icon)));
      }
    }

    collect(app.searchHistory, '搜索记录', Icons.history_rounded, 0);
    collect(
      app.favorites.where(app.familyAllowsFavorite).map((f) => f.displayTitle),
      '收藏',
      Icons.favorite_rounded,
      1,
    );
    collect(
      app.history
          .where(app.familyAllowsHistory)
          .map((h) => h.name.split(' - ').first),
      '最近观看',
      Icons.play_circle_outline_rounded,
      2,
    );
    rows.sort((a, b) {
      final byRank = a.$1.compareTo(b.$1);
      if (byRank != 0) return byRank;
      return a.$2.text.length.compareTo(b.$2.text.length);
    });
    return [for (final row in rows.take(6)) row.$2];
  }

  Future<List<_SearchSuggestion>> _onlineSuggestions(
    AppState app,
    String raw,
  ) async {
    final query = raw.trim();
    if (query.length < 2) return const [];
    try {
      final titles = await app.discoverService.suggestTitles(query);
      return [
        for (final title in titles)
          _SearchSuggestion(
            text: title,
            kind: '豆瓣',
            icon: Icons.local_movies_rounded,
          ),
      ];
    } catch (_) {
      return const [];
    }
  }

  static List<_SearchSuggestion> _mergeSuggestions(
    List<_SearchSuggestion> local,
    List<_SearchSuggestion> online,
  ) {
    final out = <_SearchSuggestion>[];
    final seen = <String>{};
    for (final item in [...local, ...online]) {
      if (!seen.add(item.text.toLowerCase())) continue;
      out.add(item);
      if (out.length >= 8) break;
    }
    return out;
  }

  bool get _showSuggestionsPanel {
    if (_suggestions.isEmpty || _controller.text.trim().isEmpty) return false;
    if (_controller.text.contains('@')) return false;
    return _progress == null || _controller.text.trim() != _keyword;
  }

  /// `@` 源选择浮层：输入 @ 后的文字按与首页换源相同的规则过滤站点。
  void _syncSourceOverlay() {
    if (!mounted ||
        !TickerMode.valuesOf(context).enabled ||
        !_controller.text.contains('@')) {
      _hideSourceOverlay();
      return;
    }
    if (_sourceOverlay == null) {
      _sourceOverlay = OverlayEntry(builder: _buildSourceOverlay);
      Overlay.of(context, rootOverlay: true).insert(_sourceOverlay!);
    } else {
      _sourceOverlay!.markNeedsBuild();
    }
  }

  void _hideSourceOverlay() {
    final entry = _sourceOverlay;
    if (entry == null) return;
    _sourceOverlay = null;
    try {
      entry.remove();
    } catch (_) {
      // 退出 / 页面销毁时 Overlay 已不在，忽略即可。
    }
  }

  Widget _buildSourceOverlay(BuildContext overlayContext) {
    final app = AppScope.of(context);
    final sites = _searchableSites(app);
    final filter = _atFilter().trim().toLowerCase();
    var filtered = filter.isEmpty
        ? sites
        : [
            for (final site in sites)
              if (site.displayName.toLowerCase().contains(filter) ||
                  site.key.toLowerCase().contains(filter))
                site,
          ];
    // 已置顶的源排第一，继续输入筛选时也不会被列表埋掉。
    final pinnedKey = _pinnedSiteKey;
    if (pinnedKey != null) {
      final index = filtered.indexWhere((site) => site.key == pinnedKey);
      if (index > 0) {
        filtered = [
          filtered[index],
          ...filtered.sublist(0, index),
          ...filtered.sublist(index + 1),
        ];
      }
    }
    final box = _fieldKey.currentContext?.findRenderObject() as RenderBox?;
    final remaining =
        MediaQuery.sizeOf(overlayContext).width -
        (box?.localToGlobal(Offset.zero).dx ?? 0) -
        16;
    final width = (box?.size.width ?? 420)
        .clamp(280.0, 720.0)
        .clamp(0.0, remaining.clamp(0.0, 720.0));
    final anchor = box?.localToGlobal(Offset(0, box.size.height)).dy ?? 0;
    final height =
        (MediaQuery.sizeOf(overlayContext).height -
                MediaQuery.viewInsetsOf(overlayContext).bottom -
                anchor -
                16)
            .clamp(0.0, 400.0);
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _hideSourceOverlay,
            child: const SizedBox.expand(),
          ),
        ),
        CompositedTransformFollower(
          link: _fieldLink,
          showWhenUnlinked: false,
          offset: const Offset(0, 6),
          targetAnchor: Alignment.bottomLeft,
          followerAnchor: Alignment.topLeft,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minWidth: width,
              maxWidth: width,
              maxHeight: height,
            ),
            child: _SourceAtPopup(
              sites: filtered,
              total: sites.length,
              filter: _atFilter().trim(),
              selectedKey: _pinnedSiteKey,
              onSelect: _selectSearchSource,
              onClose: _closeAtMode,
            ),
          ),
        ),
      ],
    );
  }

  void _selectSearchSource(SourceBean? site) {
    final text = _controller.text;
    final at = text.lastIndexOf('@');
    final base = at < 0 ? text.trim() : text.substring(0, at).trimRight();
    _hideSourceOverlay();
    if (base.isEmpty) {
      setState(() => _pinnedSiteKey = site?.key);
      _controller.clear();
      _focusNode.requestFocus();
      return;
    }
    setState(() => _pinnedSiteKey = site?.key);
    _search(base);
  }

  void _closeAtMode() {
    final text = _controller.text;
    final at = text.lastIndexOf('@');
    if (at < 0) {
      _hideSourceOverlay();
      return;
    }
    _hideSourceOverlay();
    final base = text.substring(0, at);
    _controller.value = TextEditingValue(
      text: base,
      selection: TextSelection.collapsed(offset: base.length),
    );
    _focusNode.requestFocus();
  }

  void _focusSearch() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _focusNode.requestFocus();
  }

  void _chooseSite() {
    _focusSearch();
    if (_controller.text.contains('@')) {
      _syncSourceOverlay();
      return;
    }
    final text = '${_controller.text.trimRight()}@';
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  void _back() {
    if (_controller.text.contains('@')) {
      _closeAtMode();
    } else if (_progress != null ||
        _controller.text.isNotEmpty ||
        _pinnedSiteKey != null) {
      _resetSearch();
    } else {
      _focusNode.unfocus();
    }
  }

  /// 取消置顶源；当前结果如果是只搜这个源来的，立即改用全部源重搜。
  void _clearPinnedSite() {
    final rerun =
        _pinnedSiteKey != null &&
        _progress != null &&
        _keyword.isNotEmpty &&
        _controller.text.trim() == _keyword;
    setState(() => _pinnedSiteKey = null);
    if (rerun) _search(_keyword);
  }

  /// 回到搜索首页（清空结果与输入，重新看到搜索历史）。
  void _resetSearch() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _sub?.cancel();
    _sub = null;
    _suggestTimer?.cancel();
    _suggestSeq++;
    _hideSourceOverlay();
    setState(() {
      _progress = null;
      _searching = false;
      _keyword = '';
      _filterSourceKey = null;
      _pinnedSiteKey = null;
      _suggestions = const [];
    });
    _controller.clear();
    _focusNode.unfocus();
  }

  void _search(String keyword) {
    final app = AppScope.of(context);
    final sites = _searchableSites(app);
    var query = keyword.trim();
    String? pinKey = _pinnedSiteKey;

    // 直接输入 `关键词@源名` 回车：解析并选中该源；只有 @ 时打开浮层。
    final at = query.lastIndexOf('@');
    if (at >= 0) {
      final sourceText = query.substring(at + 1).trim();
      query = query.substring(0, at).trim();
      if (sourceText.isEmpty) {
        _syncSourceOverlay();
        return;
      }
      final match = _matchSite(sites, sourceText);
      if (match == null) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('没有匹配的源「$sourceText」，请从列表中选择')));
        _syncSourceOverlay();
        return;
      }
      pinKey = match.key;
      setState(() => _pinnedSiteKey = pinKey);
    }
    if (query.isEmpty) return;

    var scope = sites;
    final pin = pinKey;
    if (pin != null) {
      final pinned = [
        for (final site in sites)
          if (site.key == pin) site,
      ];
      if (pinned.isEmpty) {
        pinKey = null;
      } else {
        scope = pinned;
      }
    }
    if (scope.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('没有可用的搜索源')));
      return;
    }

    _sub?.cancel();
    _suggestTimer?.cancel();
    _suggestSeq++;
    _hideSourceOverlay();
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _keyword = query;
    app.addSearchKeyword(query);
    _controller.value = TextEditingValue(
      text: query,
      selection: TextSelection.collapsed(offset: query.length),
    );
    setState(() {
      _searching = true;
      _filterSourceKey = pinKey;
      _suggestions = const [];
      _progress = SearchProgress(
        items: const [],
        perSource: const [],
        done: 0,
        total: scope.length,
      );
    });
    _sub = app.searchService
        .search(query, scope)
        .listen(
          (event) {
            if (!mounted) return;
            setState(() {
              _progress = event;
              _searching = !event.finished;
            });
          },
          onError: (Object e) {
            if (!mounted) return;
            setState(() {
              _searching = false;
            });
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text('搜索失败：$e')));
          },
        );
  }

  /// 按内容过滤生成展示用的进度快照（合并结果与各源结果都过滤）。
  SearchProgress _filterProgress(AppState app, SearchProgress progress) {
    final filter = app.contentFilter;
    if (!filter.active && !app.familyRestrictedActive) return progress;
    List<VodItem> keep(List<VodItem> items) => items
        .where((item) => app.familyAllowsVod(item, surface: 'search'))
        .toList();
    return SearchProgress(
      items: keep(progress.items),
      allItems: keep(progress.aggregatedItems),
      perSource: progress.perSource,
      done: progress.done,
      total: progress.total,
      generation: progress.generation,
      skipped: progress.skipped,
      filterSummary: progress.filterSummary,
      finished: progress.finished,
      timedOut: progress.timedOut,
      sourceItems: {
        for (final entry in progress.sourceItems.entries)
          entry.key: keep(entry.value),
      },
    );
  }

  String _hiddenMessage(AppState app, int count) {
    if (app.activeViewerMember?.allowSearch == false) {
      return '当前档案未开启搜索，请在「设置 → 家庭档案」中查看权限。';
    }
    final settings = [
      if (app.familyRatingRestricted) '「设置 → 家庭档案」',
      if (app.contentFilter.active) '「功能 → 内容过滤」',
    ].join('和');
    return '已隐藏 $count 条结果，可在$settings中查看规则。';
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final theme = Theme.of(context);
    if (app.pendingSearchSeq != _handledSearchSeq) {
      _handledSearchSeq = app.pendingSearchSeq;
      final owner = app.activeMemberKey;
      final access = app.familyRestrictedActive;
      final keyword = app.pendingSearchKeyword ?? '';
      // 详情页发起的外部搜索默认搜全部源，不继承搜索框里手工置顶的源；
      // 点播页发起的搜索会带上要锁定的站点（仅搜索当前站点）。
      final requestedKey = app.pendingSearchSiteKey;
      _pinnedSiteKey = requestedKey;
      final pinned = requestedKey == null
          ? null
          : _pinnedSite(_searchableSites(app));
      if (keyword.trim().isNotEmpty) {
        if (requestedKey != null && pinned == null) {
          // 指定的站点不可搜索：提示并放弃，绝不退化成全源搜索。
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            ScaffoldMessenger.of(context)
                .showSnackBar(const SnackBar(content: Text('当前站点不支持搜索')));
          });
        } else {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted &&
                owner == app.activeMemberKey &&
                access == app.familyRestrictedActive) {
              _search(keyword);
            }
          });
        }
      }
    }
    final rawProgress = _progress;
    final progress = rawProgress == null
        ? null
        : _filterProgress(app, rawProgress);
    final hiddenCount = rawProgress == null
        ? 0
        : rawProgress.aggregatedItems.length -
              (progress?.aggregatedItems.length ?? 0);
    final searchSites = _searchableSites(app);
    final pinnedSite = _pinnedSite(searchSites);
    SearchPerSource? selectedSource;
    if (progress != null && _filterSourceKey != null) {
      for (final source in progress.perSource) {
        if (source.key == _filterSourceKey) {
          selectedSource = source;
          break;
        }
      }
    }
    final baseVisibleItems = progress == null
        ? const <VodItem>[]
        : _filterSourceKey == null
        ? progress.aggregatedItems
        : (progress.sourceItems[_filterSourceKey] ?? const <VodItem>[]);
    final clarityCounts = clarityFilterCounts(baseVisibleItems);
    final visibleItems = applyClarityFilter(baseVisibleItems, _clarityFilter);

    return LayoutBuilder(
      builder: (context, constraints) {
        final narrow = constraints.maxWidth < 720;
        final maxWidth = constraints.maxWidth;
        final layout = PosterGridLayout(context, maxWidth);
        final inset = layout.padding;
        final colors = theme.colorScheme;

        final field = CompositedTransformTarget(
          key: _fieldKey,
          link: _fieldLink,
          child: TextField(
            key: ObjectKey(_controller),
            controller: _controller,
            focusNode: _focusNode,
            textInputAction: TextInputAction.search,
            onSubmitted: _search,
            onTap: () {
              if (_controller.text.contains('@')) _syncSourceOverlay();
            },
            decoration: InputDecoration(
              hintText: '搜索电影、剧集、动漫',
              enabledBorder: OutlineInputBorder(
                borderSide: BorderSide.none,
                borderRadius: BorderRadius.circular(8),
              ),
              prefixIcon: narrow && progress != null
                  ? null
                  : const Icon(Icons.search_rounded),
              suffixIcon: _controller.text.isEmpty
                  ? IconButton(
                      tooltip: '搜索语法',
                      onPressed: () => _showSearchHelp(context),
                      icon: const Icon(Icons.help_outline_rounded, size: 20),
                    )
                  : IconButton(
                      tooltip: '清空',
                      onPressed: () {
                        _controller.clear();
                        _focusNode.requestFocus();
                      },
                      icon: const Icon(Icons.close_rounded),
                    ),
            ),
          ),
        );
        final scope = <Widget>[
          if (app.config != null)
            Flexible(
              flex: narrow ? 2 : 1,
              child: Tooltip(
                message: '选择搜索站点',
                child: InkWell(
                  onTap: _chooseSite,
                  borderRadius: BorderRadius.circular(8),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 48),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            pinnedSite == null
                                ? '全部站点 (${searchSites.length})'
                                : '仅搜索 ${pinnedSite.displayName}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: pinnedSite == null
                                  ? colors.onSurfaceVariant
                                  : AppTheme.accentForeground(colors),
                            ),
                          ),
                        ),
                        Icon(
                          Icons.expand_more_rounded,
                          color: colors.onSurfaceVariant,
                          size: 20,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (pinnedSite != null)
            IconButton(
              tooltip: '取消指定站点',
              onPressed: _clearPinnedSite,
              icon: const Icon(Icons.close_rounded, size: 18),
            ),
        ];
        return DiscoveryNavigation(
          canGoBack:
              progress != null ||
              _controller.text.isNotEmpty ||
              pinnedSite != null ||
              _focusNode.hasFocus,
          onBack: _back,
          onFind: _focusSearch,
          child: CustomScrollView(
            controller: _scroll,
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            slivers: [
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(inset, 16, inset, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          if (progress != null)
                            IconButton(
                              tooltip: '返回搜索首页',
                              onPressed: _resetSearch,
                              icon: const Icon(Icons.arrow_back_rounded),
                            ),
                          Expanded(flex: 4, child: field),
                          if (app.config != null) const SizedBox(width: 8),
                          if (!narrow) ...scope,
                          if (narrow &&
                              app.config != null &&
                              pinnedSite == null)
                            IconButton(
                              tooltip: '选择搜索站点',
                              icon: const Icon(Icons.dns_outlined, size: 20),
                              onPressed: _chooseSite,
                            ),
                        ],
                      ),
                      if (narrow && pinnedSite != null) Row(children: scope),
                      if (_showSuggestionsPanel) ...[
                        const SizedBox(height: 8),
                        _SuggestionPanel(
                          suggestions: _suggestions,
                          onSelect: _search,
                        ),
                      ],
                      if (app.searchHistory.isNotEmpty &&
                          progress == null &&
                          !_showSuggestionsPanel) ...[
                        const SizedBox(height: 16),
                        Row(
                          children: [
                            Text('最近搜索', style: theme.textTheme.titleMedium),
                            const Spacer(),
                            TextButton.icon(
                              onPressed: app.clearSearchHistory,
                              icon: const Icon(
                                Icons.delete_sweep_outlined,
                                size: 18,
                              ),
                              label: const Text('清空'),
                            ),
                          ],
                        ),
                        Wrap(
                          spacing: 16,
                          runSpacing: 4,
                          children: [
                            for (final keyword in app.searchHistory.take(12))
                              InkWell(
                                onTap: () => _search(keyword),
                                borderRadius: BorderRadius.circular(8),
                                child: SizedBox(
                                  width:
                                      (maxWidth - inset * 2 + 16) /
                                          (narrow ? 2 : 3) -
                                      16,
                                  height: 48,
                                  child: Row(
                                    children: [
                                      Icon(
                                        Icons.history_rounded,
                                        size: 18,
                                        color: colors.onSurfaceVariant,
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          keyword,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.bodyMedium,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              if (progress != null)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(inset, 0, inset, 8),
                    child: _ProgressPanel(
                      progress: progress,
                      keyword: _controller.text.trim() == _keyword
                          ? ''
                          : _keyword,
                      visibleCount: visibleItems.length,
                      searching: _searching,
                      onStop: () => app.searchService.cancelActiveRound(
                        generation: progress.generation,
                      ),
                      selectedKey: _filterSourceKey,
                      hidden: hiddenCount,
                      onSelect: (key) => setState(() {
                        _filterSourceKey = key == _filterSourceKey ? null : key;
                      }),
                      clarity: baseVisibleItems.isEmpty
                          ? null
                          : _ClarityPicker(
                              compact:
                                  maxWidth < 920 ||
                                  MediaQuery.textScalerOf(context).scale(14) >
                                      16,
                              filter: _clarityFilter,
                              counts: clarityCounts,
                              onChanged: (value) =>
                                  setState(() => _clarityFilter = value),
                            ),
                    ),
                  ),
                ),
              if (app.config == null)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: EmptyState(
                    icon: Icons.playlist_add_rounded,
                    title: '导入配置后开始搜索',
                    message: 'MisaTV 不内置内容源，请先导入你自己的订阅',
                    action: FilledButton.icon(
                      onPressed: () => showImportConfigSheet(context),
                      icon: const Icon(Icons.add_rounded),
                      label: const Text('导入订阅'),
                    ),
                  ),
                )
              else if (progress == null &&
                  !_showSuggestionsPanel &&
                  app.searchHistory.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: EmptyState(
                    icon: pinnedSite == null
                        ? Icons.travel_explore_rounded
                        : Icons.push_pin_rounded,
                    title: pinnedSite == null
                        ? '一次搜索所有站点'
                        : '在 ${pinnedSite.displayName} 中搜索',
                    message: pinnedSite == null
                        ? '输入片名即可搜索，也可以用 @ 指定站点。'
                        : '输入片名，或用 @ 切换站点。',
                    action: TextButton.icon(
                      icon: const Icon(Icons.tune_rounded, size: 18),
                      onPressed: () => _showSearchHelp(context),
                      label: const Text('查看搜索语法'),
                    ),
                  ),
                )
              else if (progress == null)
                const SliverToBoxAdapter(child: SizedBox.shrink())
              else if (visibleItems.isEmpty && _searching)
                SliverPadding(
                  padding: EdgeInsets.symmetric(horizontal: inset),
                  sliver: layout.skeleton(context),
                )
              else if (visibleItems.isEmpty && !_searching)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: EmptyState(
                    icon: selectedSource?.status == 'error'
                        ? Icons.cloud_off_rounded
                        : Icons.search_off_rounded,
                    action: baseVisibleItems.isNotEmpty
                        ? TextButton(
                            onPressed: () => setState(
                              () => _clarityFilter = ClarityFilter.all,
                            ),
                            child: const Text('显示全部清晰度'),
                          )
                        : null,
                    title: baseVisibleItems.isNotEmpty
                        ? '此清晰度下没有结果'
                        : selectedSource?.status == 'error'
                        ? '这个源搜索失败'
                        : _filterSourceKey == null
                        ? '没有找到相关内容'
                        : '这个源没有返回结果',
                    message: baseVisibleItems.isNotEmpty
                        ? '选择其他清晰度，或查看全部结果。'
                        : selectedSource?.status == 'error'
                        ? (selectedSource!.error.isEmpty
                              ? '该源没有返回具体原因'
                              : selectedSource.error)
                        : _filterSourceKey == null
                        ? (hiddenCount > 0
                              ? _hiddenMessage(app, hiddenCount)
                              : '试试更短的关键词，或检查站点是否可用')
                        : '试试更短的关键词，或切换搜索站点。',
                  ),
                )
              else
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(inset, 4, inset, 12),
                  sliver: SliverGrid(
                    gridDelegate: layout.delegate,
                    delegate: SliverChildBuilderDelegate(
                      (context, index) {
                        final item = visibleItems[index];
                        return PosterCard(
                          // 搜索结果是流式返回并会在每次新结果到达后重新排序；
                          // 带稳定 key 才能让卡片跟着条目走，而不是按网格位置
                          // 复用 —— 否则封面会在结果更新时被换成别的片子、
                          // 重新加载时表现为整块空白。
                          key: ValueKey(_posterKey(item)),
                          item: item,
                          showSource: true,
                          captionHeight: layout.captionHeight,
                          badge: item.isFolder ? '分类' : '',
                          onSecondaryLongPress: () =>
                              app.requestSearch(item.name),
                          onShowSources: item.sameFromOtherSources > 0
                              ? () => _showVariants(item)
                              : null,
                          onTap: () async {
                            _hideSourceOverlay();
                            // 网盘型加固源（如「观影」）先给云盘目录，逐层
                            // 展开后才到资源列表，不能直接当详情打开。
                            if (item.isFolder) {
                              openFolderBrowse(context, item);
                              return;
                            }
                            if (await tryHandleSpiderAction(context, item)) {
                              return;
                            }
                            if (!context.mounted) return;
                            if (app.isDoubanSourceKey(item.sourceKey)) {
                              app.requestSearch(item.name);
                              return;
                            }
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => DetailPage(item: item),
                              ),
                            );
                          },
                        );
                      },
                      childCount: visibleItems.length,
                      // 结果重排时把已存在的卡片状态（已加载的封面等）
                      // 迁移到新位置，而不是按 index 重建。
                      findChildIndexCallback: (key) {
                        if (key is! ValueKey<String>) return null;
                        final index = visibleItems.indexWhere(
                          (item) => _posterKey(item) == key.value,
                        );
                        return index < 0 ? null : index;
                      },
                    ),
                  ),
                ),
              const SliverToBoxAdapter(child: SizedBox(height: 30)),
            ],
          ),
        );
      },
    );
  }
}

class _ProgressPanel extends StatelessWidget {
  const _ProgressPanel({
    required this.progress,
    required this.keyword,
    required this.visibleCount,
    required this.searching,
    required this.onStop,
    required this.selectedKey,
    required this.onSelect,
    this.hidden = 0,
    this.clarity,
  });
  final SearchProgress progress;
  final String keyword;
  final int visibleCount;
  final bool searching;
  final VoidCallback onStop;
  final String? selectedKey;
  final ValueChanged<String?> onSelect;

  /// 被内容过滤隐藏的条数。
  final int hidden;
  final Widget? clarity;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final errors =
        progress.perSource.where((s) => s.status == 'error').length -
        progress.skipped;
    final hitSources = [
      for (final source in progress.perSource)
        if (source.status == 'ok' && source.count > 0) source,
    ];
    final summary = [
      if (searching) '搜索中 ${progress.done}/${progress.total} 站',
      if (!searching && progress.total > 1)
        '已处理 ${progress.done}/${progress.total} 站',
      if (hitSources.length > 1) '${hitSources.length} 个站点命中',
      if (progress.skipped > 0) '跳过 ${progress.skipped} 站',
      if (errors > 0) '$errors 个站点出错',
      if (progress.filterSummary.isNotEmpty) progress.filterSummary,
      if (hidden > 0) '已隐藏 $hidden 条',
      if (progress.timedOut) '部分站点未返回',
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    keyword.isEmpty
                        ? '$visibleCount 条结果'
                        : '「$keyword」 · $visibleCount 条结果',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium,
                  ),
                  if (summary.isNotEmpty)
                    Text(
                      summary.join(' · '),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
            if (searching && progress.generation > 0)
              IconButton(
                tooltip: '停止搜索并保留结果',
                onPressed: onStop,
                icon: const Icon(Icons.stop_circle_outlined),
              ),
            ?clarity,
          ],
        ),
        if (searching) ...[
          const SizedBox(height: 8),
          LinearProgressIndicator(
            minHeight: 2,
            value: progress.total == 0 ? null : progress.done / progress.total,
          ),
        ],
        if (hitSources.length > 1 ||
            (selectedKey != null && hitSources.isNotEmpty))
          _FilterLine(
            title: '来源',
            hint: '只列出有结果的站点，点已选站点可查看全部',
            children: [
              _SourceChip(
                label: '全部 ${progress.aggregatedItems.length}',
                selected: selectedKey == null,
                onTap: () => onSelect(null),
              ),
              for (final source in hitSources)
                _SourceChip(
                  label: '${source.name} ${source.count}',
                  selected: selectedKey == source.key,
                  onTap: () => onSelect(source.key),
                ),
            ],
          ),
      ],
    );
  }
}

class _ClarityPicker extends StatelessWidget {
  const _ClarityPicker({
    required this.compact,
    required this.filter,
    required this.counts,
    required this.onChanged,
  });
  final bool compact;
  final ClarityFilter filter;
  final Map<ClarityFilter, int> counts;
  final ValueChanged<ClarityFilter> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    String label(ClarityFilter f) =>
        '${clarityFilterLabel(f)} ${counts[f] ?? 0}';
    if (compact) {
      return PopupMenuButton<ClarityFilter>(
        tooltip: '按清晰度筛选',
        initialValue: filter,
        onSelected: onChanged,
        itemBuilder: (_) => [
          for (final f in ClarityFilter.values)
            PopupMenuItem(
              key: ValueKey('clarity-filter-${f.name}'),
              value: f,
              child: Text(label(f)),
            ),
        ],
        child: SizedBox(
          height: 48,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                filter == ClarityFilter.all
                    ? '清晰度'
                    : clarityFilterLabel(filter),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: filter == ClarityFilter.all
                      ? theme.colorScheme.onSurfaceVariant
                      : AppTheme.accentForeground(theme.colorScheme),
                ),
              ),
              const Icon(Icons.expand_more_rounded, size: 18),
            ],
          ),
        ),
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Tooltip(
          message: '优先按实际分辨率筛选，无法判断的归入「未知」',
          child: Text(
            '清晰度',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(width: 12),
        for (final f in ClarityFilter.values)
          KeyedSubtree(
            key: ValueKey('clarity-filter-${f.name}'),
            child: _SourceChip(
              label: label(f),
              selected: filter == f,
              onTap: () => onChanged(f),
            ),
          ),
      ],
    );
  }
}

class _FilterLine extends StatelessWidget {
  const _FilterLine({
    required this.title,
    required this.hint,
    required this.children,
  });

  final String title;
  final String hint;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Tooltip(
          message: hint,
          child: Text(
            title,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: ScrollConfiguration(
            behavior: const MouseDragScrollBehavior(),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: children),
            ),
          ),
        ),
      ],
    );
  }
}

class _SourceChip extends StatelessWidget {
  const _SourceChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(
                    color: selected ? colors.primary : Colors.transparent,
                    width: 2,
                  ),
                ),
              ),
              child: Text(
                label,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected
                      ? AppTheme.accentForeground(colors)
                      : colors.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> _showSearchHelp(BuildContext context) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    title: const Text('搜索语法'),
    scrollable: true,
    content: const Text(
      '在片名后加空格，再输入筛选条件。\n\n'
      'year:2024　限定年份\n'
      'type:电影　限定类型\n'
      'area:大陆　限定地区\n'
      '-预告　排除关键词\n\n'
      '输入 @ 可选择站点。',
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('关闭'),
      ),
    ],
  ),
);

class _SearchSuggestion {
  const _SearchSuggestion({
    required this.text,
    required this.kind,
    required this.icon,
  });

  final String text;
  final String kind;
  final IconData icon;
}

/// 搜索框下方的联想列表：本地历史 / 收藏 / 最近观看即时出，豆瓣标题随后补。
class _SuggestionPanel extends StatelessWidget {
  const _SuggestionPanel({required this.suggestions, required this.onSelect});

  final List<_SearchSuggestion> suggestions;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return GlassPanel(
      padding: const EdgeInsets.symmetric(vertical: 4),
      borderRadius: 10,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final suggestion in suggestions)
            InkWell(
              onTap: () => onSelect(suggestion.text),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 14,
                ),
                child: Row(
                  children: [
                    Icon(
                      suggestion.icon,
                      size: 16,
                      color: theme.colorScheme.primary.withValues(alpha: 0.75),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        suggestion.text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      suggestion.kind,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 输入 `@` 时锚定在搜索框下方的小浮层：选一个源，或继续输入筛选源。
class _SourceAtPopup extends StatelessWidget {
  const _SourceAtPopup({
    required this.sites,
    required this.total,
    required this.filter,
    required this.selectedKey,
    required this.onSelect,
    required this.onClose,
  });

  final List<SourceBean> sites;
  final int total;
  final String filter;
  final String? selectedKey;
  final ValueChanged<SourceBean?> onSelect;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Material(
      color: colors.surfaceContainerHigh,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: colors.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListView.builder(
        // 软键盘显示时，标题和选项都可以滚动，避免最后几个站点落在键盘下面。
        primary: false,
        shrinkWrap: true,
        padding: const EdgeInsets.symmetric(vertical: 4),
        itemCount: 2 + sites.length,
        itemBuilder: (context, index) {
          if (index == 0) {
            return Padding(
              padding: const EdgeInsets.only(left: 16, right: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '选择搜索源',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall,
                    ),
                  ),
                  Text(
                    filter.isEmpty ? '$total 个源' : '${sites.length} / $total',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: onClose,
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
                ],
              ),
            );
          }
          if (sites.isEmpty) {
            return const Padding(
              padding: EdgeInsets.all(16),
              child: Text('没有匹配的站点，换个关键词试试'),
            );
          }
          if (index == 1) {
            return _SourceOption(
              icon: Icons.apps_rounded,
              title: '全部源',
              subtitle: '搜索所有可用站点',
              selected: selectedKey == null,
              selectedLabel: '当前',
              onTap: () => onSelect(null),
            );
          }
          final site = sites[index - 2];
          return _SourceOption(
            icon: Icons.dns_rounded,
            title: site.displayName,
            subtitle: '${site.kindLabel} · ${site.key}',
            selected: selectedKey == site.key,
            onTap: () => onSelect(site),
          );
        },
      ),
    );
  }
}

class _SourceOption extends StatelessWidget {
  const _SourceOption({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
    this.selectedLabel = '已置顶',
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;
  final String selectedLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        child: Row(
          children: [
            Icon(
              icon,
              size: 18,
              color: selected
                  ? theme.colorScheme.primary
                  : theme.colorScheme.onSurface.withValues(alpha: 0.72),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.65,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (selected) ...[
              const SizedBox(width: 8),
              Text(
                selectedLabel,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.check_circle_rounded,
                size: 18,
                color: theme.colorScheme.primary,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
