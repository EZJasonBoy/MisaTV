import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../app.dart';
import '../parse_play.dart';
import '../../core/platform/window_service.dart';
import '../../core/theme/app_theme.dart';
import '../../models/site_config.dart';
import '../../models/vod.dart';
import '../../services/discover/discover_models.dart';
import '../../services/drive/drive_line_hint.dart';
import '../../services/jar_spider/hyms_native.dart';
import '../../services/player/episode_target.dart';
import '../../services/torrent/torrent_play.dart';
import '../../state/app_state.dart';
import '../open_player.dart';
import '../raw_play.dart';
import '../widgets/drive_login_prompt.dart';
import '../widgets/empty_state.dart';
import '../widgets/hover_marquee_text.dart';
import '../widgets/hyms_captcha_dialog.dart';
import '../widgets/mouse_drag_scroll.dart';
import '../widgets/poster_card.dart';
import '../widgets/poster_image.dart';
import '../immersive/immersive_category_page.dart';
import '../immersive/immersive_detail.dart';
import '../immersive/immersive_widgets.dart';
import 'folder_page.dart';
import 'player_page.dart';

class DetailPage extends StatefulWidget {
  const DetailPage({
    super.key,
    required this.item,
    this.autoPlay = false,
    this.fromStart = false,
    this.initialEpisodeName,
    this.initialEpisodeNumber,
    this.initialStartPositionMs = 0,
  });
  final VodItem item;

  /// 从「继续观看 / 历史」进入时：详情加载完成后直接起播。
  final bool autoPlay;

  /// 配合 [autoPlay]：忽略历史进度，从第一集 / 开头播放。
  final bool fromStart;

  /// 明确目标集（追剧卡片 / 通知点击）：按名称或可信集号定位，
  /// 不再退回历史记录的模糊续播。名称与集号都为空时才按历史。
  final String? initialEpisodeName;
  final int? initialEpisodeNumber;
  final int initialStartPositionMs;

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> {
  final _episodeEntry = FocusNode(debugLabel: 'detail-episode-entry');
  VodDetail? _detail;
  bool _loading = true;
  String? _error;
  String? _flag;
  bool _initialized = false;
  DoubanInfo? _douban;
  DoubanDetailExtra? _extra;

  /// 小窗口详情页背景：优先用补图逻辑找到的高质量横图，失败再退回竖版封面。
  String _backdropUrl = '';
  String _backdropKey = '';

  /// 播放器正在打开（取链 / 压栈）：防止连续点击重复解析、打开多份。
  bool _opening = false;
  int _playSeq = 0;

  /// 详情页内的加载 / 错误遮罩；非空时盖在整个页面上。
  ValueNotifier<_PlayGateState>? _playGate;
  VoidCallback? _gateCancel;
  VoidCallback? _gateConfirm;
  VoidCallback? _gateSwitchSource;

  @override
  void dispose() {
    _episodeEntry.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  SourceBean? _site(AppState app) {
    final config = app.config;
    if (config == null) return null;
    final key = widget.item.sourceKey;
    if (key.isNotEmpty) {
      for (final s in config.sites) {
        if (s.key == key) return s;
      }
    }
    return app.activeSite;
  }

  void _jumpToEpisodes() {
    final anchor = _episodeEntry.context;
    if (anchor == null) return;
    _episodeEntry.requestFocus();
    Scrollable.ensureVisible(
      anchor,
      alignment: 0.4,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  /// 详情页展示名：detailContent 只返回网盘目录时，`detail.name` 通常是第一个
  /// 目录名（如「夸克网盘 51」），要回落到用户点击的资源名。
  String _displayNameOf(VodDetail detail) {
    final itemName = widget.item.name.trim();
    if (detail.flags.isEmpty &&
        detail.folders.isNotEmpty &&
        itemName.isNotEmpty) {
      return itemName;
    }
    final name = detail.name.trim();
    return name.isNotEmpty ? name : itemName;
  }

  Future<void> _loadBackdrop(String name, String year, String altTitle) async {
    final title = name.trim();
    if (title.isEmpty) return;
    final key = '$title|$year|$altTitle';
    if (key == _backdropKey) return;
    _backdropKey = key;
    final app = AppScope.of(context);
    final url = await app.artworkService.backdrop(
      title,
      year: year,
      altTitle: altTitle,
    );
    if (!mounted || key != _backdropKey) return;
    setState(() => _backdropUrl = url ?? '');
  }

  Future<void> _load() async {
    final app = AppScope.of(context);
    final site = _site(app);
    if (site == null) {
      setState(() {
        _loading = false;
        _error = '找不到对应站点，请重新选择站点';
      });
      return;
    }
    if (!app.isSiteUsable(site)) {
      setState(() {
        _loading = false;
        _error = site.unsupportedReason;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      // 用户已经选中条目：先结束仍在跑的聚合搜索，释放被搜索占用的 JAR host，
      // 否则详情 / 取链会排在上百个搜索源后面，表现为点开详情几十秒没反应。
      app.searchService.cancelActiveRound();
      final detail = await app.sourceService.detail(
        site,
        widget.item.id,
        name: widget.item.name,
      );
      if (!mounted) return;
      if (detail == null) {
        setState(() {
          _loading = false;
          _error = '详情为空，可能是源站未返回数据';
        });
        return;
      }
      final history = app.historyFor(detail.sourceKey, detail.id);
      final historyFlag = history != null && detail.flags.contains(history.flag)
          ? history.flag
          : null;
      setState(() {
        _detail = detail;
        _loading = false;
        _flag =
            historyFlag ??
            (detail.flags.isNotEmpty ? detail.flags.first : null);
      });
      unawaited(_loadDouban(detail));
      if (widget.autoPlay) {
        final flag = _flag ?? '';
        final episodes = detail.episodeList(flag);
        if (episodes.isNotEmpty) {
          final explicit = _resolveInitialEpisode(episodes);
          final hasExplicit =
              (widget.initialEpisodeName?.trim().isNotEmpty ?? false) ||
              widget.initialEpisodeNumber != null;
          final sameLine =
              history != null && (history.flag.isEmpty || history.flag == flag);
          final resumeIndex = history?.episodeIndex ?? 0;
          final canResume =
              sameLine && resumeIndex >= 0 && resumeIndex < episodes.length;
          final index =
              explicit ??
              (widget.fromStart ? 0 : (canResume ? resumeIndex : 0));
          final startMs = explicit != null
              ? widget.initialStartPositionMs
              : (widget.fromStart || !canResume ? 0 : history.positionMs);
          if (hasExplicit && explicit == null) {
            // 明确目标已失效：停在此页让用户选集，不能静默用历史或第一集顶替。
            _toast('目标剧集不在当前线路，请手动选择');
          } else {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              unawaited(_playEpisode(index, startMs: startMs));
            });
          }
        }
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  /// 豆瓣元数据：封面 / 简介 / 评分 / 相关推荐 / 影评。失败不影响选集与播放。
  Future<void> _loadDouban(VodDetail detail) async {
    final app = AppScope.of(context);
    final name = _displayNameOf(detail);
    if (name.isEmpty) return;
    final info = await app.discoverService.loadInfo(name, year: detail.year);
    if (!mounted) return;
    if (info != null) {
      setState(() => _douban = info);
    }
    unawaited(_loadBackdrop(name, detail.year, info?.originalTitle ?? ''));
    final extra = await app.discoverService.loadDetailExtra(
      name,
      year: detail.year,
    );
    if (!mounted) return;
    if (extra != null) setState(() => _extra = extra);
  }

  /// 点演员 / 推荐条目 → 回主界面并执行一次全源搜索。
  void _search(String keyword) {
    final k = keyword.trim();
    if (k.isEmpty) return;
    final app = AppScope.of(context);
    app.requestSearch(k);
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  void _openCover(ImageProvider image) {
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(24),
        child: GestureDetector(
          onTap: () => Navigator.of(ctx).pop(),
          child: InteractiveViewer(
            maxScale: 4,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Image(
                image: image,
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 简介超出详情页红框区域时，用与影评相同的弹窗展示全文。
  void _showFullIntro(String name, String text, {required bool fromDouban}) {
    if (text.trim().isEmpty) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          name.trim().isEmpty
              ? (fromDouban ? '简介 · 豆瓣' : '简介')
              : '$name · ${fromDouban ? '豆瓣简介' : '简介'}',
        ),
        content: SizedBox(
          width: 620,
          child: SingleChildScrollView(
            child: SelectableText(
              text,
              style: const TextStyle(
                fontFamily: AppTheme.bodyFontFamily,
                fontFamilyFallback: AppTheme.bodyFontFamilyFallback,
                height: 1.7,
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  void _showReview(DoubanReviewItem review) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(review.title),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  [
                    if (review.author.isNotEmpty) review.author,
                    if (review.rating != null)
                      '${review.rating!.toStringAsFixed(1)} 星',
                    if (review.useful > 0) '有用 ${review.useful}',
                    if (review.date.isNotEmpty) review.date,
                  ].join(' · '),
                  style: Theme.of(ctx).textTheme.labelSmall?.copyWith(
                    color: Theme.of(ctx).colorScheme.onSurface
                        .withValues(alpha: 0.70),
                  ),
                ),
                const SizedBox(height: 12),
                SelectableText(
                  review.abstract,
                  style: const TextStyle(
                    fontFamily: AppTheme.bodyFontFamily,
                    fontFamilyFallback: AppTheme.bodyFontFamilyFallback,
                    height: 1.7,
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  /// 明确目标集定位：先精确名称，再按可信集号（季+集）匹配；
  /// 特别篇/未知集号不退回数组下标，避免线路顺序变化导致错播。
  int? _resolveInitialEpisode(List<Episode> episodes) =>
      resolveEpisodeIndexForTarget(
        episodes: episodes,
        name: widget.initialEpisodeName,
        number: widget.initialEpisodeNumber,
      );

  /// 打开播放器：先在详情页遮罩下取链 / 解析 / 登录，成功后带已解析地址
  /// 进入播放器；失败或超时则在同一个遮罩里显示错误。
  Future<void> _playEpisode(
    int index, {
    int startMs = 0,
    bool allowLogin = true,
    bool resumeHistory = true,
  }) async {
    final app = AppScope.of(context);
    final site = _site(app);
    final detail = _detail;
    final config = app.config;
    if (site == null || detail == null || config == null || _opening) return;
    final seq = ++_playSeq;
    final flag = _flag ?? (detail.flags.isNotEmpty ? detail.flags.first : '');
    final episodes = detail.episodeList(flag);
    if (index < 0 || index >= episodes.length) {
      _toast('这一集没有可播放地址');
      return;
    }
    // 线路名就写明是哪个网盘时，先补登录再解析：只查本地账号，不联网，不会拖慢打开。
    // 可选增强（哔哩）不拦：没 Cookie 也能播 360P / 480P，只是画质低。
    final hint = driveHintFromFlag(flag);
    if (allowLogin &&
        !(site.isJarSpider &&
            app.sourceService.jar.supportsWindowsNativePlaybackScan(flag)) &&
        hint != null &&
        hint.supported &&
        !hint.optional &&
        !app.hasDriveAccount(hint.provider)) {
      final ready = await promptDriveLogin(context, hint);
      if (!mounted) return;
      if (!ready) {
        _toast('未登录${hint.name}，已取消播放');
        return;
      }
    }
    if (!mounted) return;
    var effectiveStartMs = startMs;
    if (effectiveStartMs <= 0 && resumeHistory) {
      final history = app.historyFor(detail.sourceKey, detail.id);
      if (history != null &&
          history.episodeIndex == index &&
          history.positionMs > 0 &&
          (history.durationMs <= 0 ||
              history.positionMs < history.durationMs - 15000)) {
        effectiveStartMs = history.positionMs;
      }
    }
    _opening = true;
    try {
      await _openPlayerWithLoading(
        site: site,
        detail: detail,
        flag: flag,
        index: index,
        episodes: episodes,
        startMs: effectiveStartMs,
        allowLogin: allowLogin,
      );
    } finally {
      // 取消后用户可能马上重新点播放：旧请求收尾时不能把新一轮的锁清掉。
      if (_playSeq == seq) _opening = false;
    }
    if (mounted) setState(() {});
  }

  /// 在详情页盖一层加载框，先把播放地址取好再进播放器。
  ///
  /// 20 秒后加载框出现「取消」；取链 / 解析 / 超时会原地变成错误提示，
  /// 点「确定」关闭后仍停留在详情页。
  Future<void> _openPlayerWithLoading({
    required SourceBean site,
    required VodDetail detail,
    required String flag,
    required int index,
    required List<Episode> episodes,
    required int startMs,
    required bool allowLogin,
  }) async {
    final app = AppScope.of(context);
    final config = app.config;
    if (config == null) return;

    // The standalone player owns a separate Flutter isolate and its own
    // JarSpiderService. Start playback there so the first QR authorization and
    // later episode switches share that same authenticated JVM.
    if (site.isJarSpider &&
        app.sourceService.jar.supportsWindowsNativePlaybackScan(flag) &&
        shouldUseStandalonePlayer(app)) {
      await openVodPlayer(
        context,
        app,
        PlayerSession(
          detail: detail,
          site: site,
          flag: flag,
          episodeIndex: index,
          episodes: episodes,
          startPositionMs: startMs,
        ),
        rootNavigator: true,
      );
      return;
    }

    var cancelled = false;
    var stopped = false;
    final gate = ValueNotifier<_PlayGateState>(const _PlayGateState.loading());
    final dismissed = Completer<void>();
    Timer? cancelHintTimer;

    void removeGate() {
      cancelHintTimer?.cancel();
      if (!mounted) return;
      setState(() {
        if (_playGate == gate) {
          _playGate = null;
          _gateCancel = null;
          _gateConfirm = null;
          _gateSwitchSource = null;
        }
      });
    }

    void completeDismissed() {
      if (!dismissed.isCompleted) dismissed.complete();
    }

    /// 取链失败时按片名回主界面做全源搜索，用户可直接换到别的源。
    void switchSource() {
      if (cancelled || !mounted) return;
      final name = detail.name.trim().isEmpty
          ? widget.item.name.trim()
          : detail.name.trim();
      if (name.isEmpty) return;
      cancelled = true;
      if (site.isJarSpider &&
          app.sourceService.jar.supportsWindowsNativePlaybackScan(flag)) {
        unawaited(app.sourceService.jar.stopPlayback());
      }
      removeGate();
      _search(name);
    }

    _gateSwitchSource = switchSource;

    void showError(String title, String message) {
      stopped = true;
      if (cancelled || !mounted || _playGate != gate) return;
      cancelHintTimer?.cancel();
      gate.value = _PlayGateState.error(
        title,
        message.isEmpty ? '没有可用的播放地址' : message,
      );
    }

    _gateCancel = () {
      if (cancelled) return;
      cancelled = true;
      stopped = true;
      if (site.isJarSpider &&
          app.sourceService.jar.supportsWindowsNativePlaybackScan(flag)) {
        unawaited(app.sourceService.jar.stopPlayback());
      }
      _opening = false;
      cancelHintTimer?.cancel();
      removeGate();
      completeDismissed();
      _toast('已取消加载');
    };
    _gateConfirm = () {
      removeGate();
      completeDismissed();
    };
    setState(() => _playGate = gate);

    // 不等到整体超时才让用户脱身：20 秒后加载框出现取消。
    cancelHintTimer = Timer(const Duration(seconds: 20), () {
      if (cancelled || !mounted || _playGate != gate) return;
      gate.value = const _PlayGateState.loading(canCancel: true);
    });

    final timeout = site.isJarSpider
        ? const Duration(minutes: 5)
        : (site.type == 3
              ? const Duration(seconds: 90)
              : const Duration(seconds: 45));
    final started = DateTime.now();
    PlayResult? play;
    try {
      play = await _resolvePlayForGate(
        app: app,
        site: site,
        config: config,
        flag: flag,
        episode: episodes[index],
        allowLogin: allowLogin,
        isCancelled: () => stopped,
      ).timeout(timeout);
    } on TimeoutException {
      if (!cancelled &&
          site.isJarSpider &&
          app.sourceService.jar.supportsWindowsNativePlaybackScan(flag)) {
        unawaited(app.sourceService.jar.stopPlayback());
      }
      showError(
        '加载超时',
        '资源加载超过 ${timeout.inMinutes >= 2 ? '${timeout.inMinutes} 分钟' : '${timeout.inSeconds} 秒'}'
            '仍未完成，请换线路或稍后重试。',
      );
    } catch (e) {
      showError('播放失败', e.toString());
    }

    if (cancelled || !mounted) {
      gate.dispose();
      return;
    }
    // 极快的直链会让加载框一闪而过；至少展示 400ms，让点击有明确反馈。
    final elapsed = DateTime.now().difference(started);
    const minShow = Duration(milliseconds: 400);
    if (elapsed < minShow) {
      await Future<void>.delayed(minShow - elapsed);
      if (cancelled || !mounted) {
        gate.dispose();
        return;
      }
    }

    if (play == null || !play.playable) {
      // 磁力链接直接交给内置 BT 引擎：这是「新6V|磁力」这类源的主要播放方式，
      // 走普通播放器只会得到「不可用」并触发自动换源。
      final magnet = _magnetLinkOf(play);
      if (magnet.isNotEmpty) {
        removeGate();
        completeDismissed();
        gate.dispose();
        await _playMagnet(magnet);
        return;
      }
      // 其它外部链接（ed2k / ftp / 迅雷专用链等）保留 BT 播放 / 复制链接操作。
      if (play != null && play.externalLink.isNotEmpty) {
        removeGate();
        completeDismissed();
        gate.dispose();
        await _showUnplayable(play);
        return;
      }
      // 开启自动换线时，首条线路取链失败也进播放器页：由它继续尝试下一条
      // 线路，再不行搜索其他源的同名资源。否则详情页会在这里直接卡死。
      if (app.playerSettings.autoSwitchLine) {
        removeGate();
        completeDismissed();
        gate.dispose();
        if (!mounted) return;
        await openVodPlayer(
          context,
          app,
          PlayerSession(
            detail: detail,
            site: site,
            flag: flag,
            episodeIndex: index,
            episodes: episodes,
            initialPlay: play,
            startPositionMs: startMs,
          ),
          rootNavigator: true,
        );
        return;
      }
      if (!gate.value.error) {
        showError(
          '播放失败',
          play?.message.isNotEmpty == true ? play!.message : '没有可用的播放地址',
        );
      }
      // 等用户点「确定」再收起加载框。
      await dismissed.future;
      removeGate();
      gate.dispose();
      return;
    }

    removeGate();
    completeDismissed();
    gate.dispose();
    if (cancelled || !mounted) return;
    // 外部播放器判断已统一收敛到 openVodPlayer（所有入口共用一条路径），
    // 这里不再单独试一次，否则会重复拉起播放器。
    if (!mounted) return;
    await openVodPlayer(
      context,
      app,
      PlayerSession(
        detail: detail,
        site: site,
        flag: flag,
        episodeIndex: index,
        episodes: episodes,
        initialPlay: play,
        startPositionMs: startMs,
      ),
      rootNavigator: true,
    );
  }

  Future<PlayResult> _resolvePlayForGate({
    required AppState app,
    required SourceBean site,
    required SiteConfig config,
    required String flag,
    required Episode episode,
    required bool allowLogin,
    required bool Function() isCancelled,
  }) async {
    var canLogin = allowLogin;
    PlayResult play = const PlayResult(url: '');
    for (var attempt = 0; attempt < 2; attempt++) {
      HymsNative.captchaHandler = (url) {
        if (!mounted) return Future.value(null);
        return showHymsCaptchaDialog(context, url);
      };
      try {
        play = await app.sourceService.resolvePlay(
          site: site,
          config: config,
          flag: flag,
          rawUrl: episode.url,
          jarReady: app.jarReady,
        );
      } finally {
        HymsNative.captchaHandler = null;
      }
      if (isCancelled() || !mounted) return play;
      if (play.parse != 0 && play.externalLink.isEmpty) {
        play = await resolveParsedPlay(
          context,
          app,
          site,
          play,
          rawUrl: episode.url,
        );
        if (isCancelled() || !mounted) return play;
      }
      play = await app.unwrapPlayPage(play);
      if (isCancelled() || !mounted) return play;
      if (play.playable || !canLogin) return play;

      final hint = driveHintFromMessage(play.message);
      if (hint == null || !hint.supported || hint.optional) return play;
      final token = (app.driveAccounts[hint.provider]?.extra['uctvToken'] ?? '')
          .trim();
      final ready =
          app.hasDriveAccount(hint.provider) &&
          (!hint.needsToken || token.isNotEmpty);
      if (ready) return play;
      final ok = await promptDriveLogin(context, hint, message: play.message);
      if (isCancelled() || !mounted) return play;
      if (!ok) return play;
      canLogin = false;
    }
    return play;
  }

  /// 从取链结果里找磁力地址（url / externalLink / 错误说明里都可能出现）。
  String _magnetLinkOf(PlayResult? play) {
    if (play == null) return '';
    for (final candidate in [play.url, play.externalLink]) {
      final text = candidate.trim();
      if (RegExp(r'^magnet:', caseSensitive: false).hasMatch(text)) {
        return text;
      }
    }
    final match = RegExp(
      r"magnet:\?[^\s<>']+",
      caseSensitive: false,
    ).firstMatch(play.message);
    return match?.group(0) ?? '';
  }

  Future<void> _showUnplayable(PlayResult play) async {
    final external = play.externalLink.trim();
    final isMagnet = RegExp(
      r'^magnet:',
      caseSensitive: false,
    ).hasMatch(external);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('暂时无法播放'),
        content: Text(play.message.isEmpty ? '没有可用的播放地址' : play.message),
        actions: [
          if (isMagnet)
            FilledButton.tonalIcon(
              onPressed: () {
                Navigator.of(ctx).pop();
                unawaited(_playMagnet(external));
              },
              icon: const Icon(Icons.download_rounded),
              label: const Text('BT 播放'),
            ),
          if (play.externalLink.isNotEmpty)
            TextButton.icon(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: play.externalLink));
                if (ctx.mounted) {
                  Navigator.of(ctx).pop();
                  _toast('链接已复制到剪贴板');
                }
              },
              icon: const Icon(Icons.copy_rounded),
              label: const Text('复制链接'),
            ),
          FilledButton.tonalIcon(
            onPressed: () {
              final name = (_detail?.name ?? widget.item.name).trim();
              if (name.isEmpty) return;
              Navigator.of(ctx).pop();
              _search(name);
            },
            icon: const Icon(Icons.swap_horiz_rounded),
            label: const Text('换源'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  /// 磁力播放：优先迅雷云盘离线下载，失败回退 aria2；再按容器选择内置或外部播放器。
  Future<void> _playMagnet(String magnet) async {
    final app = AppScope.of(context);
    final torrent = app.torrentPlay;
    final name = _detail?.name ?? widget.item.name;
    if (torrent == null) {
      _toast('当前平台没有内置 BT 引擎');
      return;
    }
    final progress = ValueNotifier<String>('正在准备磁力播放…');
    var cancelled = false;
    var dialogClosed = false;
    void closeDialog() {
      if (dialogClosed) return;
      dialogClosed = true;
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
    }

    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _BtPreparingDialog(
          status: progress,
          onCancel: () {
            if (cancelled) return;
            cancelled = true;
            closeDialog();
          },
        ),
      ),
    );
    BtPlayOutcome outcome;
    try {
      outcome = await torrent.open(
        magnet,
        title: name,
        isCancelled: () => cancelled,
        onProgress: (message) {
          if (!cancelled && !dialogClosed) progress.value = message;
        },
      );
    } catch (e) {
      outcome = BtPlayOutcome.unsupported('$e');
    }
    if (!mounted) return;
    closeDialog();
    // 用户已取消：后台任务已中止，不再弹任何结果提示。
    if (cancelled) return;
    final provider = outcome.provider.isEmpty ? 'BT' : outcome.provider;
    if (outcome.kind == BtPlayKind.inline) {
      await openRawPlayback(
        context,
        title: outcome.title.isEmpty ? name : outcome.title,
        subtitle: '磁力 · $provider',
        episodes: [Episode(name: '正片', url: outcome.url)],
        sourceKey: 'bt:${outcome.infoHash}',
        flag: provider,
      );
    } else if (outcome.kind == BtPlayKind.external) {
      _toast('已在 ${outcome.player} 中打开（${outcome.title}）');
    } else {
      await _showBtUnsupported(outcome.reason, magnet);
    }
  }

  Future<void> _showBtUnsupported(String reason, String magnet) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('磁力暂时无法播放'),
        content: Text(reason.isEmpty ? '未知原因' : reason),
        actions: [
          TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: magnet));
              if (ctx.mounted) {
                Navigator.of(ctx).pop();
                _toast('磁力链接已复制，可交给下载工具');
              }
            },
            icon: const Icon(Icons.copy_rounded),
            label: const Text('复制磁力'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// 线路对应的网盘本机能不能直接扫码、现在是否还没登录（决定是否挂锁）。
  ///
  /// 可选增强（哔哩）不挂锁：没 Cookie 也能播，挂锁只会误导用户以为不能点。
  bool _needsLogin(AppState app, String flag) {
    final hint = driveHintFromFlag(flag);
    return hint != null &&
        hint.supported &&
        !hint.optional &&
        !app.hasDriveAccount(hint.provider);
  }

  /// 演职员名单：豆瓣演员表（已按源顺序过滤并带饰演角色）优先；
  /// 豆瓣还没返回时先显示源字段，过滤掉明显的职务 / 角色说明。
  List<DoubanCastMember> _castMembers(VodDetail detail) {
    final douban = _douban;
    if (douban != null && douban.cast.isNotEmpty) return douban.cast;

    final out = <DoubanCastMember>[];
    final seen = <String>{};
    for (final part in detail.actor.split(RegExp(r'[,，/、;；|]+'))) {
      final name = castNameFromToken(part);
      if (name == null || !seen.add(name)) continue;
      out.add(DoubanCastMember(name: name));
    }
    return out;
  }

  /// 沉浸模式没有 AppBar，加载中 / 加载失败也必须保留返回入口。
  Widget _immersiveBackButton(BuildContext context) {
    return TextButton.icon(
      onPressed: () => Navigator.of(context).pop(),
      icon: const Icon(Icons.arrow_back_rounded, size: 18),
      label: const Text('返回'),
      style: TextButton.styleFrom(
        foregroundColor: Colors.white,
        backgroundColor: Colors.black.withValues(alpha: 0.45),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
      ),
    );
  }

  /// 普通版沉浸详情沿用完整取链、网盘登录和播放流程。
  Widget _buildImmersive(BuildContext context, AppState app) {
    final immersive = immersiveTheme(context);
    final detail = _detail;
    final douban = _douban;
    final item = widget.item;
    // 个别 JAR 源（如立播）详情页字段会解析成空：标题 / 海报回落到列表项，
    // 否则沉浸详情页会只剩背景和按钮，看起来像「文字和封面都没了」。
    final name = detail == null ? item.name : _displayNameOf(detail);
    final year = [detail?.year, douban?.year, item.year]
        .whereType<String>()
        .map((value) => value.trim())
        .firstWhere(_validYear, orElse: () => '');
    final poster = (detail?.cleanPic.isNotEmpty ?? false)
        ? detail!.cleanPic
        : (douban?.coverUrl.isNotEmpty == true
              ? douban!.coverUrl
              : item.cleanPic);
    final site = _site(app);

    if (_loading || (detail == null && _error == null)) {
      return Theme(
        data: immersiveTheme(context),
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            children: [
              Positioned.fill(
                child: ImmersiveBackdrop(
                  title: name,
                  year: year,
                  altTitle: douban?.originalTitle ?? '',
                  fallback: poster,
                ),
              ),
              const Center(child: CircularProgressIndicator()),
              Positioned(
                top: 24,
                left: 24,
                child: _immersiveBackButton(context),
              ),
            ],
          ),
        ),
      );
    }
    if (_error != null || detail == null) {
      return Theme(
        data: immersiveTheme(context),
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            children: [
              Positioned.fill(
                child: ImmersiveBackdrop(
                  title: name,
                  year: year,
                  altTitle: douban?.originalTitle ?? '',
                  fallback: poster,
                ),
              ),
              Center(
                child: ImmersiveEmpty(
                  title: '详情加载失败',
                  message: _error ?? '没有拿到详情数据',
                  action: FilledButton.tonal(
                    autofocus: true,
                    onPressed: () => _load(),
                    child: const Text('重试'),
                  ),
                ),
              ),
              Positioned(
                top: 24,
                left: 24,
                child: _immersiveBackButton(context),
              ),
            ],
          ),
        ),
      );
    }

    final flag = _flag ?? (detail.flags.isNotEmpty ? detail.flags.first : '');
    final episodes = detail.episodeList(flag);
    final history = app.historyFor(detail.sourceKey, detail.id);
    final genres = douban?.genres.isNotEmpty == true
        ? douban!.genres.take(4).toList()
        : detail.type
              .split(RegExp(r'[,，/、]'))
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .take(4)
              .toList();
    final intro = detail.des.trim().isNotEmpty
        ? _cleanIntroText(detail.des)
        : _cleanIntroText(douban?.intro ?? '');
    final sameLine =
        history != null && (history.flag.isEmpty || history.flag == flag);
    final currentIndex =
        sameLine &&
            history.episodeIndex >= 0 &&
            history.episodeIndex < episodes.length
        ? history.episodeIndex
        : -1;
    final rating = douban?.rating;

    /// `detailContent` 返回的网盘目录：进入沉浸分类页继续逐层展开。
    void openFolder(VodItem folder) {
      final target = site;
      if (target == null) {
        _toast('找不到该目录所属的站点');
        return;
      }
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ImmersiveCategoryPage(
            site: target,
            sortClass: SortClass(id: folder.id, name: folder.name),
          ),
        ),
      );
    }

    final gate = _playGate;
    return MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(app.playerSettings.immersiveFontScale),
      ),
      child: Theme(
        data: immersive,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            fit: StackFit.expand,
            children: [
              ImmersiveDetail(
                title: name,
                source: site?.displayName ?? item.sourceName,
                backdrop: ImmersiveBackdrop(
                  title: name,
                  year: year,
                  altTitle: douban?.originalTitle ?? '',
                  fallback: poster,
                ),
                metadata: [
                  if (rating != null && rating > 0)
                    '豆瓣 ${rating.toStringAsFixed(1)}',
                  if (year.isNotEmpty) year,
                  if (episodes.isNotEmpty) '${episodes.length} 集',
                  ...genres,
                ].join('   ·   '),
                intro: intro,
                cast: _castMembers(detail).take(8).toList(),
                recommendations:
                    _extra?.recommendations.take(10).toList() ?? const [],
                detail: detail,
                flag: flag,
                currentIndex: currentIndex,
                positionMs: currentIndex >= 0 ? history!.positionMs : 0,
                favorite: app.isFavorite(detail.sourceKey, detail.id),
                onFavorite: () async {
                  final added = await app.toggleFavorite(detail, site);
                  if (mounted) _toast(added ? '已加入收藏' : '已取消收藏');
                },
                onSearch: _search,
                onFolder: openFolder,
                onFlag: (next) => setState(() => _flag = next),
                onPlay: (index, fromStart) =>
                    _playEpisode(index, resumeHistory: !fromStart && sameLine),
              ),
              if (gate != null)
                PopScope(
                  canPop: false,
                  onPopInvokedWithResult: (didPop, _) {
                    if (!didPop) _gateCancel?.call();
                  },
                  child: FocusScope(
                    autofocus: true,
                    child: _PlayGateOverlay(
                      state: gate,
                      onCancel: _gateCancel ?? () {},
                      onConfirm: _gateConfirm ?? () {},
                      onSwitchSource: _gateSwitchSource ?? () {},
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  bool _validYear(String raw) {
    final value = int.tryParse(raw.trim());
    return value != null && value >= 1900 && value <= 2100;
  }

  /// 源站简介常带 `&nbsp;` / HTML 标签；大屏简介区只显示纯文本。
  String _cleanIntroText(String raw) {
    var text = raw.replaceAll(RegExp(r'<[^>]*>'), ' ');
    const entities = {
      '&nbsp;': ' ',
      '&amp;': '&',
      '&quot;': '"',
      '&#39;': "'",
      '&lt;': '<',
      '&gt;': '>',
      '&ldquo;': '“',
      '&rdquo;': '”',
      '&hellip;': '…',
      '&mdash;': '—',
    };
    for (final entry in entities.entries) {
      text = text.replaceAll(entry.key, entry.value);
    }
    return text.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    if (app.playerSettings.immersiveMode) {
      return _buildImmersive(context, app);
    }
    final theme = Theme.of(context);
    final detail = _detail;
    final douban = _douban;
    final history = detail == null
        ? null
        : app.historyFor(detail.sourceKey, detail.id);
    final introText = detail == null
        ? ''
        : (detail.des.trim().isNotEmpty
              ? detail.des.trim()
              : (douban?.intro.trim() ?? ''));
    final cast = detail == null
        ? const <DoubanCastMember>[]
        : _castMembers(detail);

    return Scaffold(
      extendBodyBehindAppBar: true,
      body: Stack(
        children: [
          SafeArea(
            child: Column(
              children: [
                _TopBar(
                  title: detail == null
                      ? widget.item.name
                      : _site(app)?.displayName ?? '影片详情',
                  favorite:
                      detail != null &&
                      app.isFavorite(detail.sourceKey, detail.id),
                  onBack: () => Navigator.of(context).pop(),
                  onFavorite: detail == null
                      ? null
                      : () async {
                          final next = await app.toggleFavorite(
                            detail,
                            _site(app),
                          );
                          if (!mounted) return;
                          _toast(next ? '已加入收藏' : '已取消收藏');
                        },
                  onCopy: () async {
                    await Clipboard.setData(
                      ClipboardData(text: detail?.name ?? widget.item.name),
                    );
                    _toast('名称已复制');
                  },
                ),
                Expanded(
                  child: _loading
                      ? const Center(child: CircularProgressIndicator())
                      : _error != null
                      ? Center(
                          child: EmptyState(
                            icon: Icons.error_outline_rounded,
                            title: '详情加载失败',
                            message: _error,
                            action: Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              alignment: WrapAlignment.center,
                              children: [
                                FilledButton.tonalIcon(
                                  onPressed: _load,
                                  icon: const Icon(Icons.refresh_rounded),
                                  label: const Text('重试'),
                                ),
                                if (widget.item.name.trim().isNotEmpty)
                                  TextButton.icon(
                                    onPressed: () => _search(widget.item.name),
                                    icon: const Icon(Icons.search_rounded),
                                    label: const Text('全源搜索'),
                                  ),
                              ],
                            ),
                          ),
                        )
                      : detail == null
                      ? const EmptyState(
                          icon: Icons.movie_outlined,
                          title: '没有详情数据',
                        )
                      : LayoutBuilder(
                          builder: (context, constraints) {
                            final width = constraints.maxWidth;
                            final narrow = width < 760;
                            final margin = narrow
                                ? AppTheme.pageGutter(width)
                                : ((width - 1160) / 2).clamp(
                                    36.0,
                                    double.infinity,
                                  );
                            final episodes = detail.episodeList(_flag ?? '');
                            final folders = detail.folders;
                            // detailContent 只有网盘目录、没有可播线路：
                            // 选集区改为目录列表，不再显示「暂无选集」。
                            final folderOnly =
                                folders.isNotEmpty &&
                                episodes.isEmpty &&
                                detail.flags.isEmpty;
                            final cover = PosterImage(
                              name: _displayNameOf(detail),
                              year: detail.year,
                              sources: [
                                if (narrow && _backdropUrl.isNotEmpty)
                                  (_backdropUrl, const <String, String>{}),
                                (detail.cleanPic, detail.picHeaders),
                                (
                                  douban?.coverUrl ?? '',
                                  const <String, String>{},
                                ),
                                (widget.item.cleanPic, widget.item.picHeaders),
                              ],
                              cacheWidth: narrow ? 900 : 720,
                              onPreview: _openCover,
                              placeholder: ColoredBox(
                                color: theme.colorScheme.surfaceContainerLow,
                                child: Icon(
                                  Icons.movie_outlined,
                                  size: narrow ? 42 : 64,
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            );
                            final intro = _HeaderIntro(
                              text: introText,
                              fromDouban: detail.des.trim().isEmpty,
                              maxLines: narrow ? 4 : 3,
                              onExpand: () => _showFullIntro(
                                _displayNameOf(detail),
                                introText,
                                fromDouban: detail.des.trim().isEmpty,
                              ),
                            );
                            final header = _DetailHeader(
                              detail: detail,
                              douban: douban,
                              narrow: narrow,
                              title: _displayNameOf(detail),
                              showPlay: episodes.isNotEmpty,
                              episodeName:
                                  history?.flag == _flag && episodes.length > 1
                                  ? history?.episodeName ?? ''
                                  : '',
                              onPlay: () {
                                final index =
                                    history != null &&
                                        history.episodeIndex >= 0 &&
                                        history.episodeIndex <
                                            detail
                                                .episodeList(_flag ?? '')
                                                .length
                                    ? history.episodeIndex
                                    : 0;
                                _playEpisode(
                                  index,
                                  startMs: history?.positionMs ?? 0,
                                );
                              },
                              playLabel: history != null ? '继续播放' : '播放',
                              progress: history?.progress ?? 0,
                            );
                            final body = Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (!narrow) header,
                                if (!narrow && introText.isNotEmpty) ...[
                                  const SizedBox(height: 22),
                                  intro,
                                ],
                                SizedBox(height: narrow ? 14 : 26),
                                Row(
                                  children: [
                                    if (episodes.length > 1)
                                      TextButton.icon(
                                        key: const ValueKey(
                                          'detail-jump-episodes',
                                        ),
                                        style: TextButton.styleFrom(
                                          minimumSize: const Size(0, 48),
                                          visualDensity: VisualDensity.standard,
                                          padding: EdgeInsets.zero,
                                          foregroundColor:
                                              theme.colorScheme.onSurface,
                                          textStyle:
                                              theme.textTheme.titleMedium,
                                        ),
                                        onPressed: _jumpToEpisodes,
                                        iconAlignment: IconAlignment.end,
                                        icon: const Icon(
                                          Icons.keyboard_arrow_down_rounded,
                                          size: 18,
                                        ),
                                        label: Text('选集  ${episodes.length}'),
                                      )
                                    else
                                      Text(
                                        folderOnly ? '网盘目录' : '播放列表',
                                        style: theme.textTheme.titleMedium,
                                      ),
                                    const SizedBox(width: 16),
                                    Expanded(
                                      child: ScrollConfiguration(
                                        behavior:
                                            const MouseDragScrollBehavior(),
                                        child: SingleChildScrollView(
                                          scrollDirection: Axis.horizontal,
                                          child: ConstrainedBox(
                                            constraints: const BoxConstraints(
                                              minHeight: 48,
                                            ),
                                            child: Row(
                                              children: [
                                                for (final flag in detail.flags)
                                                  _LineTab(
                                                    label: flag,
                                                    selected: _flag == flag,
                                                    locked: _needsLogin(
                                                      app,
                                                      flag,
                                                    ),
                                                    onTap: () => setState(
                                                      () => _flag = flag,
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                if (folders.isNotEmpty) ...[
                                  const SizedBox(height: 12),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: [
                                      for (final folder in folders)
                                        OutlinedButton.icon(
                                          onPressed: () =>
                                              openFolderBrowse(context, folder),
                                          icon: const Icon(
                                            Icons.folder_rounded,
                                            size: 18,
                                          ),
                                          label: ConstrainedBox(
                                            constraints: const BoxConstraints(
                                              maxWidth: 240,
                                            ),
                                            child: Text(
                                              folder.name.trim().isEmpty
                                                  ? '未命名目录'
                                                  : folder.name,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ],
                                if (!folderOnly) ...[
                                  const SizedBox(height: 8),
                                  _EpisodeGrid(
                                    entry: _episodeEntry,
                                    episodes: episodes,
                                    currentIndex: history?.flag == _flag
                                        ? history?.episodeIndex
                                        : null,
                                    onTap: (index) => _playEpisode(index),
                                  ),
                                ],
                                if (!folderOnly &&
                                    (detail.flags.isEmpty ||
                                        episodes.isEmpty)) ...[
                                  const SizedBox(height: 6),
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          '该源没有可播剧集，换一个源试试',
                                          style: theme.textTheme.bodySmall
                                              ?.copyWith(
                                                color: theme
                                                    .colorScheme
                                                    .onSurface
                                                    .withValues(alpha: 0.55),
                                              ),
                                        ),
                                      ),
                                      TextButton.icon(
                                        onPressed: () =>
                                            _search(_displayNameOf(detail)),
                                        icon: const Icon(
                                          Icons.search_rounded,
                                          size: 18,
                                        ),
                                        label: const Text('进入聚合搜索'),
                                      ),
                                    ],
                                  ),
                                ],
                                if (narrow && introText.isNotEmpty)
                                  _DetailSection(child: intro),
                                if (cast.isNotEmpty) ...[
                                  _DetailSection(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Text(
                                              '演职员',
                                              style:
                                                  theme.textTheme.titleMedium,
                                            ),
                                            const SizedBox(width: 8),
                                            Flexible(
                                              child: Text(
                                                '点击搜索相关作品',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: theme.textTheme.bodySmall
                                                    ?.copyWith(
                                                      color: theme
                                                          .colorScheme
                                                          .onSurfaceVariant,
                                                    ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 12),
                                        SizedBox(
                                          height:
                                              112 +
                                              MediaQuery.textScalerOf(context)
                                                  .scale(32),
                                          child: ScrollConfiguration(
                                            behavior:
                                                const MouseDragScrollBehavior(),
                                            child: ListView.separated(
                                              scrollDirection: Axis.horizontal,
                                              padding: EdgeInsets.zero,
                                              itemCount: cast.length,
                                              separatorBuilder: (_, _) =>
                                                  const SizedBox(width: 10),
                                              itemBuilder: (context, index) {
                                                final member = cast[index];
                                                return _CastCard(
                                                  member: member,
                                                  onTap: () =>
                                                      _search(member.name),
                                                );
                                              },
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                                if (_extra != null) ...[
                                  _DoubanExtraPanel(
                                    extra: _extra!,
                                    onSearch: _search,
                                    onOpenReview: _showReview,
                                  ),
                                ],
                              ],
                            );
                            if (narrow) {
                              final artHeight = (width * 0.6).clamp(
                                170.0,
                                268.0,
                              );
                              // 图片跟着正文一起滚出视口，标题位置不随图片异步加载而移动。
                              return SingleChildScrollView(
                                child: Stack(
                                  children: [
                                    Positioned(
                                      top: 0,
                                      left: 0,
                                      right: 0,
                                      height: artHeight,
                                      child: Stack(
                                        fit: StackFit.expand,
                                        children: [
                                          cover,
                                          IgnorePointer(
                                            child: DecoratedBox(
                                              decoration: BoxDecoration(
                                                gradient: LinearGradient(
                                                  begin: Alignment.topCenter,
                                                  end: Alignment.bottomCenter,
                                                  stops: const [0.5, 0.86, 1],
                                                  colors: [
                                                    theme
                                                        .scaffoldBackgroundColor
                                                        .withValues(alpha: 0),
                                                    theme
                                                        .scaffoldBackgroundColor
                                                        .withValues(
                                                          alpha: 0.84,
                                                        ),
                                                    theme
                                                        .scaffoldBackgroundColor,
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Padding(
                                      padding: EdgeInsets.fromLTRB(
                                        margin,
                                        artHeight - 34,
                                        margin,
                                        36,
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [header, body],
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            }
                            return SingleChildScrollView(
                              padding: EdgeInsets.fromLTRB(
                                margin,
                                width < 1000 ? 20 : 40,
                                margin,
                                48,
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  SizedBox(
                                    width: (width - margin * 2) * 0.33,
                                    child: AspectRatio(
                                      aspectRatio: 2 / 3,
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(8),
                                        child: cover,
                                      ),
                                    ),
                                  ),
                                  SizedBox(width: width < 1000 ? 32 : 56),
                                  Expanded(child: body),
                                ],
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
          if (_playGate != null)
            Positioned.fill(
              child: _PlayGateOverlay(
                state: _playGate!,
                onCancel: _gateCancel ?? () {},
                onConfirm: _gateConfirm ?? () {},
                onSwitchSource: _gateSwitchSource ?? () {},
              ),
            ),
        ],
      ),
    );
  }
}

class _DetailSection extends StatelessWidget {
  const _DetailSection({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Divider(
          height: 40,
          color: Theme.of(context).colorScheme.outlineVariant
              .withValues(alpha: 0.5),
        ),
        child,
      ],
    );
  }
}

class _LineTab extends StatelessWidget {
  const _LineTab({
    required this.label,
    required this.selected,
    required this.locked,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool locked;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = selected ? scheme.onSurface : scheme.onSurfaceVariant;
    return Semantics(
      selected: selected,
      child: TextButton(
        style: TextButton.styleFrom(
          foregroundColor: color,
          minimumSize: const Size(56, 48),
          visualDensity: VisualDensity.standard,
          padding: const EdgeInsets.symmetric(horizontal: 10),
        ),
        onPressed: onTap,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                width: 2,
                color: selected
                    ? AppTheme.accentForeground(scheme)
                    : Colors.transparent,
              ),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
                if (locked) const Icon(Icons.lock_outline_rounded, size: 14),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.title,
    required this.favorite,
    required this.onBack,
    required this.onFavorite,
    required this.onCopy,
  });

  final String title;
  final bool favorite;
  final VoidCallback onBack;
  final VoidCallback? onFavorite;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final windowControls =
        hasCustomWindowChrome &&
        defaultTargetPlatform == TargetPlatform.windows;
    // 详情页隐藏了自绘标题栏，这里的顶栏同时充当窗口拖拽区。
    return windowDragArea(
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
        child: Row(
          children: [
            IconButton(
              tooltip: '返回',
              onPressed: onBack,
              icon: const Icon(Icons.arrow_back_rounded),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: HoverMarqueeText(
                title,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            IconButton(
              tooltip: '复制名称',
              onPressed: onCopy,
              icon: const Icon(Icons.content_copy_rounded),
            ),
            IconButton(
              tooltip: favorite ? '取消收藏' : '收藏',
              onPressed: onFavorite,
              icon: Icon(
                favorite
                    ? Icons.favorite_rounded
                    : Icons.favorite_border_rounded,
                color: favorite ? theme.colorScheme.error : null,
              ),
            ),
            if (windowControls)
              IconButton(
                tooltip: '最小化',
                onPressed: () => unawaited(minimizeAppWindow()),
                icon: const Icon(Icons.remove_rounded),
              ),
            if (windowControls)
              IconButton(
                tooltip: '退出软件',
                onPressed: closeAppWindow,
                icon: const Icon(Icons.power_settings_new_rounded),
              ),
          ],
        ),
      ),
    );
  }
}

class _DetailHeader extends StatelessWidget {
  const _DetailHeader({
    required this.detail,
    required this.douban,
    required this.narrow,
    required this.title,
    required this.onPlay,
    required this.playLabel,
    required this.episodeName,
    this.progress = 0,
    this.showPlay = true,
  });

  final VodDetail detail;
  final DoubanInfo? douban;
  final bool narrow;
  final String title;
  final VoidCallback onPlay;
  final String playLabel;
  final String episodeName;
  final double progress;

  /// 纯目录详情没有可播剧集：隐藏播放按钮，避免点了只弹「没有可播放地址」。
  final bool showPlay;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final width = MediaQuery.sizeOf(context).width;
    final metadata = [
      detail.year.isNotEmpty ? detail.year : douban?.year ?? '',
      detail.area,
      detail.type.isNotEmpty
          ? detail.type
          : douban?.genres.take(3).join(' / ') ?? '',
      if (detail.remarks.trim().isNotEmpty) detail.remarks.trim(),
    ].where((value) => value.trim().isNotEmpty).join('  ·  ');
    final credits = [
      if (detail.director.isNotEmpty)
        '导演  ${detail.director}'
      else if (douban != null && douban!.directors.isNotEmpty)
        '导演  ${douban!.directors.join(' / ')}',
      if (detail.actor.isNotEmpty)
        '主演  ${detail.actor}'
      else if (douban != null && douban!.actors.isNotEmpty)
        '主演  ${douban!.actors.take(4).join(' / ')}',
    ].join('   ·   ');
    final secondary = theme.textTheme.bodyMedium?.copyWith(
      color: scheme.onSurfaceVariant,
      height: 1.5,
    );
    final heading = [
      Semantics(
        header: true,
        child: HoverMarqueeText(
          title,
          maxLines: 2,
          style: theme.textTheme.headlineMedium?.copyWith(
            fontSize: narrow
                ? 28
                : width < 980
                ? 36
                : 48,
            fontWeight: FontWeight.w800,
            height: 1.2,
          ),
        ),
      ),
      if (metadata.isNotEmpty) ...[
        const SizedBox(height: 8),
        Text(
          metadata,
          style: secondary,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
      ],
      if (douban?.rating != null) ...[
        const SizedBox(height: 6),
        Text(
          '豆瓣 ${douban!.rating!.toStringAsFixed(1)}',
          style: theme.textTheme.labelLarge?.copyWith(
            fontWeight: FontWeight.w700,
            color: AppTheme.accentForeground(scheme),
          ),
        ),
      ],
      if (credits.isNotEmpty) ...[
        const SizedBox(height: 8),
        Text(
          credits,
          style: secondary,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    ];
    final hasProgress = progress > 0.01;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ...heading,
        if (showPlay) ...[
          SizedBox(height: narrow ? 16 : 24),
          Row(
            children: [
              Flexible(
                flex: narrow && hasProgress ? 5 : 1,
                fit: narrow ? FlexFit.tight : FlexFit.loose,
                child: FilledButton.icon(
                  key: const ValueKey('detail-play'),
                  style: FilledButton.styleFrom(
                    minimumSize: Size(narrow ? 0 : 172, 50),
                    backgroundColor: scheme.onSurface,
                    foregroundColor: theme.scaffoldBackgroundColor,
                    visualDensity: VisualDensity.standard,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    textStyle: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(7),
                    ),
                  ),
                  onPressed: onPlay,
                  icon: const Icon(Icons.play_arrow_rounded, size: 24),
                  label: Text(playLabel),
                ),
              ),
              if (hasProgress || episodeName.isNotEmpty) ...[
                SizedBox(width: narrow ? 18 : 28),
                Flexible(
                  flex: narrow && hasProgress ? 4 : 1,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 188),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          [
                            if (episodeName.isNotEmpty) episodeName,
                            if (hasProgress) '已看 ${(progress * 100).round()}%',
                          ].join('  ·  '),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        if (hasProgress) ...[
                          const SizedBox(height: 7),
                          LinearProgressIndicator(
                            value: progress,
                            minHeight: 3,
                            backgroundColor: scheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }
}

class _HeaderIntro extends StatelessWidget {
  const _HeaderIntro({
    required this.text,
    required this.fromDouban,
    required this.onExpand,
    required this.maxLines,
  });
  final String text;
  final bool fromDouban;
  final VoidCallback onExpand;
  final int maxLines;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.bodyMedium?.copyWith(
      height: 1.6,
      color: theme.colorScheme.onSurface.withValues(alpha: 0.85),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: text, style: style),
          maxLines: maxLines,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout(maxWidth: constraints.maxWidth);
        final overflows = painter.didExceedMaxLines;
        painter.dispose();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              text,
              maxLines: maxLines,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
            if (overflows)
              TextButton(
                onPressed: onExpand,
                style: TextButton.styleFrom(padding: EdgeInsets.zero),
                child: Text(fromDouban ? '展开 · 豆瓣简介' : '展开简介'),
              ),
          ],
        );
      },
    );
  }
}

class _EpisodeGrid extends StatefulWidget {
  const _EpisodeGrid({
    required this.entry,
    required this.episodes,
    required this.currentIndex,
    required this.onTap,
  });

  final FocusNode entry;
  final List<Episode> episodes;
  final int? currentIndex;
  final ValueChanged<int> onTap;

  @override
  State<_EpisodeGrid> createState() => _EpisodeGridState();
}

class _EpisodeGridState extends State<_EpisodeGrid> {
  /// 单页最多显示的集数：长剧一次铺几百个按钮会明显拖慢详情页。
  static const int _pageSize = 50;
  int _page = 0;

  int get _pageCount =>
      widget.episodes.isEmpty ? 1 : (widget.episodes.length / _pageSize).ceil();

  @override
  void initState() {
    super.initState();
    _page = ((widget.currentIndex ?? 0) ~/ _pageSize).clamp(0, _pageCount - 1);
  }

  @override
  void didUpdateWidget(covariant _EpisodeGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.episodes != widget.episodes) {
      _page = (widget.currentIndex ?? 0) ~/ _pageSize;
    } else if (widget.currentIndex != oldWidget.currentIndex &&
        widget.currentIndex != null) {
      _page = widget.currentIndex! ~/ _pageSize;
    }
    if (_page >= _pageCount) _page = _pageCount - 1;
    if (_page < 0) _page = 0;
  }

  @override
  Widget build(BuildContext context) {
    final episodes = widget.episodes;
    if (episodes.isEmpty) {
      return const Text('暂无选集', style: TextStyle(fontSize: 13));
    }
    final start = _page * _pageSize;
    final end = (start + _pageSize) > episodes.length
        ? episodes.length
        : start + _pageSize;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_pageCount > 1) ...[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (var page = 0; page < _pageCount; page++)
                _RangeChip(
                  label:
                      '${page * _pageSize + 1}-'
                      '${(page + 1) * _pageSize > episodes.length ? episodes.length : (page + 1) * _pageSize}',
                  selected: page == _page,
                  onTap: () => setState(() => _page = page),
                ),
            ],
          ),
          const SizedBox(height: 10),
        ],
        LayoutBuilder(
          builder: (context, constraints) {
            final active = widget.currentIndex;
            final entry = active != null && active >= start && active < end
                ? active
                : start;
            final longNames = episodes
                .getRange(start, end)
                .any((e) => e.name.length > 7);
            final minWidth = MediaQuery.textScalerOf(context)
                .scale(longNames ? 152 : 74);
            final columns = ((constraints.maxWidth + 8) / (minWidth + 8))
                .floor()
                .clamp(1, constraints.maxWidth < 560 ? 5 : 6);
            final width = (constraints.maxWidth - (columns - 1) * 8) / columns;
            return Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var i = start; i < end; i++)
                  SizedBox(
                    width: width,
                    child: _EpisodeTile(
                      focusNode: i == entry ? widget.entry : null,
                      label: episodes[i].name,
                      selected: active == i,
                      onTap: () => widget.onTap(i),
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}

/// 演职员卡片：豆瓣人物头像 + 名字，整卡悬停高亮，点击全源搜索。
class _CastCard extends StatefulWidget {
  const _CastCard({required this.member, required this.onTap});

  final DoubanCastMember member;
  final VoidCallback onTap;

  @override
  State<_CastCard> createState() => _CastCardState();
}

class _CastCardState extends State<_CastCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final member = widget.member;
    final hasAvatar = member.avatar.trim().isNotEmpty;
    return Tooltip(
      message: member.role.isEmpty
          ? member.name
          : '${member.name}\n${member.role}',
      waitDuration: const Duration(milliseconds: 500),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: widget.onTap,
          child: SizedBox(
            width: 84,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  width: 76,
                  height: 96,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: theme.colorScheme.primary.withValues(
                        alpha: _hover ? 0.75 : 0.16,
                      ),
                      width: _hover ? 1.6 : 1,
                    ),
                    boxShadow: _hover
                        ? [
                            BoxShadow(
                              color: theme.colorScheme.primary.withValues(
                                alpha: 0.18,
                              ),
                              blurRadius: 14,
                              offset: const Offset(0, 4),
                            ),
                          ]
                        : null,
                  ),
                  child: hasAvatar
                      ? Image.network(
                          member.avatarUrl,
                          fit: BoxFit.cover,
                          alignment: Alignment.topCenter,
                          errorBuilder: (_, _, _) => const _CastPlaceholder(),
                          loadingBuilder: (context, child, progress) =>
                              progress == null
                              ? child
                              : const _CastPlaceholder(),
                        )
                      : const _CastPlaceholder(),
                ),
                const SizedBox(height: 6),
                HoverMarqueeText(
                  member.name,
                  maxLines: 1,
                  textAlign: TextAlign.center,
                  externalHover: _hover,
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: theme.colorScheme.onSurface.withValues(
                      alpha: _hover ? 1 : 0.85,
                    ),
                  ),
                ),
                const SizedBox(height: 2),
                if (member.role.isNotEmpty)
                  SizedBox(
                    width: 84,
                    child: Text(
                      member.role,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontSize: 10,
                        height: 1.1,
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.58,
                        ),
                      ),
                    ),
                  )
                else
                  const SizedBox(height: 11),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 没有豆瓣头像 / 图片加载失败时的占位：渐变底色 + 人像剪影。
///
/// 不再显示姓氏首字：单个字看起来像「不是演职员的名字」，容易被误认。
class _CastPlaceholder extends StatelessWidget {
  const _CastPlaceholder();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            theme.colorScheme.primary.withValues(alpha: 0.22),
            theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.55),
          ],
        ),
      ),
      child: Center(
        child: Icon(
          Icons.person_rounded,
          size: 28,
          color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
        ),
      ),
    );
  }
}

/// 单集按钮：鼠标悬停时给明显的底色 + 描边反馈。
///
/// 以前是 `InkWell` 直接包住不透明背景的 `AnimatedContainer`，水波纹与
/// hover 高亮都画在 Material 上、被容器自身盖住，鼠标移上去毫无变化。
class _EpisodeTile extends StatelessWidget {
  const _EpisodeTile({
    required this.label,
    required this.selected,
    required this.onTap,
    this.focusNode,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final accent = AppTheme.accentForeground(scheme);
    final color = selected ? accent : scheme.onSurface;
    final radius = BorderRadius.circular(5);
    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        color: selected
            ? scheme.primary.withValues(alpha: 0.18)
            : scheme.onSurface.withValues(alpha: 0.055),
        borderRadius: radius,
        child: InkWell(
          focusNode: focusNode,
          focusColor: scheme.primary.withValues(alpha: 0.32),
          hoverColor: scheme.primary.withValues(alpha: 0.12),
          borderRadius: radius,
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 48),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            alignment: Alignment.center,
            child: HoverMarqueeText(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: color,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RangeChip extends StatelessWidget {
  const _RangeChip({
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
    return TextButton(
      style: TextButton.styleFrom(
        foregroundColor: selected
            ? AppTheme.accentForeground(theme.colorScheme)
            : theme.colorScheme.onSurfaceVariant,
        minimumSize: const Size(64, 44),
        backgroundColor: selected
            ? theme.colorScheme.primary.withValues(alpha: 0.12)
            : null,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
      onPressed: onTap,
      child: Text(
        label,
        style: TextStyle(
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
        ),
      ),
    );
  }
}

/// 详情页底部：豆瓣「相关推荐 / 影评」共用一区，文字 tab 切换。
class _DoubanExtraPanel extends StatefulWidget {
  const _DoubanExtraPanel({
    required this.extra,
    required this.onSearch,
    required this.onOpenReview,
  });

  final DoubanDetailExtra extra;
  final ValueChanged<String> onSearch;
  final ValueChanged<DoubanReviewItem> onOpenReview;

  @override
  State<_DoubanExtraPanel> createState() => _DoubanExtraPanelState();
}

class _DoubanExtraPanelState extends State<_DoubanExtraPanel> {
  int _tab = -1;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final recs = widget.extra.recommendations;
    final reviews = widget.extra.reviews;
    final hasRecs = recs.isNotEmpty;
    final hasReviews = reviews.isNotEmpty;
    if (_tab < 0) _tab = hasRecs ? 0 : 1;
    final showReviews = !hasRecs || _tab == 1;

    return _DetailSection(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('豆瓣', style: theme.textTheme.titleMedium),
              const SizedBox(width: 14),
              if (hasRecs)
                _TextTab(
                  label: '相关推荐',
                  selected: !showReviews,
                  onTap: () => setState(() => _tab = 0),
                ),
              if (hasRecs && hasReviews) const SizedBox(width: 14),
              if (hasReviews)
                _TextTab(
                  label: '影评',
                  selected: showReviews,
                  onTap: () => setState(() => _tab = 1),
                ),
            ],
          ),
          const SizedBox(height: 14),
          if (!showReviews)
            SizedBox(
              height: 232,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: recs.length,
                separatorBuilder: (_, _) => const SizedBox(width: 12),
                itemBuilder: (context, index) {
                  final item = recs[index];
                  return SizedBox(
                    width: 124,
                    child: Tooltip(
                      message: item.overview.isNotEmpty
                          ? item.overview
                          : item.subtitle,
                      child: PosterCard(
                        item: VodItem(
                          id: item.id,
                          name: item.title,
                          pic: item.posterUrl,
                          year: item.year?.toString() ?? '',
                          remarks: item.rating != null
                              ? '豆瓣 ${item.rating!.toStringAsFixed(1)}'
                              : '',
                        ),
                        onTap: () => widget.onSearch(item.title),
                        onSecondaryLongPress: () => widget.onSearch(item.title),
                      ),
                    ),
                  );
                },
              ),
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < reviews.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 22,
                      color: theme.colorScheme.outlineVariant.withValues(
                        alpha: 0.4,
                      ),
                    ),
                  InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => widget.onOpenReview(reviews[i]),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            reviews[i].title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (reviews[i].abstract.isNotEmpty) ...[
                            const SizedBox(height: 5),
                            Text(
                              reviews[i].abstract,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurface.withValues(
                                  alpha: 0.66,
                                ),
                                height: 1.55,
                              ),
                            ),
                          ],
                          const SizedBox(height: 6),
                          Text(
                            [
                              if (reviews[i].author.isNotEmpty)
                                reviews[i].author,
                              if (reviews[i].rating != null)
                                '${reviews[i].rating!.toStringAsFixed(1)} 星',
                              if (reviews[i].useful > 0)
                                '有用 ${reviews[i].useful}',
                            ].join(' · '),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSurface.withValues(
                                alpha: 0.42,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }
}

class _TextTab extends StatelessWidget {
  const _TextTab({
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
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.only(bottom: 3),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: selected ? theme.colorScheme.primary : Colors.transparent,
              width: 2,
            ),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
            color: selected
                ? AppTheme.accentForeground(theme.colorScheme)
                : theme.colorScheme.onSurface.withValues(alpha: 0.72),
          ),
        ),
      ),
    );
  }
}

/// 详情页播放加载框的状态：加载中 → 失败提示。
class _PlayGateState {
  const _PlayGateState.loading({this.canCancel = false})
    : error = false,
      title = '',
      message = '';

  const _PlayGateState.error(this.title, this.message)
    : error = true,
      canCancel = false;

  final bool error;
  final bool canCancel;
  final String title;
  final String message;
}

/// 详情页点击播放后的阻塞加载遮罩；失败时原地切换成错误提示。
///
/// 直接画在详情页的 Stack 里，不依赖 DialogRoute：即使播放器路由正在切换，
/// 遮罩也一定盖在当前详情页上。
class _PlayGateOverlay extends StatelessWidget {
  const _PlayGateOverlay({
    required this.state,
    required this.onCancel,
    required this.onConfirm,
    required this.onSwitchSource,
  });
  final ValueNotifier<_PlayGateState> state;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;
  final VoidCallback onSwitchSource;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final maxHeight = (MediaQuery.sizeOf(context).height - 40).clamp(
      120.0,
      520.0,
    );
    return Stack(
      children: [
        const ModalBarrier(dismissible: false, color: Color(0x99000000)),
        Center(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: ValueListenableBuilder<_PlayGateState>(
              valueListenable: state,
              builder: (context, value, _) {
                return Material(
                  color: theme.colorScheme.surface,
                  elevation: 18,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: 380,
                      maxHeight: maxHeight,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(24, 22, 24, 14),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (value.error) ...[
                            Text(
                              value.title,
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            const SizedBox(height: 10),
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 300),
                              child: SingleChildScrollView(
                                child: Text(
                                  value.message,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    height: 1.55,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 12),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                TextButton.icon(
                                  onPressed: onSwitchSource,
                                  icon: const Icon(
                                    Icons.swap_horiz_rounded,
                                    size: 18,
                                  ),
                                  label: const Text('换源'),
                                ),
                                const SizedBox(width: 6),
                                FilledButton(
                                  autofocus: true,
                                  onPressed: onConfirm,
                                  child: const Text('确定'),
                                ),
                              ],
                            ),
                          ] else ...[
                            Row(
                              children: [
                                const SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2.5,
                                  ),
                                ),
                                const SizedBox(width: 16),
                                Expanded(
                                  child: Text(
                                    '正在努力加载',
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            if (value.canCancel) ...[
                              const SizedBox(height: 8),
                              Align(
                                alignment: Alignment.centerRight,
                                child: TextButton(
                                  autofocus: true,
                                  onPressed: onCancel,
                                  child: const Text('取消'),
                                ),
                              ),
                            ],
                          ],
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// 磁力解析等待中的模态提示（结果出来后由调用方 pop）。
///
/// 冷门种子取元数据可能要几十秒，弹窗不能没有出口：
/// 等待满 10 秒后出现「取消」，并显示已等待时长，避免用户以为卡死。
class _BtPreparingDialog extends StatefulWidget {
  const _BtPreparingDialog({required this.status, required this.onCancel});

  final ValueListenable<String> status;
  final VoidCallback onCancel;

  @override
  State<_BtPreparingDialog> createState() => _BtPreparingDialogState();
}

class _BtPreparingDialogState extends State<_BtPreparingDialog> {
  static const _cancelAfterSeconds = 10;

  Timer? _timer;
  int _elapsed = 0;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _elapsed++);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final canCancel = _elapsed >= _cancelAfterSeconds;
    final hintStyle = Theme.of(context).textTheme.bodySmall?.copyWith(
      color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.65),
    );
    return PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ValueListenableBuilder<String>(
                    valueListenable: widget.status,
                    builder: (_, message, _) => Text(message),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    _elapsed < 3
                        ? '冷门资源或云端离线可能需要等待一段时间。'
                        : '已等待 $_elapsed 秒，冷门资源可能需要更久'
                              '${canCancel ? '；也可以取消后重试。' : '。'}',
                    style: hintStyle,
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          if (canCancel)
            TextButton(onPressed: widget.onCancel, child: const Text('取消')),
        ],
      ),
    );
  }
}
