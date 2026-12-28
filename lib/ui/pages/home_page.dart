import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:material_ui/material_ui.dart';

import '../../app.dart';
import '../../core/theme/app_theme.dart';
import '../../models/user_data.dart';
import '../../models/site_config.dart';
import '../../models/vod.dart';
import '../../services/home_cache.dart';
import '../../services/jar_spider/spider_failure.dart';
import '../../services/quotes/movie_quotes.dart';
import '../../state/app_state.dart';
import '../detail_opener.dart';
import '../pages/detail_page.dart';
import 'discovery_navigation.dart';
import '../spider_action_opener.dart';
import '../widgets/drive_config_sheet.dart';
import '../widgets/drive_share_push.dart';
import '../widgets/empty_state.dart';
import '../widgets/family_profiles/family_profiles.dart';
import '../widgets/source_web_fallback.dart';
import '../widgets/import_sheet.dart';
import '../widgets/mouse_drag_scroll.dart';
import '../widgets/poster_card.dart';
import '../widgets/poster_image.dart';
import '../widgets/source_picker.dart';

// TV 版使用独立的 ImmersiveHomePage。
bool get _compactHome =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.android);

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

typedef _HomeScope = ({
  String? profile,
  String? site,
  String member,
  String keywords,
  FamilyAllowanceBook? allowances,
});

class _HomePageState extends State<HomePage> {
  _HomeScope? _loadedSiteKey;
  CmsResult? _data;
  final List<VodItem> _items = [];
  String? _tid;
  int _pg = 1;

  /// 当前分类是否还有下一页。
  bool _hasMore = false;
  Map<String, String> _filters = {};

  /// `vod_tag=1/folder` 的分类文件夹栈（例如直播源的「网游 → 英雄联盟」）。
  final List<_FolderEntry> _folders = [];

  bool _loading = false;
  bool _loadingMore = false;
  String? _error;

  /// 分类浏览方式：true = 瀑布（滑到底自动加载），false = 换页。
  bool _waterfall = false;

  int _keywordHidden = 0;
  int _profileHidden = 0;
  int get _hidden => _keywordHidden + _profileHidden;

  String get _hiddenMessage => [
    if (_keywordHidden > 0) '本页 $_keywordHidden 条内容命中了屏蔽词，可在「功能 → 内容过滤」中调整。',
    if (_profileHidden > 0)
      '$_profileHidden 条内容缺少可信分级，当前档案暂不可见。请家长在「设置 → 家庭档案」中查看分级与许可。',
  ].join('\n');

  /// 加载超过几秒后显示「首次转换 / 解包」提示，避免只看到骨架屏。
  Timer? _slowTimer;
  bool _slowLoading = false;

  /// 已用缓存内容渲染首页、后台刷新还没回来。
  ///
  /// 这时不再显示骨架屏（已有内容可看），只在网格上方挂一条「正在更新」。
  bool _revalidating = false;
  bool _cachedOnly = false;

  /// 配置源（云盘配置 / 配置中心）拉不到原生首页时，回落到宿主自建的网盘面板。
  bool _driveConfigFallback = false;

  /// 站点 / 分类切换后，旧请求的结果直接丢弃。
  int _loadSeq = 0;

  final _scrollController = ScrollController();
  final _pageInput = TextEditingController(text: '1');

  /// 分类条的位置：换页后不要滚回应用大标题，而是停在这里。
  final _categoryBarKey = GlobalKey();
  final _searchFocus = FocusNode();
  bool _searchExpanded = false;

  void _focusSearch() {
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
    setState(() => _searchExpanded = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _searchExpanded && TickerMode.valuesOf(context).enabled) {
        _searchFocus.requestFocus();
      }
    });
  }

  void _dismissSearch() {
    _searchFocus.unfocus();
    setState(() => _searchExpanded = false);
  }

  bool _showBackToTop = false;

  static const _backToTopOffset = 520.0;

  /// 瀑布模式下滑到距离底部这么近时开始加载下一页。
  static const _autoLoadThreshold = 320.0;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _searchFocus.addListener(_onSearchFocus);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final waterfall = AppScope.of(context).homeBrowseMode == 1;
    if (_waterfall == waterfall) return;
    final wasWaterfall = _waterfall;
    _waterfall = waterfall;
    // 瀑布累积了多页后切回换页：重新只加载当前页，避免内容和页码对不上。
    if (wasWaterfall && !waterfall && _tid != null && _pg > 1) {
      final tid = _tid;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && tid != null) _loadCategory(tid, page: _pg);
      });
    }
  }

  void _onSearchFocus() => setState(() {});

  void _onScroll() {
    final show =
        _scrollController.hasClients &&
        _scrollController.offset > _backToTopOffset;
    if (show != _showBackToTop) setState(() => _showBackToTop = show);
    if (_waterfall) _maybeAutoLoadMore();
  }

  void _maybeAutoLoadMore() {
    if (!_waterfall || _tid == null || !_hasMore) return;
    if (_loading || _loadingMore) return;
    if (!_scrollController.hasClients) return;
    if (_scrollController.position.extentAfter > _autoLoadThreshold) return;
    _loadCategory(_tid, append: true);
  }

  @override
  void dispose() {
    _slowTimer?.cancel();
    _searchFocus.dispose();
    _pageInput.dispose();
    _scrollController
      ..removeListener(_onScroll)
      ..dispose();
    super.dispose();
  }

  /// 同一成员调整分级或增删家长许可，也要立即重新判断可见性。
  _HomeScope _scope(AppState app) {
    final filter = app.contentFilter;
    return (
      profile: app.activeProfileId,
      site: app.activeSite?.key,
      member: app.activeMemberKey,
      keywords: filter.active ? filter.keywords.join('\u0001') : '',
      allowances: app.familyRatingRestricted ? app.familyAllowances : null,
    );
  }

  void _scheduleSync(AppState app) {
    final key = _scope(app);
    if (key == _loadedSiteKey) return;
    // 站点 / 过滤规则变化时即使上一请求还在跑也重新发起；旧请求由 _loadSeq 丢弃。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scope(app) == key && key != _loadedSiteKey) _loadHome();
    });
  }

  /// JAR / 加固壳源首次使用要转换、解包，给足时间；CMS 按站点超时收口。
  Duration _loadTimeout(SourceBean site) {
    if (site.isJarSpider) return const Duration(minutes: 5);
    if (site.type == 3) return Duration(seconds: site.timeout + 45);
    return Duration(seconds: site.timeout + 12);
  }

  void _startSlowHint() {
    _slowTimer?.cancel();
    _slowLoading = false;
    _slowTimer = Timer(const Duration(seconds: 6), () {
      if (mounted && _loading) setState(() => _slowLoading = true);
    });
  }

  void _stopSlowHint() {
    _slowTimer?.cancel();
    _slowTimer = null;
    _slowLoading = false;
  }

  String _timeoutMessage(SourceBean site) {
    if (site.isJarSpider) {
      return '「${site.displayName}」首次加载超时：正在后台转换 / 解包 JAR 蜘蛛，可能需要几分钟；稍后点重试即可';
    }
    return '「${site.displayName}」加载超时（${_loadTimeout(site).inSeconds} 秒），请检查网络或切换站点后重试';
  }

  void _clearItems() {
    _items.clear();
    _keywordHidden = _profileHidden = 0;
  }

  /// 缓存、首页和分类分页共用同一份判定，分别统计关键词和档案限制。
  List<VodItem> _applyItems(
    AppState app,
    List<VodItem> items, {
    bool append = false,
  }) {
    if (!append) _clearItems();
    if (!app.contentFilter.active && !app.familyRatingRestricted) {
      _items.addAll(items);
      return items;
    }
    final visible = <VodItem>[];
    for (final item in items) {
      switch (app.familyVodVerdict(item, surface: FamilySurface.recommend)) {
        case FamilyContentVerdict.allowed:
        case FamilyContentVerdict.guardianApproved:
          visible.add(item);
        case FamilyContentVerdict.blockedByFilter:
          _keywordHidden++;
        default:
          _profileHidden++;
      }
    }
    _items.addAll(visible);
    return visible;
  }

  /// 内容过滤开启时，把命中屏蔽词的分类（如「伦理片」）从分类栏剔除，
  /// 同时剔除分类筛选里的成人选项（很多源把「伦理片」放在「类型」筛选中）。
  List<SortClass> _visibleClasses(AppState app, List<SortClass> classes) {
    final filter = app.contentFilter;
    if (!filter.active) return classes;
    final out = <SortClass>[];
    for (final cls in classes) {
      final visible = filter.visibleClass(cls);
      if (visible != null) out.add(visible);
    }
    return out;
  }

  Future<void> _loadHome() async {
    final app = AppScope.of(context);
    final site = app.activeSite;
    _folders.clear();
    // 配置源优先走源自己的首页（原生配置中心：条目带 action → 蜘蛛返回 web 页面）。
    // 拉不到（超时 / 报错 / 没有任何条目）才回落到宿主自建的网盘面板 ——
    // 部分加固壳在桌面端会卡在解包 / 初始化，首页永远等不到结果。
    final configSource = site != null && isDriveConfigSource(site);
    if (configSource) _driveConfigFallback = false;
    if (site == null) {
      _loadSeq++;
      _stopSlowHint();
      setState(() {
        _loadedSiteKey = _scope(app);
        _data = null;
        _clearItems();
        _loading = false;
        _loadingMore = false;
        _slowLoading = false;
        _revalidating = false;
        _error = null;
        _tid = null;
        _pg = 1;
        _hasMore = false;
        _pageInput.text = '1';
      });
      return;
    }
    final seq = ++_loadSeq;
    if (_scope(app) != _loadedSiteKey) _data = null;
    _loadedSiteKey = _scope(app);
    _cachedOnly = false;
    setState(() {
      _loading = true;
      _loadingMore = false;
      _slowLoading = false;
      _revalidating = false;
      _error = null;
      _tid = null;
      _filters = {};
      _pg = 1;
      _hasMore = false;
      _pageInput.text = '1';
      _clearItems();
    });
    // JAR 源冷启动要十几秒到几分钟：先把上次成功的首页内容顶上，后台照常请求，
    // 回来后整页替换并写盘。CMS / JS / PY 源本来就快，不走缓存。
    final cacheKey = site.isJarSpider
        ? homeCacheKey(profileId: app.activeProfileId ?? '', site: site)
        : null;
    if (cacheKey != null) {
      final text = await homeCacheRead(cacheKey);
      if (!mounted || seq != _loadSeq) return;
      final cached = text == null
          ? null
          : decodeHomeCache(
              text,
              nowMs: DateTime.now().millisecondsSinceEpoch,
            )?.result;
      if (cached != null && cached.items.isNotEmpty) {
        final classes = _visibleClasses(app, cached.classes);
        _stopSlowHint();
        setState(() {
          final visible = _applyItems(app, cached.items);
          _data = CmsResult(
            classes: classes,
            items: visible,
            page: cached.page,
            pagecount: cached.pagecount,
            total: cached.total,
            homeFallback: cached.homeFallback,
          );
          _revalidating = true;
        });
      }
    }
    if (!_revalidating) _startSlowHint();
    try {
      final jar = app.sourceService.jar;
      if (jar.supportsAListLogin(site)) {
        final ready = await jar.prepareAListLogin(site, (origin) async {
          if (!mounted || seq != _loadSeq) return null;
          return _showAListLogin(origin);
        });
        if (!mounted || seq != _loadSeq) return;
        if (!ready) {
          _stopSlowHint();
          setState(() {
            _loading = false;
            _slowLoading = false;
            _error = '已取消AList登录';
          });
          return;
        }
      }
      final result = await app.sourceService
          .home(site)
          .timeout(
            configSource ? const Duration(seconds: 12) : _loadTimeout(site),
          );
      if (!mounted || seq != _loadSeq) return;
      _stopSlowHint();
      if (_revalidating &&
          _items.isNotEmpty &&
          result.items.isEmpty &&
          !configSource) {
        final freshClasses = _visibleClasses(app, result.classes);
        setState(() {
          if (freshClasses.isNotEmpty) {
            _data = CmsResult(classes: freshClasses, items: _items.toList());
          }
          _loading = _slowLoading = _revalidating = false;
          _cachedOnly = true;
        });
        return;
      }
      final classes = _visibleClasses(app, result.classes);
      setState(() {
        final visible = _applyItems(app, result.items);
        _data = CmsResult(
          classes: classes,
          items: visible,
          page: result.page,
          pagecount: result.pagecount,
          total: result.total,
          homeFallback: result.homeFallback,
        );
        _loading = false;
        _slowLoading = false;
        _revalidating = false;
      });
      if (configSource && result.items.isEmpty && result.classes.isEmpty) {
        _showDriveConfigFallback(app, site);
        return;
      }
      if (cacheKey != null && result.items.isNotEmpty) {
        unawaited(
          homeCacheWrite(
            cacheKey,
            encodeHomeCache(
              result,
              savedAtMs: DateTime.now().millisecondsSinceEpoch,
            ),
          ),
        );
      }
    } on TimeoutException {
      if (!mounted || seq != _loadSeq) return;
      if (configSource) {
        _showDriveConfigFallback(app, site);
        return;
      }
      _stopSlowHint();
      setState(() {
        _loading = false;
        _slowLoading = false;
        _revalidating = false;
        _error = _timeoutMessage(site);
      });
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      if (configSource) {
        _showDriveConfigFallback(app, site);
        return;
      }
      _stopSlowHint();
      setState(() {
        _loading = false;
        _slowLoading = false;
        _revalidating = false;
        _error =
            app.sourceService.jar.supportsAListLogin(site) &&
                e is SourceException
            ? e.message
            : classifySpiderFailure(e).message;
      });
    }
  }

  /// 配置源拉不到原生首页：清空列表，build 里改渲染宿主自建的网盘面板。
  void _showDriveConfigFallback(AppState app, SourceBean site) {
    _loadSeq++;
    _stopSlowHint();
    setState(() {
      _driveConfigFallback = true;
      _loadedSiteKey = _scope(app);
      _data = null;
      _clearItems();
      _loading = false;
      _loadingMore = false;
      _slowLoading = false;
      _revalidating = false;
      _error = null;
      _tid = null;
      _pg = 1;
      _hasMore = false;
      _pageInput.text = '1';
    });
  }

  Future<Map<String, String>?> _showAListLogin(String origin) {
    var username = '';
    var password = '';
    return showDialog<Map<String, String>>(
      context: context,
      builder: (context) {
        void submit() =>
            Navigator.of(context)
                .pop({'username': username, 'password': password});

        return AlertDialog(
          scrollable: true,
          title: const Text('登录 AList'),
          content: SizedBox(
            width: 320,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  origin,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 20),
                TextField(
                  autofocus: true,
                  decoration: const InputDecoration(labelText: '用户名'),
                  textInputAction: TextInputAction.next,
                  onChanged: (value) => username = value,
                ),
                const SizedBox(height: 16),
                TextField(
                  decoration: const InputDecoration(labelText: '密码'),
                  obscureText: true,
                  onChanged: (value) => password = value,
                  onSubmitted: (_) => submit(),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消'),
            ),
            FilledButton(onPressed: submit, child: const Text('登录')),
          ],
        );
      },
    );
  }

  /// 加载分类页。[append] 为 true 时按瀑布模式追加下一页，否则按指定页码整页替换。
  Future<void> _loadCategory(
    String? tid, {
    int page = 1,
    bool append = false,
    Map<String, String>? filters,
  }) async {
    final app = AppScope.of(context);
    final site = app.activeSite;
    if (site == null) return;
    if (tid == null) {
      await _loadHome();
      return;
    }
    if (append && (_loadingMore || _loading)) return;
    final seq = ++_loadSeq;
    // 切换分类时必须丢掉上一分类的筛选条件：采集聚合类 PY 源的每个子站
    // 支持的筛选值不同，把上一站的「类型=伦理片」带过去会让新站整页 0 条，
    // 看起来像整个站点被屏蔽。
    final switchedCategory = _tid != tid;
    final targetPage = append ? _pg + 1 : math.max(1, page);
    setState(() {
      if (append) {
        _loadingMore = true;
      } else {
        _loading = true;
        _loadingMore = false;
        _slowLoading = false;
        _revalidating = false;
        _error = null;
      }
      _tid = tid;
      if (filters != null) {
        _filters = filters;
      } else if (switchedCategory) {
        _filters = {};
      }
    });
    if (!append) _startSlowHint();
    try {
      final result = await app.sourceService
          .category(site, tid, '$targetPage', _filters)
          .timeout(_loadTimeout(site));
      if (!mounted || seq != _loadSeq) return;
      if (!append) _stopSlowHint();
      setState(() {
        final visible = _applyItems(app, result.items, append: append);
        if (append) {
          _loadingMore = false;
        } else {
          _data = CmsResult(
            // 分类接口一般不带 class 列表，沿用首页已过滤的那份。
            classes: result.classes.isNotEmpty
                ? _visibleClasses(app, result.classes)
                : (_data?.classes ?? const []),
            items: visible,
            page: result.page,
            pagecount: result.pagecount,
            total: result.total,
          );
          _loading = false;
          _slowLoading = false;
        }
        _pg = targetPage;
        _pageInput.text = '$targetPage';
        _hasMore = result.pagecount > 0
            ? targetPage < result.pagecount
            : visible.isNotEmpty;
      });
      if (append) {
        // 追加后若仍在底部（首屏内容不足），继续按需加载。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _maybeAutoLoadMore();
        });
      } else {
        // 换页 / 换分类后停在分类条位置（大标题滚出视野），不滚回最顶部；
        // 瀑布模式首屏内容不足一屏时继续补下一页。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _scrollToBrowseTop();
          if (_waterfall) _maybeAutoLoadMore();
        });
      }
    } on TimeoutException {
      if (!mounted || seq != _loadSeq) return;
      if (append) {
        setState(() => _loadingMore = false);
        _toast('加载更多超时，请稍后重试');
        return;
      }
      _stopSlowHint();
      setState(() {
        _loading = false;
        _slowLoading = false;
        _error = _timeoutMessage(site);
      });
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      if (append) {
        setState(() => _loadingMore = false);
        _toast('加载更多失败：${classifySpiderFailure(e).message}');
        return;
      }
      _stopSlowHint();
      setState(() {
        _loading = false;
        _loadingMore = false;
        _slowLoading = false;
        _error = classifySpiderFailure(e).message;
      });
    }
  }

  /// 失败状态下的重试：分类页重试当前页，推荐页重新加载首页。
  void _retry() {
    final tid = _tid;
    if (tid != null) {
      _loadCategory(tid, page: _pg);
    } else {
      _loadHome();
    }
  }

  /// 把分类条顶到视口顶部：换页后只看当前页、不回到应用大标题。
  void _scrollToBrowseTop() {
    final ctx = _categoryBarKey.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(ctx, alignment: 0);
      return;
    }
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
  }

  /// 输入页码跳转（换页模式）。
  void _jumpToPage(String value) {
    final tid = _tid;
    if (tid == null) return;
    final page = int.tryParse(value.trim());
    if (page == null || page < 1) {
      _toast('请输入正确的页码');
      return;
    }
    final pageCount = _data?.pagecount ?? 0;
    if (pageCount > 0 && page > pageCount) {
      _toast('页码超出范围，共 $pageCount 页');
      return;
    }
    if (page == _pg && _items.isNotEmpty) return;
    _loadCategory(tid, page: page);
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _pickFilters(SortClass? cls) async {
    if (cls == null || cls.filters.isEmpty) return;
    final selected = Map<String, String>.from(_filters);
    final applied = await showModalBottomSheet<Map<String, String>>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _FilterSheet(groups: cls.filters, initial: selected),
    );
    if (applied != null) {
      await _loadCategory(cls.id, filters: applied);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    _scheduleSync(app);

    if (app.config == null) return const _OnboardingView();
    // 在下一帧重新加载之前就卸载旧成员的目录、搜索输入和续播封面。
    if (_loadedSiteKey != _scope(app)) return const SizedBox.shrink();

    final site = app.activeSite;
    // 网盘配置源不依赖 JVM / 蜘蛛：即使加固壳解包失败也先给出宿主的登录面板。
    if (site != null && isDriveConfigSource(site) && _driveConfigFallback) {
      return LayoutBuilder(
        builder: (context, constraints) {
          final isNarrow = constraints.maxWidth < 720;
          final inset = PosterGridLayout(context, constraints.maxWidth).padding;
          return Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: constraints.maxWidth),
              child: CustomScrollView(
                controller: _scrollController,
                slivers: [
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(inset, 8, inset, 12),
                      child: _Header(
                        searchFocus: _searchFocus,
                        searchExpanded: _searchExpanded,
                        onFocusSearch: _focusSearch,
                        onDismissSearch: _dismissSearch,
                        onImport: () => _showImport(context),
                        onPickSource: () => showSourcePicker(context),
                        isNarrow: isNarrow,
                      ),
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 760),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(18, 8, 18, 32),
                          child: DriveConfigPanel(
                            app: app,
                            site: site,
                            classNames: [
                              for (final c in _data?.classes ?? const [])
                                c.name,
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    }

    if (site == null || !app.isSiteUsable(site)) {
      return _UnsupportedSourceView(site: site);
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final theme = Theme.of(context);
        final waterfall = app.homeBrowseMode == 1;
        final width = constraints.maxWidth;
        final isNarrow = width < 720;
        final maxContent = width;
        final layout = PosterGridLayout(
          context,
          width,
          columns: app.homeColumns,
        );
        final inset = layout.padding;
        final picks = _continueWatching(app, site);
        // 保留所有海报和右键操作，首排优先展示与上方不同的内容。
        final pinned = {for (final pick in picks) pick.item};
        final catalog =
            pinned.isEmpty ||
                _items.length - pinned.length < layout.delegate.crossAxisCount
            ? _items
            : [
                for (final item in _items)
                  if (!pinned.contains(item)) item,
                for (final item in _items)
                  if (pinned.contains(item)) item,
              ];
        final searchOpen =
            (isNarrow && _searchExpanded) || _searchFocus.hasFocus;
        return DiscoveryNavigation(
          canGoBack: searchOpen || _folders.isNotEmpty,
          onBack: searchOpen ? _dismissSearch : _leaveFolder,
          onFind: site.searchable == 1 ? _focusSearch : null,
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxContent),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  CustomScrollView(
                    controller: _scrollController,
                    slivers: [
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(
                            inset,
                            isNarrow ? 4 : 12,
                            inset,
                            6,
                          ),
                          child: _Header(
                            searchFocus: _searchFocus,
                            searchExpanded: _searchExpanded,
                            onFocusSearch: _focusSearch,
                            onDismissSearch: _dismissSearch,
                            onImport: () => _showImport(context),
                            onPickSource: () => showSourcePicker(context),
                            hidden: _hidden,
                            isNarrow: isNarrow,
                          ),
                        ),
                      ),
                      if (picks.isNotEmpty && !(isNarrow && searchOpen))
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: EdgeInsets.only(
                              top: 6,
                              bottom: isNarrow || _compactHome ? 8 : 20,
                            ),
                            child: _ScreeningShelf(
                              picks: picks,
                              inset: inset,
                              onOpen: (pick, play) => _openDetail(
                                context,
                                pick.item,
                                autoPlay: play,
                              ),
                            ),
                          ),
                        ),
                      SliverToBoxAdapter(
                        child: Padding(
                          key: _categoryBarKey,
                          // 抵消首项的左内边距，使「推荐」与海报网格对齐。
                          padding: EdgeInsets.fromLTRB(
                            inset - _CategoryTab.labelPadding.left,
                            0,
                            inset,
                            12,
                          ),
                          child: _CategoryBar(
                            classes: _data?.classes ?? const [],
                            selected: _folders.isEmpty
                                ? _tid
                                : _folders.first.parentTid,
                            filterCount: _filters.length,
                            hasFilters:
                                _currentClass?.filters.isNotEmpty ?? false,
                            onSelect: (id) {
                              _folders.clear();
                              _loadCategory(id);
                            },
                            onFilter: () {
                              final cls = _currentClass;
                              _pickFilters(cls);
                            },
                          ),
                        ),
                      ),
                      if (_folders.isNotEmpty)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(inset, 0, inset, 8),
                            child: Row(
                              children: [
                                Flexible(
                                  child: TextButton.icon(
                                    onPressed: _leaveFolder,
                                    icon: const Icon(
                                      Icons.arrow_back_rounded,
                                      size: 18,
                                    ),
                                    label: Text(
                                      _folders.last.parentName.isEmpty
                                          ? '返回分类'
                                          : '返回「${_folders.last.parentName}」',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    style: TextButton.styleFrom(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 8,
                                      ),
                                      tapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    _folders
                                        .map((folder) => folder.name)
                                        .join(' / '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelMedium
                                        ?.copyWith(
                                          color: theme.colorScheme.onSurface
                                              .withValues(alpha: 0.55),
                                        ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (_loading && !_revalidating) ...[
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(inset, 2, inset, 6),
                            child: _LoadingBanner(
                              siteName: site.displayName,
                              jarSource: site.isJarSpider,
                              slow: _slowLoading,
                              onPickSource: () => showSourcePicker(context),
                            ),
                          ),
                        ),
                        SliverPadding(
                          padding: EdgeInsets.symmetric(horizontal: inset),
                          sliver: layout.skeleton(context),
                        ),
                      ] else if (_error != null)
                        SliverFillRemaining(
                          hasScrollBody: false,
                          child: EmptyState(
                            icon: Icons.cloud_off_rounded,
                            title: '加载失败',
                            message: _error,
                            action: Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              alignment: WrapAlignment.center,
                              children: [
                                if (sourceWebPage(site) case final page?)
                                  SourceWebButton(page: page, title: '打开站点目录'),
                                FilledButton.tonalIcon(
                                  onPressed: _retry,
                                  icon: const Icon(Icons.refresh_rounded),
                                  label: const Text('重试'),
                                ),
                                TextButton.icon(
                                  onPressed: () => showSourcePicker(context),
                                  icon: const Icon(Icons.dns_rounded),
                                  label: const Text('切换站点'),
                                ),
                              ],
                            ),
                          ),
                        )
                      else if (_items.isEmpty)
                        SliverFillRemaining(
                          hasScrollBody: false,
                          child: EmptyState(
                            icon: Icons.movie_filter_outlined,
                            title: _hidden > 0 ? '本页内容已隐藏' : '未读取到站点内容',
                            message: _hidden > 0
                                ? _hiddenMessage
                                : site.api == 'csp_Czsapp'
                                ? '站点可能需要网页验证，可打开站点目录查看'
                                : site.api == 'csp_HDmoli'
                                ? '站点未返回影片，请检查订阅中的域名是否仍可用'
                                : '换一个站点或分类看看',
                            action: _hidden > 0
                                ? null
                                : Wrap(
                                    spacing: 8,
                                    alignment: WrapAlignment.center,
                                    children: [
                                      if (sourceWebPage(site) case final page?)
                                        SourceWebButton(
                                          page: page,
                                          title: '打开站点目录',
                                        ),
                                      TextButton.icon(
                                        onPressed: _retry,
                                        icon: const Icon(Icons.refresh_rounded),
                                        label: const Text('重试'),
                                      ),
                                      TextButton.icon(
                                        onPressed: () =>
                                            showSourcePicker(context),
                                        icon: const Icon(
                                          Icons.swap_horiz_rounded,
                                        ),
                                        label: const Text('换源'),
                                      ),
                                    ],
                                  ),
                          ),
                        )
                      else ...[
                        if (_cachedOnly && _tid == null)
                          SliverToBoxAdapter(
                            child: ListTile(
                              title: const Text('站点未返回新内容，正在显示上次的目录'),
                              trailing: TextButton(
                                onPressed: _retry,
                                child: const Text('刷新'),
                              ),
                            ),
                          ),
                        if (_revalidating)
                          SliverToBoxAdapter(
                            child: Padding(
                              padding: EdgeInsets.fromLTRB(inset, 0, inset, 10),
                              child: Row(
                                children: [
                                  const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text(
                                      '正在更新「${site.displayName}」的最新内容…',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.labelMedium
                                          ?.copyWith(
                                            color: theme.colorScheme.onSurface
                                                .withValues(alpha: 0.6),
                                          ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(inset, 4, inset, 12),
                          sliver: SliverGrid(
                            gridDelegate: layout.delegate,
                            delegate: SliverChildBuilderDelegate((
                              context,
                              index,
                            ) {
                              final item = catalog[index];
                              return PosterCard(
                                captionHeight: layout.captionHeight,
                                item: item,
                                badge: item.isFolder ? '分类' : '',
                                onTap: () => _openDetail(context, item),
                                onSecondaryLongPress: () =>
                                    AppScope.of(context)
                                        .requestSearch(item.name),
                              );
                            }, childCount: _items.length),
                          ),
                        ),
                      ],
                      if (!_loading && _items.isNotEmpty && _tid != null)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(18, 4, 18, 30),
                            child: Center(
                              child: waterfall
                                  ? (_loadingMore
                                        ? const SizedBox(
                                            width: 22,
                                            height: 22,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                            ),
                                          )
                                        : const SizedBox.shrink())
                                  : _PageBar(
                                      page: _pg,
                                      pageCount: _data?.pagecount ?? 0,
                                      hasMore: _hasMore,
                                      loading: _loading,
                                      controller: _pageInput,
                                      onPrev: () =>
                                          _loadCategory(_tid, page: _pg - 1),
                                      onNext: () =>
                                          _loadCategory(_tid, page: _pg + 1),
                                      onJump: _jumpToPage,
                                    ),
                            ),
                          ),
                        ),
                      const SliverToBoxAdapter(child: SizedBox(height: 56)),
                    ],
                  ),
                  // 换页模式不展示「回到顶部」；瀑布模式保留。
                  if (waterfall)
                    Positioned(
                      right: 18,
                      bottom: 16,
                      child: IgnorePointer(
                        ignoring: !_showBackToTop,
                        child: AnimatedOpacity(
                          opacity: _showBackToTop ? 1 : 0,
                          duration: const Duration(milliseconds: 180),
                          curve: Curves.easeOut,
                          child: Tooltip(
                            message: '回到顶部',
                            child: Material(
                              color: theme.colorScheme.surfaceContainerHighest
                                  .withValues(alpha: 0.9),
                              elevation: 3,
                              shape: const CircleBorder(),
                              child: InkWell(
                                customBorder: const CircleBorder(),
                                onTap: () => _scrollController.animateTo(
                                  0,
                                  duration: const Duration(milliseconds: 320),
                                  curve: Curves.easeOutCubic,
                                ),
                                child: SizedBox(
                                  width: 42,
                                  height: 42,
                                  child: Icon(
                                    Icons.vertical_align_top_rounded,
                                    size: 20,
                                    color: theme.colorScheme.primary,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  SortClass? get _currentClass {
    if (_tid == null) return null;
    for (final c in _data?.classes ?? const <SortClass>[]) {
      if (c.id == _tid) return c;
    }
    return null;
  }

  /// 点击 `vod_tag=1/folder` 条目时进入它的分类页，而不是打开详情。
  ///
  /// 直播源（虎牙/斗鱼等）会先用一组游戏封面当二级分类，详情接口只接受
  /// 房间 id；拿分类 id 去调 detailContent 会得到 Python UnboundLocalError。
  void _enterFolder(VodItem item) {
    final parentTid = _tid ?? '';
    final parentName = _folders.isNotEmpty
        ? _folders.last.name
        : (_currentClass?.name ?? '');
    _folders.add(
      _FolderEntry(
        id: item.id,
        name: item.name,
        parentTid: parentTid,
        parentName: parentName,
        filters: Map<String, String>.from(_filters),
      ),
    );
    unawaited(_loadCategory(item.id));
  }

  void _leaveFolder() {
    if (_folders.isEmpty) return;
    final entry = _folders.removeLast();
    unawaited(
      _loadCategory(
        entry.parentTid.isEmpty ? null : entry.parentTid,
        filters: entry.filters,
      ),
    );
  }

  /// 仅在推荐页复用当前可见、同站同 ID 的未看完条目。禁止通过标题猜测，
  /// 复用海报地址，不预取详情或播放地址。
  List<_Pick> _continueWatching(AppState app, SourceBean site) {
    if (_tid != null ||
        _loadedSiteKey != _scope(app) ||
        _loading ||
        _items.isEmpty ||
        _error != null ||
        app.playerSettings.incognito ||
        app.familyRestrictedActive ||
        _folders.isNotEmpty ||
        site.isDouban ||
        isDriveConfigSource(site)) {
      return const [];
    }
    if (app.history.isEmpty && (_compactHome || _items.length < 8)) {
      return const [];
    }
    final visible = {
      for (final item in _items)
        if (item.sourceKey == site.key &&
            item.id.isNotEmpty &&
            !item.isFolder &&
            !item.isAction)
          item.id: item,
    };
    final picks = <_Pick>[];
    for (final history in app.history) {
      if (history.sourceKey != site.key ||
          history.progress <= 0 ||
          history.progress >= 1 ||
          history.episodeIndex < 0 ||
          history.vodId != history.detailLookupId) {
        continue;
      }
      final item = visible[history.vodId];
      if (item != null &&
          item.name == history.name &&
          history.key == '${site.key}|${item.id}' &&
          app.familyAllowsHistory(history)) {
        picks.add(_Pick(item, history));
        visible.remove(item.id);
        if (picks.length == 3) break;
      }
    }
    // 紧凑续播条只展示真实进度，不用推荐海报补位。
    if (_compactHome) return picks;
    // 没有历史时只在纯影片推荐列表展示首部，不把目录或操作项当作影片。
    if (picks.isEmpty &&
        visible.length >= 8 &&
        visible.length == _items.length) {
      for (final item in _items) {
        if (item.cleanPic.isNotEmpty) {
          picks.add(_Pick(item, null));
          break;
        }
      }
    }
    return picks;
  }

  Future<void> _openDetail(
    BuildContext context,
    VodItem item, {
    bool autoPlay = false,
  }) async {
    if (item.isFolder) {
      _enterFolder(item);
      return;
    }
    // 条目带 action：走 TVBox 原生配置中心（蜘蛛返回 web 页面 / msg 提示）。
    if (await tryHandleSpiderAction(context, item)) return;
    if (!context.mounted) return;
    final app = AppScope.of(context);
    // 源没有实现 action（或调用失败）时，云盘配置源的操作项仍回落到宿主自己的
    // 网盘登录面板，否则点进去只有一段说明。
    final configSite = _driveConfigSite(app, item);
    if (configSite != null) {
      unawaited(
        showDriveConfigActionSheet(
          context,
          app,
          item,
          configSite,
          classNames: [for (final c in _data?.classes ?? const []) c.name],
        ),
      );
      return;
    }
    // 豆瓣/豆豆片单这类推荐源只有推荐数据（详情为空、没有可播线路），
    // 点击直接全源搜索片名。普通源即使漏返 vod_id、退化成 id==name，
    // 也必须打开详情，不能仅凭片名与 ID 相同就改成搜索。
    if (shouldSearchInsteadOfDetail(
      item,
      isDoubanSource:
          app.activeSiteIsDouban || app.isDoubanSourceKey(item.sourceKey),
    )) {
      app.requestSearch(item.name);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DetailPage(item: item, autoPlay: autoPlay),
      ),
    );
  }

  /// 条目所属的站点是网盘配置源时返回它（当前站点优先，其次按来源 key 找回）。
  SourceBean? _driveConfigSite(AppState app, VodItem item) {
    final active = app.activeSite;
    if (active != null && isDriveConfigSource(active)) return active;
    for (final site in app.config?.sites ?? const <SourceBean>[]) {
      if (site.key == item.sourceKey && isDriveConfigSource(site)) return site;
    }
    return null;
  }

  void _showImport(BuildContext context) async {
    // 成功提示已统一在 showImportConfigSheet 里弹出（设置页入口也能看到）。
    final outcome = await showImportConfigSheet(context);
    if (outcome == null || !context.mounted) return;
    await _loadHome();
  }
}

/// 首页里一次 `vod_tag=1/folder` 的下钻记录，用于返回上一级并还原筛选。
class _FolderEntry {
  const _FolderEntry({
    required this.id,
    required this.name,
    required this.parentTid,
    required this.parentName,
    required this.filters,
  });

  final String id;
  final String name;
  final String parentTid;
  final String parentName;
  final Map<String, String> filters;
}

class _Pick {
  const _Pick(this.item, this.history);
  final VodItem item;
  final HistoryItem? history;

  String get info {
    final h = history;
    return [
      if (h == null) ...[
        item.year,
        item.type,
        item.remarks,
      ] else ...[
        if (h.episodeName != h.name) h.episodeName,
        '已看 ${(h.progress * 100).round().clamp(0, 99)}%',
      ],
    ].where((part) => part.isNotEmpty).join(' · ');
  }
}

class _ScreeningShelf extends StatelessWidget {
  const _ScreeningShelf({
    required this.picks,
    required this.inset,
    required this.onOpen,
  });
  final List<_Pick> picks;
  final double inset;
  final void Function(_Pick, bool) onOpen;

  Widget _art(_Pick pick, {int width = 640}) {
    final item = pick.item;
    const fallback = ColoredBox(
      color: Color(0xff242830),
      child: Center(
        child: Icon(Icons.movie_outlined, color: Colors.white38, size: 38),
      ),
    );
    if (item.cleanPic.isEmpty) return fallback;
    return PosterImage(
      name: item.name,
      year: item.year,
      cacheWidth: width,
      sources: [(item.cleanPic, item.picHeaders)],
      placeholder: fallback,
      lookup: (_, _) async => null,
    );
  }

  Widget _progress(_Pick pick, Color color) => LinearProgressIndicator(
    value: pick.history!.progress,
    minHeight: 3,
    color: color,
    backgroundColor: color.withValues(alpha: .22),
  );

  Widget _resumeCard(
    BuildContext context,
    _Pick pick, {
    required bool showLabel,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final accent = AppTheme.accentForeground(colors);
    final item = pick.item;
    return Material(
      color: colors.surfaceContainer,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              key: ValueKey('shelf-${item.id}'),
              onTap: () => onOpen(pick, true),
              onLongPress: () => onOpen(pick, false),
              child: Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Row(
                  children: [
                    if (item.cleanPic.isNotEmpty)
                      SizedBox(
                        width: 42,
                        height: 63,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: _art(pick, width: 128),
                        ),
                      ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium,
                          ),
                          Text(
                            pick.info,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 6),
                          _progress(pick, accent),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Tooltip(
                      message: '继续观看',
                      excludeFromSemantics: showLabel,
                      child: Row(
                        children: [
                          Icon(
                            Icons.play_circle_fill_rounded,
                            size: 32,
                            color: accent,
                          ),
                          if (showLabel) ...[
                            const SizedBox(width: 5),
                            Text(
                              '继续观看',
                              style: theme.textTheme.labelLarge?.copyWith(
                                color: accent,
                              ),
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
          IconButton(
            tooltip: '查看详情',
            onPressed: () => onOpen(pick, false),
            icon: const Icon(Icons.info_outline_rounded, size: 20),
          ),
        ],
      ),
    );
  }

  Widget _resumeStrip(double width, double scale) {
    const gap = 12.0;
    // 能放下时平铺，窄屏露出下一条的边缘，提示可以横向滑动。
    final share = (width - gap * (picks.length - 1)) / picks.length;
    final cardWidth = math.min(
      440.0,
      picks.length == 1 || share >= 300 ? share : width * .91,
    );
    return SizedBox(
      key: const Key('home-resume-strip'),
      height: math.max(80.0, 52 * scale + 20),
      child: ScrollConfiguration(
        behavior: const MouseDragScrollBehavior(),
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: EdgeInsets.symmetric(horizontal: inset),
          itemCount: picks.length,
          separatorBuilder: (_, _) => const SizedBox(width: gap),
          itemBuilder: (context, i) => SizedBox(
            width: cardWidth,
            child: _resumeCard(
              context,
              picks[i],
              showLabel: cardWidth >= 360 && scale <= 1.3,
            ),
          ),
        ),
      ),
    );
  }

  Widget _lead(BuildContext context, _Pick pick, {required bool compact}) {
    final theme = Theme.of(context);
    final resume = pick.history != null;
    final hasArt = pick.item.cleanPic.isNotEmpty;
    final textColor = compact ? Colors.white : theme.colorScheme.onSurface;
    void open() => onOpen(pick, resume);
    final title = Text(
      pick.item.name,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.headlineMedium?.copyWith(
        fontSize: compact ? 24 : 34,
        height: 1.2,
        color: textColor,
      ),
    );
    final info = Text(
      pick.info,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.bodyMedium?.copyWith(
        color: compact ? Colors.white : theme.colorScheme.onSurfaceVariant,
      ),
    );
    final action = resume ? '继续观看' : '查看详情';
    final cover = Stack(
      fit: StackFit.expand,
      children: [
        if (compact && !hasArt)
          const ColoredBox(color: Color(0xFF232830))
        else
          _art(pick),
        if (compact) ...[
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.transparent, Color(0xE6000000)],
                stops: [.2, 1],
              ),
            ),
          ),
          Positioned(
            left: 18,
            right: 14,
            bottom: 18,
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [title, const SizedBox(height: 5), info],
                  ),
                ),
                const SizedBox(width: 8),
                Tooltip(
                  message: action,
                  child: CircleAvatar(
                    radius: 22,
                    backgroundColor: Colors.white,
                    child: Icon(
                      resume
                          ? Icons.play_arrow_rounded
                          : Icons.arrow_forward_rounded,
                      size: 30,
                      color: Colors.black,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (resume)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: _progress(pick, theme.colorScheme.primary),
          ),
        Material(
          color: Colors.transparent,
          child: InkWell(
            key: ValueKey('shelf-${pick.item.id}'),
            onTap: compact ? open : () => onOpen(pick, false),
            onLongPress: compact && resume ? () => onOpen(pick, false) : null,
            focusColor: Colors.white24,
            hoverColor: Colors.white10,
          ),
        ),
      ],
    );
    final frame = ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: cover,
    );
    if (compact) return Semantics(button: true, label: action, child: frame);
    return Row(
      children: [
        if (hasArt) ...[
          Expanded(flex: 6, child: frame),
          const SizedBox(width: 26),
        ],
        Expanded(
          flex: 5,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (resume) ...[
                Text(
                  [
                    pick.item.year,
                    pick.item.type,
                  ].where((s) => s.isNotEmpty).join('  /  '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 10),
              ],
              title,
              const SizedBox(height: 8),
              info,
              if (!hasArt && resume) ...[
                const SizedBox(height: 10),
                _progress(pick, theme.colorScheme.primary),
              ],
              const SizedBox(height: 22),
              Row(
                children: [
                  Flexible(
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: textColor,
                        foregroundColor: theme.scaffoldBackgroundColor,
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        minimumSize: const Size(0, 46),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
                      onPressed: open,
                      icon: Icon(
                        resume
                            ? Icons.play_arrow_rounded
                            : Icons.arrow_forward_rounded,
                        size: 23,
                      ),
                      label: Text(
                        action,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  if (resume) ...[
                    const SizedBox(width: 8),
                    IconButton(
                      tooltip: '查看详情',
                      onPressed: () => onOpen(pick, false),
                      icon: const Icon(Icons.info_outline_rounded, size: 21),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _other(BuildContext context, _Pick pick) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: () => onOpen(pick, true),
      onLongPress: () => onOpen(pick, false),
      child: Row(
        children: [
          Expanded(
            flex: 4,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(7),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _art(pick, width: 320),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: _progress(pick, theme.colorScheme.primary),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            flex: 5,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  pick.item.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: 5),
                Text(
                  pick.info,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final width = box.maxWidth - 2 * inset;
      final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
      if (_compactHome) return _resumeStrip(width, scale);
      if (width < 680 || (width < 890 && picks.length > 1) || scale > 1.45) {
        final cardWidth = picks.length > 1
            ? math.min(410.0, width * .88)
            : width;
        final height = math.max(
          132 * scale,
          (cardWidth * .59).clamp(158.0, 240.0),
        );
        return SizedBox(
          height: height,
          child: ScrollConfiguration(
            behavior: const MouseDragScrollBehavior(),
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: EdgeInsets.symmetric(horizontal: inset),
              itemCount: picks.length,
              separatorBuilder: (_, _) => const SizedBox(width: 12),
              itemBuilder: (context, i) => SizedBox(
                width: cardWidth,
                child: _lead(context, picks[i], compact: true),
              ),
            ),
          ),
        );
      }
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: inset),
        child: SizedBox(
          height: math.max(236 * scale, (width * .245).clamp(236.0, 320.0)),
          child: Row(
            children: [
              Expanded(
                flex: 2,
                child: _lead(context, picks.first, compact: false),
              ),
              if (picks.length > 1) ...[
                const SizedBox(width: 24),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        '最近在看',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      for (final pick in picks.skip(1)) ...[
                        const SizedBox(height: 14),
                        SizedBox(
                          height: math.max(
                            74 * scale,
                            (width * .079).clamp(76.0, 105.0),
                          ),
                          child: _other(context, pick),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    },
  );
}

class _Header extends StatefulWidget {
  const _Header({
    required this.onImport,
    required this.searchFocus,
    required this.searchExpanded,
    required this.onFocusSearch,
    required this.onDismissSearch,
    required this.onPickSource,
    this.hidden = 0,
    this.isNarrow = false,
  });
  final VoidCallback onImport;
  final FocusNode searchFocus;
  final bool searchExpanded;
  final VoidCallback onFocusSearch;
  final VoidCallback onDismissSearch;
  final VoidCallback onPickSource;

  /// 本页被内容过滤隐藏的条数；0 时不显示提示。
  final int hidden;

  /// 窄屏（< 720）：搜索框收成站点行右侧的图标，点击展开成整行。
  final bool isNarrow;

  @override
  State<_Header> createState() => _HeaderState();
}

class _HeaderState extends State<_Header> {
  /// 影视台词自动轮换间隔。
  static const _quoteInterval = Duration(seconds: 30);

  final math.Random _random = math.Random();
  List<MovieQuote> _quotes = movieQuotes;
  late int _quoteIndex = _random.nextInt(_quotes.length);
  Timer? _quoteTimer;
  bool _quotesRequested = false;

  /// 「仅搜索当前站点」输入框：回车后跳到搜索页并锁定当前站点。
  final TextEditingController _searchController = TextEditingController();

  /// 当前站点是否可搜索：不可搜索时输入框置灰并说明原因。
  bool _canSearchSite(SourceBean? site) => site != null && site.searchable == 1;

  void _submitSiteSearch(AppState app) {
    final site = app.activeSite;
    final keyword = _searchController.text.trim();
    if (site == null || keyword.isEmpty) return;
    if (!_canSearchSite(site)) return;
    widget.onDismissSearch();
    // 锁定当前站点：搜索页只查它，不会退化成全源搜索。
    app.requestSearch(keyword, siteKey: site.key);
    _searchController.clear();
  }

  Widget _siteSearchField(AppState app, SourceBean? site) {
    final theme = Theme.of(context);
    final enabled = _canSearchSite(site);
    final siteName = site?.displayName ?? '';
    return Tooltip(
      message: enabled ? '仅搜索「$siteName」' : '当前站点不支持搜索',
      child: TextField(
        controller: _searchController,
        focusNode: widget.searchFocus,
        enabled: enabled,
        style: theme.textTheme.bodyMedium,
        textInputAction: TextInputAction.search,
        onSubmitted: (_) => _submitSiteSearch(app),
        decoration: InputDecoration(
          isDense: true,
          hintText: enabled ? '搜索当前站点' : '当前站点不支持搜索',
          prefixIcon: const Icon(Icons.search_rounded, size: 20),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 14,
          ),
        ),
      ),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context);
    // 关闭台词轮换时停掉定时器，不再产生不必要的定时刷新。
    _syncQuoteTimer(
      app.showMovieQuotes && TickerMode.valuesOf(context).enabled,
    );
    if (!app.showMovieQuotes || _quotesRequested) return;
    _quotesRequested = true;
    // 先用上次缓存顶上，再异步刷新在线台词库。
    final cached = app.quoteService.cachedPool;
    if (cached.isNotEmpty) {
      _quotes = cached;
      _quoteIndex = _random.nextInt(_quotes.length);
    }
    unawaited(_loadOnlineQuotes(app));
  }

  void _syncQuoteTimer(bool enabled) {
    if (!enabled) {
      _quoteTimer?.cancel();
      _quoteTimer = null;
      return;
    }
    _quoteTimer ??= Timer.periodic(_quoteInterval, (_) => _nextQuote());
  }

  Future<void> _loadOnlineQuotes(AppState app) async {
    final quotes = await app.quoteService.load();
    if (!mounted || quotes.isEmpty) return;
    setState(() {
      _quotes = quotes;
      _quoteIndex = _random.nextInt(_quotes.length);
    });
  }

  void _nextQuote() {
    if (!mounted || _quotes.length < 2) return;
    var next = _random.nextInt(_quotes.length);
    if (next == _quoteIndex) next = (next + 1) % _quotes.length;
    setState(() => _quoteIndex = next);
  }

  @override
  void dispose() {
    _quoteTimer?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final theme = Theme.of(context);
    final quote = _quotes[_quoteIndex];
    final site = app.activeSite;
    final colors = theme.colorScheme;
    final metadata = [
      if (app.showMovieQuotes && app.activeProfile != null)
        app.activeProfile!.name,
      if (app.usableSites.length > 1) '${app.usableSites.length} 个可用站点',
      if (widget.hidden > 0) '已隐藏 ${widget.hidden} 条',
    ].join(' · ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: Tooltip(
                  message: '切换站点',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: widget.onPickSource,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 48),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: Text(
                                  site?.displayName ?? '未选择站点',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.headlineSmall
                                      ?.copyWith(
                                        fontSize: widget.isNarrow ? 18 : 19,
                                        fontWeight: FontWeight.w600,
                                      ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Icon(
                                Icons.expand_more_rounded,
                                color: colors.onSurfaceVariant,
                              ),
                            ],
                          ),
                          if (metadata.isNotEmpty &&
                              (widget.hidden > 0 || app.showMovieQuotes))
                            Text(
                              metadata,
                              maxLines: widget.hidden > 0 ? 2 : 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (!widget.isNarrow) ...[
              const SizedBox(width: 16),
              SizedBox(width: 280, child: _siteSearchField(app, site)),
              const SizedBox(width: 8),
            ] else
              IconButton(
                tooltip: _canSearchSite(site) ? '仅搜索当前站点' : '当前站点不支持搜索',
                onPressed: _canSearchSite(site)
                    ? (widget.searchExpanded
                          ? widget.onDismissSearch
                          : widget.onFocusSearch)
                    : null,
                icon: Icon(
                  widget.searchExpanded
                      ? Icons.close_rounded
                      : Icons.search_rounded,
                ),
              ),
            IconButton(
              tooltip: '推送播放',
              onPressed: () => showDriveSharePushDialog(context, app),
              icon: const Icon(Icons.send_rounded, size: 21),
            ),
            IconButton(
              tooltip: '导入配置',
              onPressed: widget.onImport,
              icon: const Icon(Icons.add_circle_outline_rounded),
            ),
          ],
        ),
        if (widget.isNarrow && widget.searchExpanded) ...[
          const SizedBox(height: 12),
          _siteSearchField(app, site),
        ],
        if (app.showMovieQuotes)
          Tooltip(
            message: '点击搜索《${quote.title}》',
            child: InkWell(
              onTap: () => app.requestSearch(quote.searchKeyword),
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Row(
                  children: [
                    Icon(
                      Icons.format_quote_rounded,
                      size: 20,
                      color: AppTheme.accentForeground(colors),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        quote.display,
                        maxLines: widget.isNarrow ? 2 : 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _CategoryBar extends StatelessWidget {
  const _CategoryBar({
    required this.classes,
    required this.selected,
    required this.onSelect,
    required this.onFilter,
    required this.hasFilters,
    required this.filterCount,
  });

  final List<SortClass> classes;
  final String? selected;
  final ValueChanged<String?> onSelect;
  final VoidCallback onFilter;

  final int filterCount;
  final bool hasFilters;

  @override
  Widget build(BuildContext context) {
    if (classes.isEmpty) return const SizedBox.shrink();
    return SizedBox(
      height: math.max(
        48,
        MediaQuery.textScalerOf(context).scale(15) * 1.4 + 16,
      ),
      child: Row(
        children: [
          Expanded(
            child: ScrollConfiguration(
              behavior: const MouseDragScrollBehavior(),
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  _CategoryTab(
                    label: '推荐',
                    selected: selected == null,
                    onTap: () => onSelect(null),
                  ),
                  for (final c in classes)
                    _CategoryTab(
                      label: c.name,
                      selected: selected == c.id,
                      onTap: () => onSelect(c.id),
                    ),
                ],
              ),
            ),
          ),
          if (hasFilters)
            IconButton(
              tooltip: filterCount == 0 ? '筛选' : '筛选 $filterCount',
              onPressed: onFilter,
              icon: Badge(
                isLabelVisible: filterCount > 0,
                label: Text('$filterCount'),
                child: const Icon(Icons.tune_rounded, size: 19),
              ),
            ),
        ],
      ),
    );
  }
}

/// 换页模式的底部页码条：上一页 / 页码输入 / 下一页 / 跳转。
class _PageBar extends StatelessWidget {
  const _PageBar({
    required this.page,
    required this.pageCount,
    required this.hasMore,
    required this.loading,
    required this.controller,
    required this.onPrev,
    required this.onNext,
    required this.onJump,
  });

  final int page;

  /// 总页数；0 表示源没有返回页数。
  final int pageCount;
  final bool hasMore;
  final bool loading;
  final TextEditingController controller;
  final VoidCallback onPrev;
  final VoidCallback onNext;
  final ValueChanged<String> onJump;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final buttonStyle = OutlinedButton.styleFrom(
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
    );
    final totalLabel = pageCount > 0 ? '$pageCount' : '?';
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 10,
      runSpacing: 8,
      children: [
        OutlinedButton.icon(
          style: buttonStyle,
          onPressed: loading || page <= 1 ? null : onPrev,
          icon: const Icon(Icons.chevron_left_rounded, size: 18),
          label: const Text('上一页'),
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 56,
              height: 38,
              child: TextField(
                controller: controller,
                enabled: !loading,
                textAlign: TextAlign.center,
                keyboardType: TextInputType.number,
                textInputAction: TextInputAction.go,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
                decoration: InputDecoration(
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 10,
                  ),
                  hintText: '页码',
                  hintStyle: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.45),
                  ),
                  filled: true,
                  fillColor: theme.colorScheme.surfaceContainerHighest
                      .withValues(alpha: 0.32),
                  enabledBorder: const OutlineInputBorder(
                    borderSide: BorderSide.none,
                    borderRadius: BorderRadius.all(Radius.circular(12)),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderSide: BorderSide(
                      color: theme.colorScheme.primary,
                      width: 1.4,
                    ),
                    borderRadius: const BorderRadius.all(Radius.circular(12)),
                  ),
                  disabledBorder: const OutlineInputBorder(
                    borderSide: BorderSide.none,
                    borderRadius: BorderRadius.all(Radius.circular(12)),
                  ),
                ),
                onSubmitted: onJump,
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(left: 6),
              child: Text(
                '/ $totalLabel',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
                ),
              ),
            ),
          ],
        ),
        OutlinedButton.icon(
          style: buttonStyle,
          onPressed: loading || !hasMore ? null : onNext,
          icon: const Icon(Icons.chevron_right_rounded, size: 18),
          iconAlignment: IconAlignment.end,
          label: const Text('下一页'),
        ),
        TextButton(
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            textStyle: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
          onPressed: loading ? null : () => onJump(controller.text),
          child: const Text('跳转'),
        ),
      ],
    );
  }
}

class _CategoryTab extends StatelessWidget {
  static EdgeInsets get labelPadding => _compactHome
      ? const EdgeInsets.symmetric(horizontal: 12)
      : const EdgeInsets.only(right: 24);

  const _CategoryTab({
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
      selected: selected,
      button: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: _compactHome ? BorderRadius.circular(10) : null,
        child: Padding(
          padding: labelPadding,
          child: Center(
            child: Text(
              label,
              maxLines: 1,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                fontSize: selected ? 20 : 15,
                color: selected ? colors.onSurface : colors.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FilterSheet extends StatefulWidget {
  const _FilterSheet({required this.groups, required this.initial});
  final List<FilterGroup> groups;
  final Map<String, String> initial;

  @override
  State<_FilterSheet> createState() => _FilterSheetState();
}

class _FilterSheetState extends State<_FilterSheet> {
  late final Map<String, String> _selected = Map.of(widget.initial);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('筛选', style: theme.textTheme.titleLarge),
            const SizedBox(height: 12),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final group in widget.groups) ...[
                    Text(group.name, style: theme.textTheme.labelLarge),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final option in group.values)
                          ChoiceChip(
                            label: Text(option.n.isEmpty ? option.v : option.n),
                            selected: _selected[group.key] == option.v,
                            onSelected: (_) {
                              setState(() {
                                if (option.v.isEmpty) {
                                  _selected.remove(group.key);
                                } else {
                                  _selected[group.key] = option.v;
                                }
                              });
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                  ],
                ],
              ),
            ),
            Row(
              children: [
                TextButton(
                  onPressed: () => setState(_selected.clear),
                  child: const Text('清空'),
                ),
                const Spacer(),
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(_selected),
                  child: const Text('应用'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 首页加载中提示：JAR / 加固壳源首次使用要转换、解包，长时间只有骨架屏会像卡死。
class _LoadingBanner extends StatelessWidget {
  const _LoadingBanner({
    required this.siteName,
    required this.jarSource,
    required this.slow,
    required this.onPickSource,
  });

  final String siteName;
  final bool jarSource;
  final bool slow;
  final VoidCallback onPickSource;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hint = theme.textTheme.labelSmall?.copyWith(
      color: theme.colorScheme.onSurface.withValues(alpha: 0.72),
      height: 1.5,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        children: [
          const SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '正在加载「$siteName」…',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (slow)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      jarSource
                          ? '首次使用该 JAR / 加固壳源会自动转换和解包，可能需要几分钟；也可以先切换其他站点。'
                          : '网络较慢或站点无响应，请稍候或切换站点。',
                      style: hint,
                    ),
                  ),
              ],
            ),
          ),
          if (slow)
            TextButton(onPressed: onPickSource, child: const Text('切换站点')),
        ],
      ),
    );
  }
}

class _OnboardingView extends StatelessWidget {
  const _OnboardingView();

  @override
  Widget build(BuildContext context) {
    return EmptyState(
      icon: Icons.video_library_outlined,
      title: '开始使用 MisaTV',
      message: 'MisaTV 不内置影视源。导入自己的 TVBox 订阅后即可浏览和搜索，也可以直接推送播放链接。',
      action: Wrap(
        alignment: WrapAlignment.center,
        spacing: 12,
        runSpacing: 8,
        children: [
          FilledButton.icon(
            onPressed: () => showImportConfigSheet(context),
            icon: const Icon(Icons.add_rounded),
            label: const Text('导入订阅'),
          ),
          OutlinedButton.icon(
            onPressed: () =>
                showDriveSharePushDialog(context, AppScope.of(context)),
            icon: const Icon(Icons.send_rounded),
            label: const Text('推送播放'),
          ),
        ],
      ),
    );
  }
}

class _UnsupportedSourceView extends StatelessWidget {
  const _UnsupportedSourceView({this.site});
  final SourceBean? site;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: EmptyState(
        icon: Icons.extension_off_rounded,
        title: '当前站点暂不支持',
        message: site == null
            ? '这份配置里没有轻量内核可用的 CMS 源'
            : '${site!.displayName}：${site!.unsupportedReason}',
        action: FilledButton.tonalIcon(
          onPressed: () => showSourcePicker(context),
          icon: const Icon(Icons.swap_horiz_rounded),
          label: const Text('切换站点'),
        ),
      ),
    );
  }
}
