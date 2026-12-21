import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../../app.dart';
import '../../core/app_variant.dart';
import '../../core/platform/window_service.dart';
import '../../core/theme/app_theme.dart';
import '../../models/nav_bar_position.dart';
import '../pages/features_page.dart';
import '../pages/home_page.dart';
import '../pages/library_page.dart';
import '../pages/live_page.dart';
import '../pages/search_page.dart';
import '../pages/settings_page.dart';
import '../immersive/immersive_shell.dart';
import '../widgets/glass.dart';

class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with TickerProviderStateMixin {
  int _index = 0;
  bool _eulaScheduled = false;
  bool _wasImmersive = false;
  int _handledSearchSeq = 0;
  final GlobalKey<SettingsPageState> _settingsKey =
      GlobalKey<SettingsPageState>();
  late final AnimationController _indicator = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 240),
    lowerBound: 0,
    upperBound: (_items.length - 1).toDouble(),
  );

  /// 自动隐藏模式下导航栏的滑入/滑出（1 = 完全展开，0 = 完全收起）。
  late final AnimationController _navSlide = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 260),
    value: 1,
  );
  Timer? _navHideTimer;
  static const _navHideDelay = Duration(milliseconds: 380);

  /// 上一次的自动隐藏设置；null 表示还没同步过（首次构建）。
  bool? _lastNavAutoHide;
  NavBarPosition? _lastPosition;

  static const _items = [
    _NavItem(
      icon: Icons.home_rounded,
      outline: Icons.home_outlined,
      label: '首页',
    ),
    _NavItem(
      icon: Icons.search_rounded,
      outline: Icons.search_rounded,
      label: '搜索',
    ),
    _NavItem(
      icon: Icons.live_tv_rounded,
      outline: Icons.live_tv_outlined,
      label: '直播',
    ),
    // 历史与收藏合并成「追片」一个 Tab：两者是同一件事的两面
    // （看过的 / 想看的），拆成两个 Tab 只是让底部横条多一格。
    _NavItem(
      icon: Icons.video_library_rounded,
      outline: Icons.video_library_outlined,
      label: '追片',
    ),
    // 功能：一次设置、长期生效的开关（如内容过滤），从设置页的深层折叠里
    // 提出来，让状态一眼可见。
    _NavItem(
      icon: Icons.widgets_rounded,
      outline: Icons.widgets_outlined,
      label: '功能',
    ),
    _NavItem(
      icon: Icons.settings_rounded,
      outline: Icons.settings_outlined,
      label: '设置',
    ),
  ];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context);
    _syncNavAutoHide(app.navBarAutoHide, app.navBarPosition.effective);
  }

  @override
  void dispose() {
    _navHideTimer?.cancel();
    _navSlide.dispose();
    _indicator.dispose();
    super.dispose();
  }

  void _syncNavAutoHide(bool autoHide, NavBarPosition position) {
    if (_lastNavAutoHide == autoHide && _lastPosition == position) return;
    final first = _lastNavAutoHide == null;
    _lastPosition = position;
    _lastNavAutoHide = autoHide;
    _navHideTimer?.cancel();
    if (!autoHide) {
      _navSlide.value = 1;
    } else if (first) {
      // 启动时就处于自动隐藏：直接保持收起，避免闪一下。
      _navSlide.value = 0;
    } else {
      // 更换位置或开启自动隐藏时，短暂展示新位置。
      _navSlide.value = 1;
      _scheduleNavHide(const Duration(milliseconds: 1600));
    }
  }

  void _showNav() {
    _navHideTimer?.cancel();
    if (_navSlide.isCompleted || _navSlide.status == AnimationStatus.forward) {
      return;
    }
    _navSlide.animateTo(1, curve: Curves.easeOutCubic);
  }

  void _scheduleNavHide([Duration delay = _navHideDelay]) {
    if (_navSlide.isDismissed || _navSlide.status == AnimationStatus.reverse) {
      return;
    }
    // 鼠标持续移动时保留已有的收起计划。
    if ((_navHideTimer?.isActive ?? false) && delay == _navHideDelay) {
      return;
    }
    _navHideTimer?.cancel();
    _navHideTimer = Timer(delay, () {
      if (!mounted || _navSlide.value <= 0) return;
      _navSlide.animateBack(0, curve: Curves.easeInCubic);
    });
  }

  /// 侧栏收起时仅响应边缘，展开后可在整条导航栏上移动。
  void _handleNavHover(
    PointerHoverEvent event,
    Size viewport,
    NavBarPosition position,
    double extent,
  ) {
    final p = event.localPosition;
    final distance = switch (position) {
      NavBarPosition.left => p.dx,
      NavBarPosition.right => viewport.width - p.dx,
      NavBarPosition.bottom => viewport.height - p.dy,
    };
    final revealZone =
        position == NavBarPosition.bottom ||
            _navSlide.value > 0 ||
            _navSlide.isAnimating
        ? extent + 16
        : 12.0;
    if (distance <= revealZone) {
      _showNav();
    } else {
      _scheduleNavHide();
    }
  }

  void _select(int index) {
    if (index == _index) return;
    setState(() => _index = index);
    _indicator.animateTo(index.toDouble(), curve: Curves.easeOutCubic);
    // 收藏更新检查已下移到 LibraryPage.initState：合并后收藏是追片页的
    // 第二个分页，点开 Tab 不等于打开收藏分页。
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    // 兜底：无论从设置开关、返回键还是别处改动 immersiveMode，
    // 退出沉浸布局时都确保窗口已退出全屏并还原尺寸。
    final immersive = app.playerSettings.immersiveMode;
    if (_wasImmersive && !immersive) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(exitImmersiveFullscreen());
      });
    }
    _wasImmersive = immersive;
    // 详情页点演员 / 推荐条目 → 切到搜索页并执行一次全源搜索。
    if (app.pendingSearchSeq != _handledSearchSeq) {
      _handledSearchSeq = app.pendingSearchSeq;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        // 详情页 / 播放页压在上面时，搜索已经在后台跑起来了，
        // 但用户看到的仍是旧页面；先退回根路由，搜索页才真正可见。
        appNavigatorKey.currentState?.popUntil((route) => route.isFirst);
        _select(1);
      });
    }
    if (!app.eulaAccepted && !_eulaScheduled) {
      _eulaScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => PopScope(
            canPop: false,
            child: _EulaDialog(
              onAccept: () async {
                await app.acceptEula();
                if (ctx.mounted) Navigator.of(ctx).pop();
              },
            ),
          ),
        );
      });
    }

    final theme = Theme.of(context);
    // 沉浸观影模式：整套导航与页面换成大屏 TV 布局。
    //
    // TV 精简版**始终**走这条路：那个包不带常规页面，只发沉浸界面。
    // 用户设置里的 immersiveMode 在 TV 版不再生效（也不改它，切回全功能版
    // 时设置仍是原样）。
    if (kMisaTv || app.playerSettings.immersiveMode) {
      return const ImmersiveShell();
    }
    // 外观设置里的导航栏尺寸：0 紧凑 / 1 标准 / 2 较大 / 3 超大。
    final navSize = app.navBarSize;
    final barHeight = switch (navSize) {
      0 => 50.0,
      2 => 66.0,
      3 => 78.0,
      _ => 58.0,
    };
    final iconSize = switch (navSize) {
      0 => 19.0,
      2 => 23.5,
      3 => 27.0,
      _ => 21.0,
    };
    // 中文小字号在 Windows 的分数缩放下极易糊成一团，最低也保持在 11 左右。
    final labelSize = switch (navSize) {
      0 => 11.0,
      2 => 13.0,
      3 => 14.0,
      _ => 12.0,
    };
    final barMaxWidth = switch (navSize) {
      0 => 560.0,
      2 => 720.0,
      3 => 820.0,
      _ => 640.0,
    };
    final navRadius = navSize >= 3 ? 26.0 : 22.0;
    final itemRadius = navSize >= 3 ? 20.0 : 17.0;

    final pages = IndexedStack(
      index: _index,
      children: [
        const HomePage(),
        const SearchPage(),
        const LivePage(),
        const LibraryPage(),
        const FeaturesPage(),
        SettingsPage(key: _settingsKey),
      ],
    );

    final position = app.navBarPosition.effective;
    final side = position != NavBarPosition.bottom;
    final autoHide = app.navBarAutoHide;
    final inset = side
        ? 0.0
        : MediaQuery.viewPaddingOf(context).bottom.clamp(0.0, 48.0);
    // 面板两边各有 5 像素内边距及 1 像素描边，外侧间距 10，内侧 4。
    final extent = barHeight + 26 + inset;
    final (alignment, direction, margins, space) = switch (position) {
      NavBarPosition.left => (
        Alignment.centerLeft,
        const Offset(-1, 0),
        const EdgeInsets.fromLTRB(10, 12, 4, 12),
        EdgeInsets.only(left: extent),
      ),
      NavBarPosition.right => (
        Alignment.centerRight,
        const Offset(1, 0),
        const EdgeInsets.fromLTRB(4, 12, 10, 12),
        EdgeInsets.only(right: extent),
      ),
      NavBarPosition.bottom => (
        Alignment.bottomCenter,
        const Offset(0, 1),
        EdgeInsets.fromLTRB(12, 4, 12, 10 + inset),
        EdgeInsets.only(bottom: extent),
      ),
    };

    final bar = Padding(
      padding: margins,
      child: SizedBox(
        width: side ? barHeight + 12 : barMaxWidth,
        height: side ? (barHeight + 14) * _items.length + 12 : barHeight + 12,
        child: GlassPanel(
          key: const ValueKey('main-navigation'),
          padding: const EdgeInsets.all(5),
          borderRadius: navRadius,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final slot =
                  (side ? constraints.maxHeight : constraints.maxWidth) /
                  _items.length;
              final short = side && slot < iconSize + labelSize * 1.5 + 8;
              return Stack(
                fit: StackFit.expand,
                children: [
                  IgnorePointer(
                    child: AnimatedBuilder(
                      animation: _indicator,
                      builder: (context, child) {
                        final fraction = _indicator.value / (_items.length - 1);
                        return FractionallySizedBox(
                          widthFactor: side ? 1 : 1 / _items.length,
                          heightFactor: side ? 1 / _items.length : 1,
                          alignment: side
                              ? Alignment(0, 2 * fraction - 1)
                              : Alignment(2 * fraction - 1, 0),
                          child: child,
                        );
                      },
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: theme.colorScheme.primary.withValues(
                              alpha: 0.17,
                            ),
                            borderRadius: BorderRadius.circular(itemRadius),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Flex(
                    direction: side ? Axis.vertical : Axis.horizontal,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < _items.length; i++)
                        Expanded(
                          child: _NavButton(
                            item: _items[i],
                            selected: _index == i,
                            iconSize: iconSize,
                            labelSize: labelSize,
                            compact: short,
                            borderRadius: itemRadius,
                            onTap: () => _select(i),
                          ),
                        ),
                    ],
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );

    // 保持页面树不变，切换位置和显示方式时保留当前页、滚动位置与设置展开状态。
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        bottom: false,
        child: LayoutBuilder(
          builder: (context, constraints) => MouseRegion(
            onExit: autoHide ? (_) => _scheduleNavHide() : null,
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerHover: autoHide
                  ? (event) => _handleNavHover(
                      event,
                      constraints.biggest,
                      position,
                      extent,
                    )
                  : null,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Padding(
                    padding: autoHide ? EdgeInsets.zero : space,
                    child: pages,
                  ),
                  Align(
                    alignment: alignment,
                    child: AnimatedBuilder(
                      animation: _navSlide,
                      builder: (context, child) => IgnorePointer(
                        ignoring: _navSlide.value <= 0.02,
                        child: Transform.translate(
                          offset:
                              direction *
                              ((1 - _navSlide.value) * (extent + 12)),
                          child: child,
                        ),
                      ),
                      child: bar,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NavItem {
  const _NavItem({
    required this.icon,
    required this.outline,
    required this.label,
  });
  final IconData icon;
  final IconData outline;
  final String label;
}

class _NavButton extends StatelessWidget {
  const _NavButton({
    required this.item,
    required this.selected,
    required this.onTap,
    required this.compact,
    this.iconSize = 21,
    this.labelSize = 10.5,
    this.borderRadius = 17,
  });
  final _NavItem item;
  final bool compact;
  final bool selected;
  final VoidCallback onTap;
  final double iconSize;
  final double labelSize;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = selected
        ? theme.colorScheme.primary
        : theme.colorScheme.onSurface.withValues(alpha: 0.72);
    final button = InkWell(
      borderRadius: BorderRadius.circular(borderRadius),
      onTap: onTap,
      child: Center(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              AnimatedScale(
                scale: selected ? 1.08 : 1,
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutBack,
                child: Icon(
                  selected ? item.icon : item.outline,
                  size: iconSize,
                  color: color,
                ),
              ),
              if (!compact) ...[
                const SizedBox(height: 2),
                AnimatedDefaultTextStyle(
                  duration: const Duration(milliseconds: 180),
                  style: TextStyle(
                    fontFamily: AppTheme.bodyFontFamily,
                    fontFamilyFallback: AppTheme.bodyFontFamilyFallback,
                    fontSize: labelSize,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: color,
                  ),
                  child: Text(item.label),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    return compact ? Tooltip(message: item.label, child: button) : button;
  }
}

/// 首次启动的用户协议与免责声明。参考原版 Winbox 的免责口径：
/// 软件只是播放器与聚合客户端，内容与来源由使用者自行负责。
class _EulaDialog extends StatelessWidget {
  const _EulaDialog({required this.onAccept});

  final VoidCallback onAccept;

  static const _terms = [
    '本软件是本地播放器与信息聚合客户端，仅用于个人学习、研究与技术交流，不提供、不存储、不分发任何音视频内容。',
    '软件不内置任何影视源、解析接口或直播源。所有订阅源、直播源均由你自行提供，其内容与合法性由你自行负责。',
    '请遵守你所在地区的法律法规及内容服务条款，不得将本软件用于商业用途或任何违法用途。',
    '使用本软件产生的一切后果由你自行承担；开发者不对第三方内容的可用性、合法性或安全性负责。',
    '软件无账号、无遥测，数据只保存在本机。',
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      icon: Icon(Icons.gavel_rounded, color: theme.colorScheme.primary),
      title: const Text('用户协议与免责声明'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '欢迎使用 MisaTV。开始使用前，请阅读并同意以下条款：',
                style: theme.textTheme.bodyMedium?.copyWith(height: 1.6),
              ),
              const SizedBox(height: 12),
              for (var i = 0; i < _terms.length; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${i + 1}.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _terms[i],
                          style: theme.textTheme.bodySmall?.copyWith(
                            height: 1.65,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 4),
              Text(
                '点击「同意并继续」即表示你已阅读并同意以上条款。',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.70),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [FilledButton(onPressed: onAccept, child: const Text('同意并继续'))],
    );
  }
}
