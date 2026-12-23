import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../app.dart';
import '../../core/app_variant.dart';
import '../../models/site_config.dart';
import '../../models/user_data.dart';
import '../../models/vod.dart';
import '../../services/artwork/artwork_service.dart';
import '../../services/discover/discover_models.dart';
import '../../services/home_cache.dart';
import '../../services/jar_spider/spider_failure.dart';
import '../../state/app_state.dart';
import '../widgets/mouse_drag_scroll.dart';
import '../widgets/poster_image.dart';
import '../widgets/repo_picker.dart';
import 'focus_memory.dart';
import 'hero_title_style.dart';
import 'immersive_category_page.dart';
import 'immersive_metrics.dart';
import 'immersive_picker.dart';
import 'immersive_widgets.dart';
import 'tv_assist_page.dart';

/// 最近观看与播放队列优先；首次使用时展示片库推荐。
class ImmersiveHomePage extends StatefulWidget {
  const ImmersiveHomePage({
    super.key,
    this.railExpanded = false,
    this.playFocus,
    this.railFocus,
    this.onRecommendations,
  });

  final FocusNode? playFocus;
  final FocusNode? railFocus;
  final ValueChanged<List<VodItem>>? onRecommendations;

  final bool railExpanded;

  @override
  State<ImmersiveHomePage> createState() => _ImmersiveHomePageState();
}

class _ImmersiveHomePageState extends State<ImmersiveHomePage> {
  int _generation = 0;
  final ScrollController _queueController = ScrollController();
  final FocusNode _detailsFocus = FocusNode(
    debugLabel: 'immersive-home-details',
  );
  final FocusNode _localPlayFocus = FocusNode(
    debugLabel: 'immersive-home-play',
  );
  FocusNode get _playFocus => widget.playFocus ?? _localPlayFocus;
  String _siteKey = '__init__';
  String _profileId = '__init__';
  String _viewerKey = '';
  bool _loading = true;
  String? _error;
  List<ImmersiveHeroItem> _hero = const [];
  List<({String title, List<_HomeEntry> items})> _shelves = const [];
  List<SortClass> _classes = const [];
  SourceBean? _site;
  int _total = 0;

  /// 焦点记忆：从详情页返回时恢复到刚才那张卡片，而不是跳回第一张。
  ///
  /// 这里不需要 onChanged 刷新界面：高亮由每张卡自己 setState，
  /// 外层只要在数据变化时调用 [_syncFocusKeys] 维护 key 集合即可。
  final FocusMemory _focusMemory = FocusMemory();

  /// `货架下标:条目下标` → FocusNode。按内容 key 缓存，列表刷新后复用同一节点。
  final Map<String, FocusNode> _focusNodes = {};

  /// 首页整体的键盘 / 遥控器焦点入口：方向键在货架之间移动。
  final FocusNode _rootFocus = FocusNode(debugLabel: 'immersive-home');

  /// 仓库 / 订阅切换按钮的焦点节点（TV 方向键可达）。
  final FocusNode _repoFocus = FocusNode(debugLabel: 'immersive-repo');

  @override
  void initState() {
    super.initState();
  }

  @override
  void dispose() {
    for (final node in _focusNodes.values) {
      node.dispose();
    }
    _focusNodes.clear();
    _rootFocus.dispose();
    _queueController.dispose();
    _detailsFocus.dispose();
    _localPlayFocus.dispose();
    _repoFocus.dispose();
    super.dispose();
  }

  /// 取（或建）某个卡片的焦点节点。
  FocusNode _focusNodeFor(String key) => _focusNodes.putIfAbsent(
    key,
    () => FocusNode(debugLabel: 'immersive-card-$key'),
  );

  /// 卡片 key 用「货架标题 + 条目 + 序号」而不是纯下标：
  /// 「继续观看」插到最前面时，其它货架的下标会整体后移，
  /// 纯下标会让焦点记忆指向另一张卡。
  String _shelfKey(int shelfIndex, int itemIndex) {
    final shelf = _shelves[shelfIndex];
    final entry = shelf.items[itemIndex];
    final id = entry.item?.id ?? entry.fallback;
    return '${shelf.title}|${entry.title}|$id|$itemIndex';
  }

  /// 货架内容变化后：同步有效 key，释放已消失卡片的节点。
  void _syncFocusKeys() {
    widget.onRecommendations?.call([
      for (final shelf in _shelves)
        for (final entry in shelf.items)
          if (!entry.resume && entry.item != null) entry.item!,
    ]);
    final keys = <String>[
      for (var s = 0; s < _shelves.length; s++)
        for (var i = 0; i < _shelves[s].items.length; i++) _shelfKey(s, i),
      for (var i = 0; i < _classes.length; i++) 'cls:$i',
    ];
    final removed = _focusMemory.syncKeys(keys);
    for (final key in removed) {
      final node = _focusNodes.remove(key);
      // 等旧卡片先卸载再释放节点，避免 Focus 还在树上时节点已 dispose。
      if (node != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => node.dispose());
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context);
    final key = app.activeSiteKey ?? '';
    final profileId = app.activeProfileId ?? '';
    final viewerKey = app.activeMemberKey;
    if (viewerKey == _viewerKey && key == _siteKey && profileId == _profileId) {
      return;
    }
    final switched = viewerKey != _viewerKey && _viewerKey.isNotEmpty;
    _viewerKey = viewerKey;
    _siteKey = key;
    _profileId = profileId;
    // 在同一帧清空旧档案内容，旧请求也不能在切换后写回。
    unawaited(_load(force: switched));
  }

  Future<void> _load({bool force = false}) async {
    final app = AppScope.of(context);
    final site = app.activeSite;
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
      _hero = const [];
      _shelves = const [];
      _classes = const [];
      _site = null;
      _total = 0;
    });
    _syncFocusKeys();
    if (site == null) {
      setState(() => _loading = false);
      return;
    }
    // JAR 源冷启动要十几秒到几分钟：先把上次成功的首页内容顶上，后台照常请求。
    // 手动点「刷新」时跳过读缓存，但仍会写盘。
    // 缓存键带上当前成员：同一订阅下的成人/儿童不共用首页快照。
    final cacheKey = site.isJarSpider
        ? homeCacheKey(
            profileId: '${app.activeProfileId ?? ''}#${app.activeMemberKey}',
            site: site,
          )
        : null;
    if (cacheKey != null && !force) {
      final text = await homeCacheRead(cacheKey);
      if (!mounted || generation != _generation) return;
      final cached = text == null
          ? null
          : decodeHomeCache(
              text,
              nowMs: DateTime.now().millisecondsSinceEpoch,
            )?.result;
      if (cached != null && cached.items.isNotEmpty) {
        // 缓存内容同样先过档案判定，旧快照不能绕过儿童限制。
        final items = cached.items
            .where((item) => app.familyAllowsVod(item, surface: 'recommend'))
            .toList(growable: false);
        if (items.isNotEmpty) {
          setState(() {
            _loading = false;
            _site = site;
            _total = items.length;
            _classes = [
              for (final cls in cached.classes)
                if (cls.id.trim().isNotEmpty && cls.name.trim().isNotEmpty) cls,
            ];
            _hero = [
              for (final item in items.take(6)) _heroItemOf(item, site, app),
            ];
            _shelves = [
              (
                title: '当前源 · 热门',
                items: [
                  for (final item in items.take(24)) _entryOf(item, site),
                ],
              ),
            ];
          });
          _syncFocusKeys();
          _restoreFocusSoon();
          unawaited(
            _loadHeroInfo([
              for (final item in items.take(6))
                (title: item.name, year: item.year),
            ]),
          );
          await _loadContinueWatching(app);
        }
      }
    }
    try {
      if (!mounted || generation != _generation) return;
      final data = await app.sourceService.home(site);
      if (!mounted || generation != _generation) return;
      final fetched = data.items;
      // 首页推荐与普通首页共用同一份档案判定；受限档案先过滤再渲染。
      final items = fetched
          .where((item) => app.familyAllowsVod(item, surface: 'recommend'))
          .toList(growable: false);
      _total = items.length;
      // 缓存渲染出来的「继续观看」货架要留着；分类货架是缓存里没有的，
      // 由下面的 _loadCategoryShelves 重新拉。
      final keepWatching = _shelves
          .where((shelf) => shelf.title == '继续观看')
          .toList();
      setState(() {
        _loading = false;
        _site = site;
        _classes = [
          for (final cls in data.classes)
            if (cls.id.trim().isNotEmpty && cls.name.trim().isNotEmpty) cls,
        ];
        _hero = [
          for (final item in items.take(6)) _heroItemOf(item, site, app),
        ];
        _shelves = [
          ...keepWatching,
          if (items.isNotEmpty)
            (
              title: '当前源 · 热门',
              items: [for (final item in items.take(24)) _entryOf(item, site)],
            ),
        ];
      });
      _syncFocusKeys();
      if (items.isNotEmpty) _restoreFocusSoon();
      // 受限档案的过滤结果不写回缓存：缓存写入按成员隔离，但只保存
      // 未裁剪的同一份数据，避免不同档案互相覆盖成对方的可见集合。
      if (cacheKey != null &&
          items.isNotEmpty &&
          items.length == fetched.length) {
        unawaited(
          homeCacheWrite(
            cacheKey,
            encodeHomeCache(
              data,
              savedAtMs: DateTime.now().millisecondsSinceEpoch,
            ),
          ),
        );
      }
      if (items.isEmpty) {
        await _loadDoubanFallback(app, generation);
        if (!mounted || generation != _generation) return;
        await _loadContinueWatching(app);
        return;
      }
      // Hero 标题字体要按类型 / 国家选择：豆瓣元数据异步补全，
      // 到了再替换对应条目，不阻塞首屏。
      unawaited(
        _loadHeroInfo([
          for (final item in items.take(6)) (title: item.name, year: item.year),
        ]),
      );
      unawaited(_loadCategoryShelves(app, site, data.classes, generation));
    } catch (e) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        _error = classifySpiderFailure(e).message;
      });
    }
    if (mounted) await _loadContinueWatching(app);
  }

  Future<void> _loadContinueWatching(AppState app) async {
    final map = <String, HistoryItem>{};
    for (final item in app.history.where(app.familyAllowsHistory).take(12)) {
      map.putIfAbsent(item.key, () => item);
    }
    if (!mounted) return;
    if (map.isEmpty) {
      // 过滤后为空时必须撤掉上一档案留下的「继续观看」货架，
      // 否则切到儿童档案后仍能看到成人标题与海报。
      if (_shelves.any((shelf) => shelf.title == '继续观看')) {
        setState(() {
          _shelves = [..._shelves.where((shelf) => shelf.title != '继续观看')];
        });
        _syncFocusKeys();
      }
      return;
    }
    final entries = <_HomeEntry>[
      for (final item in map.values)
        _HomeEntry(
          title: item.name,
          year: '',
          subtitle: item.episodeName.isEmpty
              ? item.sourceName
              : item.episodeName,
          fallback: item.pic,
          badge: item.positionMs > 0 ? immersivePosition(item.positionMs) : '',
          duration: item.durationMs > 0
              ? immersivePosition(item.durationMs)
              : '',
          progress: item.progress,
          resume: true,
          item: VodItem(
            id: item.detailLookupId,
            name: item.name,
            pic: item.pic,
            sourceKey: item.sourceKey,
            sourceName: item.sourceName,
            remarks: item.remarks,
          ),
        ),
    ];
    setState(() {
      _shelves = [
        (title: '继续观看', items: entries),
        // 缓存路径已经插过一次：先去掉旧的，避免刷新后出现两个「继续观看」。
        ..._shelves.where((shelf) => shelf.title != '继续观看'),
      ];
    });
    _syncFocusKeys();
  }

  Future<void> _loadCategoryShelves(
    AppState app,
    SourceBean site,
    List<SortClass> classes,
    int generation,
  ) async {
    final picked = classes
        .where((cls) => cls.id.trim().isNotEmpty && cls.name.trim().isNotEmpty)
        .take(2)
        .toList();
    for (final cls in picked) {
      // 同一分类只挂一个货架：连点「刷新」时上一轮追加的货架可能还在。
      if (_shelves.any((shelf) => shelf.title == cls.name)) continue;
      try {
        final result = await app.sourceService.category(
          site,
          cls.id,
          '1',
          const {},
        );
        if (!mounted || generation != _generation) return;
        final items = result.items
            .where((item) => app.familyAllowsVod(item, surface: 'recommend'))
            .take(20)
            .toList(growable: false);
        if (items.isEmpty) continue;
        setState(() {
          _shelves = [
            ..._shelves,
            (
              title: cls.name,
              items: [for (final item in items) _entryOf(item, site)],
            ),
          ];
        });
        _syncFocusKeys();
      } catch (_) {
        // 单个分类失败不影响其它货架
      }
    }
  }

  Future<void> _loadDoubanFallback(AppState app, int generation) async {
    try {
      final sections = await app.discoverService.loadSections();
      if (!mounted || generation != _generation) return;
      _classes = const [];
      if (app.familyRestrictedActive) {
        // 外部推荐没有可信分级，受限档案不展示，避免未知内容默认放开。
        setState(() => _loading = false);
        return;
      }
      final filled = [
        for (final s in sections)
          if (s.items.any((it) => !app.contentFilter.matches(it.title))) s,
      ];
      if (filled.isEmpty) return;
      final heroSource = filled.first.items
          .where((item) => !app.contentFilter.matches(item.title))
          .take(6)
          .toList(growable: false);
      setState(() {
        _hero = [
          for (final item in heroSource)
            ImmersiveHeroItem(
              title: item.title,
              year: item.year?.toString() ?? '',
              subtitle: '豆瓣推荐 · 全源搜索',
              fallback: item.posterUrl,
              actionLabel: '搜索片源',
              onTap: () => app.requestSearch(item.title),
            ),
        ];
        _shelves = [
          for (final section in filled.take(4))
            (
              title: section.title,
              items: [
                for (final item
                    in section.items
                        .where((item) => !app.contentFilter.matches(item.title))
                        .take(20))
                  _HomeEntry(
                    title: item.title,
                    year: item.year?.toString() ?? '',
                    subtitle: item.mediaType == 'tv' ? '剧集' : '电影',
                    fallback: item.posterUrl,
                  ),
              ],
            ),
        ];
        _loading = false;
      });
      unawaited(
        _loadHeroInfo([
          for (final item in heroSource)
            (title: item.title, year: item.year?.toString() ?? ''),
        ]),
      );
      // 列表内容变了：同步焦点 key（释放已消失卡片的节点），
      // 数据到位后再恢复上次位置，否则此时节点还不存在。
      if (mounted) {
        _syncFocusKeys();
        _restoreFocusSoon();
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  /// 等一帧再恢复焦点：卡片要先进树，FocusNode 才能被 requestFocus。
  ///
  /// 不用「第一张卡」兜底：首页首屏是整屏 Hero，强行聚焦屏幕外的卡片
  /// 会让用户按回车打开一个看不见的条目。没有记忆时把焦点留给顶部 Tab。
  void _restoreFocusSoon() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final target = _focusMemory.restoreTarget();
      if (target == null) return;
      final node = _focusNodes[target];
      if (node == null || !node.canRequestFocus) return;
      final context = node.context;
      if (context != null) {
        unawaited(
          Scrollable.ensureVisible(
            context,
            alignment: 0.5,
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
          ),
        );
      }
      node.requestFocus();
    });
  }

  ImmersiveHeroItem _heroItemOf(
    VodItem item,
    SourceBean site,
    AppState app, {
    DoubanInfo? info,
  }) {
    final history = app.historyFor(item.sourceKey, item.id);
    final canResume = history != null && history.positionMs > 0;
    return ImmersiveHeroItem(
      title: item.name,
      year: _validYear(item.year) ? item.year : '',
      subtitle: _heroSubtitle(item, site),
      description: _heroDescription(item),
      fallback: item.cleanPic,
      originalTitle: info?.originalTitle ?? '',
      // 豆瓣没命中时用资源站的 type / area 兜底，避免所有中文标题都落到同一种字体。
      genres: (info?.genres.isNotEmpty ?? false)
          ? info!.genres
          : splitMetaHints(item.type),
      countries: (info?.countries.isNotEmpty ?? false)
          ? info!.countries
          : splitMetaHints(item.area),
      actionLabel: canResume ? '继续播放' : '查看详情',
      onTap: () => openImmersiveItem(context, item, autoPlay: canResume),
      // 次按钮：有历史时给「从头播放」，否则给「全源搜索」——
      // 大屏上最常见的两个后续动作不必再进详情页找。
      secondaryLabel: canResume ? '从头播放' : '全源搜索',
      onSecondaryTap: canResume
          ? () => openImmersiveItem(
              context,
              item,
              autoPlay: true,
              fromStart: true,
            )
          : () => app.requestSearch(item.name),
    );
  }

  /// 按片名补全 Hero 的豆瓣元数据（原名 / 类型 / 国家）。
  Future<void> _loadHeroInfo(
    List<({String title, String year})> entries,
  ) async {
    final app = AppScope.of(context);
    if (app.history.any(app.familyAllowsHistory)) return;
    final generation = _generation;
    for (final entry in entries) {
      final name = entry.title.trim();
      if (name.isEmpty) continue;
      // 资源站片名常带「第二季」「中配版」「2024」等后缀，豆瓣搜不到时
      // 换清洗后的候选再试，尽量让 Hero 拿到类型 / 国家。
      DoubanInfo? info;
      for (final candidate in ArtworkService.titleCandidates(name).take(3)) {
        try {
          info = await app.discoverService.loadInfo(
            candidate,
            year: entry.year,
          );
        } catch (_) {
          info = null;
        }
        if (!mounted || generation != _generation) return;
        if (info != null) break;
      }
      if (!mounted || info == null) continue;
      final meta = info;
      if (meta.originalTitle.isEmpty &&
          meta.genres.isEmpty &&
          meta.countries.isEmpty) {
        continue;
      }
      setState(() {
        _hero = [
          for (final hero in _hero)
            if (hero.title == name)
              hero.copyWith(
                originalTitle: meta.originalTitle.isNotEmpty
                    ? meta.originalTitle
                    : hero.originalTitle,
                genres: meta.genres.isNotEmpty ? meta.genres : hero.genres,
                countries: meta.countries.isNotEmpty
                    ? meta.countries
                    : hero.countries,
              )
            else
              hero,
        ];
      });
    }
  }

  String _heroSubtitle(VodItem item, SourceBean site) {
    final parts = <String>[
      if (item.type.isNotEmpty && item.type != item.remarks) item.type,
      site.displayName,
    ];
    return parts.join(' · ');
  }

  String _heroDescription(VodItem item) {
    final remarks = item.remarks.trim();
    if (remarks.isEmpty) return '';
    // 「国剧」「电影」这类短标签已经在副标题里，不重复占一行。
    if (remarks.length <= 4 && !remarks.contains(RegExp(r'\d'))) return '';
    return remarks;
  }

  bool _validYear(String raw) {
    final value = int.tryParse(raw.trim());
    return value != null && value >= 1900 && value <= 2100;
  }

  _HomeEntry _entryOf(VodItem item, SourceBean site) => _HomeEntry(
    title: item.name,
    year: item.year,
    subtitle: item.remarks.isEmpty ? site.displayName : item.remarks,
    fallback: item.cleanPic,
    headers: item.picHeaders,
    item: item,
  );

  void _open(_HomeEntry entry, {bool? autoPlay, bool fromStart = false}) {
    final item = entry.item;
    if (item != null) {
      // 网盘型加固源先在首页返回云盘目录，需要逐层展开而不是进详情。
      if (item.isFolder) {
        final app = AppScope.of(context);
        final site =
            app.siteByKey(item.sourceKey) ??
            (item.sourceKey.isEmpty ? app.activeSite : null);
        if (site == null) return;
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => ImmersiveCategoryPage(
              site: site,
              sortClass: SortClass(id: item.id, name: item.name),
            ),
          ),
        );
        return;
      }
      openImmersiveItem(
        context,
        item,
        autoPlay: autoPlay ?? entry.resume,
        fromStart: fromStart,
      );
      return;
    }
    AppScope.of(context).requestSearch(entry.title);
  }

  /// 继续观看卡的上下文菜单：继续 / 从头 / 详情。
  void _showEntryMenu(_HomeEntry entry) {
    if (entry.item == null) return;
    showImmersiveActionMenu(
      context,
      title: entry.title,
      actions: [
        (
          icon: Icons.play_arrow_rounded,
          label: '继续播放',
          onTap: () => _open(entry, autoPlay: true),
        ),
        (
          icon: Icons.replay_rounded,
          label: '从头播放',
          onTap: () => _open(entry, autoPlay: true, fromStart: true),
        ),
        (
          icon: Icons.info_outline_rounded,
          label: '查看详情',
          onTap: () => _open(entry, autoPlay: false),
        ),
      ],
    );
  }

  void _openCategory(SortClass cls) {
    final site = _site ?? AppScope.of(context).activeSite;
    if (site == null) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ImmersiveCategoryPage(site: site, sortClass: cls),
      ),
    );
  }

  Widget _resumeSection(BuildContext context, ImmersiveMetrics m, int shelf) {
    final items = _shelves[shelf].items;
    final entry = items.first;
    final theme = Theme.of(context);
    final tight = m.size.height < 640 || m.size.width < 1100;
    final height = (m.size.height * .47).clamp(224.0, 490.0);
    final inset = tight ? 18.0 : 28.0;
    final rail = widget.railExpanded && m.useRail
        ? m.railExpandedWidth - m.railCollapsedWidth
        : 0.0;
    final split = m.size.width - m.contentLeft - m.gutter * 2 - rail >= 590;
    final pair = items.length == 3;
    final rowHeight = height / (height < 285 || pair ? 2 : 3);
    FocusNode queueFocus(int index) => _focusNodeFor(_shelfKey(shelf, index));
    void focus(FocusNode target) {
      target.requestFocus();
      if (target.context != null) {
        unawaited(
          Scrollable.ensureVisible(
            target.context!,
            duration: const Duration(milliseconds: 160),
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          ),
        );
      }
    }

    final feature = ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Stack(
        fit: StackFit.expand,
        children: [
          ImmersiveBackdrop(
            title: entry.title,
            fallback: entry.fallback,
            allowPoster: true,
            scrim: true,
          ),
          Padding(
            padding: EdgeInsets.all(inset),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Flexible(
                  child: Text(
                    entry.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.displaySmall?.copyWith(
                      color: Colors.white,
                      fontSize: tight ? 31 : 42,
                      height: 1.16,
                      fontWeight: FontWeight.w700,
                      shadows: const [
                        Shadow(color: Colors.black87, blurRadius: 12),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  [
                    entry.subtitle,
                    entry.badge,
                    if (entry.duration.isNotEmpty) '/ ${entry.duration}',
                  ].where((e) => e.isNotEmpty).join('  '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: Colors.white,
                  ),
                ),
                SizedBox(height: tight ? 14 : 20),
                Row(
                  children: [
                    Flexible(
                      flex: 6,
                      child: ImmersiveAction(
                        label: '继续播放',
                        icon: Icons.play_arrow_rounded,
                        focusNode: _playFocus,
                        whitePrimary: true,
                        onTap: () => _open(entry),
                        onMenu: () => _showEntryMenu(entry),
                        onHorizontalStep: (dir) {
                          if (dir < 0 && widget.railFocus == null) return false;
                          focus(dir < 0 ? widget.railFocus! : _detailsFocus);
                          return true;
                        },
                      ),
                    ),
                    const SizedBox(width: 12),
                    Flexible(
                      flex: 5,
                      child: ImmersiveAction(
                        label: '详情',
                        icon: Icons.info_outline_rounded,
                        primary: false,
                        focusNode: _detailsFocus,
                        onTap: () => _open(entry, autoPlay: false),
                        onMenu: () => _showEntryMenu(entry),
                        onHorizontalStep: (dir) {
                          if (dir < 0) {
                            focus(_playFocus);
                            return true;
                          }
                          if (!split || items.length < 2) return false;
                          // 队列可能已滚到末尾，第一项不在树内，重入时优先恢复原卡。
                          final last = _focusNodes[_focusMemory.lastFocused];
                          final visible = _queueController.hasClients
                              ? (_queueController.offset / rowHeight).round() +
                                    1
                              : 1;
                          focus(
                            last?.context != null &&
                                    _focusMemory.lastFocused!.startsWith(
                                      '继续观看|',
                                    )
                                ? last!
                                : queueFocus(
                                    visible.clamp(1, items.length - 1),
                                  ),
                          );
                          return true;
                        },
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (entry.progress > 0)
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: LinearProgressIndicator(
                value: entry.progress,
                backgroundColor: Colors.white24,
                color: theme.colorScheme.primary,
              ),
            ),
        ],
      ),
    );
    Widget queueRow(int index) {
      final next = items[index];
      return Focus(
        skipTraversal: true,
        canRequestFocus: false,
        onKeyEvent: (_, event) {
          if (!split || event is KeyUpEvent) return KeyEventResult.ignored;
          if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
            focus(_detailsFocus);
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: ImmersiveFocusable(
          focusNode: queueFocus(index),
          onFocusChange: (active) {
            if (active) _focusMemory.remember(_shelfKey(shelf, index));
          },
          onTap: () => _open(next),
          onLongPress: () => _showEntryMenu(next),
          onSecondaryTap: () => _showEntryMenu(next),
          builder: (context, active) => Container(
            padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 6),
            decoration: BoxDecoration(
              color: active ? Colors.white : null,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: tight
                      ? 88
                      : pair
                      ? 154
                      : 122,
                  child: AspectRatio(
                    aspectRatio: 1.56,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(5),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          PosterImage(
                            name: next.title,
                            year: next.year,
                            sources: [(next.fallback, next.headers)],
                            placeholder: const ColoredBox(
                              color: Color(0xFF252932),
                              child: Icon(
                                Icons.movie_outlined,
                                color: Colors.white54,
                              ),
                            ),
                          ),
                          if (next.progress > 0)
                            Positioned(
                              bottom: 0,
                              left: 0,
                              right: 0,
                              child: LinearProgressIndicator(
                                value: next.progress,
                                color: theme.colorScheme.primary,
                                backgroundColor: Colors.black38,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                SizedBox(width: tight ? 10 : 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Flexible(
                        child: Text(
                          next.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontSize: tight ? 16 : 19,
                            fontWeight: FontWeight.w600,
                            color: active ? Colors.black : Colors.white,
                          ),
                        ),
                      ),
                      const SizedBox(height: 5),
                      Flexible(
                        child: Text(
                          [
                            next.subtitle,
                            next.badge,
                          ].where((e) => e.isNotEmpty).join('   '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: active ? Colors.black87 : Colors.white70,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(
        m.gutter,
        m.contentTop,
        m.gutter + rail,
        tight ? 18 : 30,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '继续观看',
            style: theme.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          SizedBox(height: tight ? 10 : 18),
          SizedBox(
            height: height,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(flex: 61, child: feature),
                if (split && items.length > 1) ...[
                  SizedBox(width: tight ? 14 : 24),
                  Expanded(
                    flex: 39,
                    child: ListView.builder(
                      primary: false,
                      controller: _queueController,
                      padding: EdgeInsets.zero,
                      itemCount: items.length - 1,
                      itemExtent: rowHeight,
                      itemBuilder: (context, i) => queueRow(i + 1),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (!split && items.length > 1)
            SizedBox(
              height: 98,
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                itemExtent: 270,
                itemCount: items.length - 1,
                itemBuilder: (context, i) => queueRow(i + 1),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildShelf(BuildContext context, int shelfIndex) {
    final m = ImmersiveMetrics.of(context);
    final shelf = _shelves[shelfIndex];
    final watched = _shelves
        .where((s) => s.title == '继续观看')
        .expand((s) => s.items)
        .map((e) => (e.item?.sourceKey, e.item?.id))
        .toSet();
    final indices = List.generate(shelf.items.length, (i) => i);
    bool recent(int i) {
      final item = shelf.items[i].item;
      return item != null && watched.contains((item.sourceKey, item.id));
    }

    // 已经出现在续看区的作品仍可从片库打开，优先把首屏让给其他影片。
    final order = [
      ...indices.where((i) => !recent(i)),
      ...indices.where(recent),
    ];
    return Padding(
      padding: EdgeInsets.fromLTRB(m.gutter, 0, m.gutter, 0),
      child: ImmersiveShelf(
        title: shelf.title == '当前源 · 热门' ? '片库推荐' : shelf.title,
        itemCount: shelf.items.length,
        height: m.shelfHeight,
        itemBuilder: (context, position) {
          final index = order[position];
          final entry = shelf.items[index];
          final key = _shelfKey(shelfIndex, index);
          void open() {
            // 记住位置：从详情页返回时恢复到这里。
            _focusMemory.remember(key);
            _open(entry);
          }

          return ImmersiveCard(
            title: entry.title,
            year: entry.year,
            subtitle: entry.subtitle,
            fallback: entry.fallback,
            historyPoster: entry.resume,
            imageHeaders: entry.headers,
            badge: entry.badge,
            progress: entry.progress,
            showText: false,
            width: m.shelfCardWidth,
            focusNode: _focusNodeFor(key),
            onFocus: () => _focusMemory.remember(key),
            onTap: open,
            onLongPress: entry.resume ? () => _showEntryMenu(entry) : null,
            onSecondaryTap: entry.resume ? () => _showEntryMenu(entry) : null,
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final theme = Theme.of(context);
    // 首排优先展示续看，否则先给海报，切换源与分类入口紧随其后。
    final m = ImmersiveMetrics.of(context);

    final continueShelf = _shelves.indexWhere((shelf) => shelf.title == '继续观看');
    final firstShelf = _shelves.indexWhere((shelf) => shelf.title != '继续观看');

    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(
        child: ImmersiveEmpty(
          title: '首页加载失败',
          message: _error!,
          action: FilledButton.tonal(onPressed: _load, child: const Text('重试')),
        ),
      );
    }
    if (_hero.isEmpty && continueShelf < 0) {
      return Center(
        child: ImmersiveEmpty(
          title: '当前源没有内容',
          message: app.activeSite == null
              ? '先在设置里导入订阅，或用手机协助让手机提交订阅地址'
              : '请选择其他内容源，或到搜索页检索',
          action: app.activeSite == null
              ? FilledButton.icon(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const TvAssistHostPage(),
                    ),
                  ),
                  icon: const Icon(Icons.phone_iphone_rounded),
                  label: const Text('手机协助导入'),
                )
              : null,
        ),
      );
    }

    // 焦点容器把方向键交给 Flutter 的焦点树遍历（按几何顺序在货架间移动），
    // 并开启自动滚动：焦点走到视口外的卡片时，外层 Scrollable 会跟随滚动。
    // 这比自己算网格更稳（货架是横向滚动 + 多个分架的混合布局）。
    return Focus(
      focusNode: _rootFocus,
      // 只作为货架卡片的焦点容器，本身不参与遍历，避免方向键停在空白节点。
      canRequestFocus: false,
      skipTraversal: true,
      child: ScrollConfiguration(
        behavior: const MouseDragScrollBehavior(),
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 44),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (continueShelf >= 0)
                _resumeSection(context, m, continueShelf)
              else
                ImmersiveHero(
                  items: _hero,
                  railExpanded: widget.railExpanded,
                  height: m.heroHeight,
                  // TV 推荐位不自行跳页；桌面大屏保留缓慢轮播，鼠标 / 焦点
                  // 进入主按钮时自动暂停。
                  autoRotate: !kMisaTv,
                ),
              if (firstShelf >= 0) ...[
                _buildShelf(context, firstShelf),
                const SizedBox(height: 8),
              ],
              Padding(
                padding: EdgeInsets.fromLTRB(m.gutter, 4, m.gutter, 0),
                child: Row(
                  children: [
                    if (!m.compact) ...[
                      Text(
                        '片库',
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(width: 20),
                    ],
                    TextButton.icon(
                      focusNode: _repoFocus,
                      onPressed: () => showImmersiveRepoPicker(context),
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                      ),
                      icon: Icon(
                        Icons.account_tree_rounded,
                        size: 18,
                        color: Colors.white.withValues(alpha: 0.72),
                      ),
                      label: Text(
                        '仓库',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: TextButton.icon(
                        onPressed: () async {
                          final key = await showImmersivePicker<String>(
                            context,
                            title: '切换源',
                            options: [
                              for (final site in app.usableSites)
                                (label: site.displayName, value: site.key),
                            ],
                            selected: app.activeSiteKey,
                          );
                          if (key != null) app.setActiveSite(key);
                        },
                        style: TextButton.styleFrom(
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                        ),
                        icon: Icon(
                          Icons.tune_rounded,
                          size: 18,
                          color: Colors.white.withValues(alpha: 0.72),
                        ),
                        label: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: m.compact ? 140 : 320,
                          ),
                          child: Text(
                            app.activeSite?.displayName ?? '选择源',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const Spacer(),
                    if (!m.compact && _total > 0)
                      Text(
                        '共 $_total 部',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: Colors.white.withValues(alpha: 0.42),
                        ),
                      ),
                    IconButton(
                      tooltip: '刷新',
                      onPressed: () => _load(force: true),
                      icon: Icon(
                        Icons.refresh_rounded,
                        color: Colors.white.withValues(alpha: 0.52),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              if (_classes.isNotEmpty) ...[
                SizedBox(
                  height: 54,
                  child: ScrollConfiguration(
                    behavior: const MouseDragScrollBehavior(),
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      padding: EdgeInsets.symmetric(horizontal: m.gutter),
                      itemCount: _classes.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 10),
                      itemBuilder: (context, index) {
                        final key = 'cls:$index';
                        return _CategoryChip(
                          label: _classes[index].name,
                          focusNode: _focusNodeFor(key),
                          onFocus: () => _focusMemory.remember(key),
                          onTap: () => _openCategory(_classes[index]),
                        );
                      },
                    ),
                  ),
                ),
                const SizedBox(height: 26),
              ],
              for (
                var shelfIndex = 0;
                shelfIndex < _shelves.length;
                shelfIndex++
              ) ...[
                if (shelfIndex != firstShelf &&
                    shelfIndex != continueShelf) ...[
                  _buildShelf(context, shelfIndex),
                  const SizedBox(height: 30),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _CategoryChip extends StatelessWidget {
  const _CategoryChip({
    required this.label,
    required this.onTap,
    this.focusNode,
    this.onFocus,
  });

  final String label;
  final VoidCallback onTap;
  final FocusNode? focusNode;
  final VoidCallback? onFocus;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ImmersiveFocusable(
      focusNode: focusNode,
      onTap: onTap,
      onFocusChange: (focused) {
        if (focused) onFocus?.call();
      },
      builder: (context, active) => AnimatedScale(
        scale: active ? 1.045 : 1,
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          decoration: BoxDecoration(
            color: active
                ? theme.colorScheme.primary.withValues(alpha: 0.18)
                : Colors.white.withValues(alpha: 0.07),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: active
                  ? theme.colorScheme.primary
                  : Colors.white.withValues(alpha: 0.08),
              width: active ? 1.5 : 1,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: Colors.white.withValues(alpha: active ? 1 : 0.78),
                ),
              ),
              const SizedBox(width: 6),
              Icon(
                Icons.chevron_right_rounded,
                size: 17,
                color: active
                    ? theme.colorScheme.primary
                    : Colors.white.withValues(alpha: 0.34),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _HomeEntry {
  const _HomeEntry({
    required this.title,
    this.year = '',
    this.subtitle = '',
    this.fallback = '',
    this.headers = const <String, String>{},
    this.badge = '',
    this.duration = '',
    this.progress = 0,
    this.resume = false,
    this.item,
  });

  final String title;
  final String year;
  final String subtitle;
  final String fallback;
  final Map<String, String> headers;
  final String badge;
  final String duration;
  final double progress;

  /// 继续观看 / 历史条目：点击直接续播，并带上下文菜单。
  final bool resume;
  final VodItem? item;
}
