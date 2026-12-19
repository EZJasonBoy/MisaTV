// 06C 电视端“手机协助”面板：QR/短码、等待确认、连接中与结束状态。
//
// 受控组件：
// - 会话、二维码与待确认申请都由宿主（A 接 B 服务）传入；
// - 组件只上报刷新、取消、允许、拒绝与结束，不自行连接网络；
// - 二维码内容只交给注入的 qrBuilder 绘制，组件不打印、不落盘；
// - 默认焦点放在“拒绝/取消/结束”等安全项，避免遥控器误批准；
// - 允许范围先展示，手机确认永远不能代替电视本机确认。

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/tv_assist_contract.dart';

typedef TvAssistQrBuilder = Widget Function(String payload);

class TvAssistPanel extends StatefulWidget {
  const TvAssistPanel({
    super.key,
    required this.state,
    this.pairing,
    this.qrPayload = '',
    this.pending = const [],
    this.verifyCode = '',
    this.qrBuilder,
    required this.onRefresh,
    required this.onCancel,
    required this.onApprove,
    required this.onReject,
    required this.onEnd,
    this.onBack,
    this.nowMs,
    this.tv = true,
  });

  final TvAssistSessionState state;
  final TvAssistPairingInfo? pairing;

  /// 宿主提供的二维码内容（B 的配对地址可含 fragment secret）。
  /// 为空时才退回 [TvAssistPairingInfo.toQrPayload] 的进程内演示格式。
  final String qrPayload;
  final List<TvAssistPairRequest> pending;

  /// 手机与电视共同核对的短数字；为空时不展示。
  final String verifyCode;
  final TvAssistQrBuilder? qrBuilder;
  final Future<void> Function() onRefresh;
  final Future<void> Function() onCancel;
  final Future<void> Function(String requestId) onApprove;
  final Future<void> Function(String requestId) onReject;
  final Future<void> Function() onEnd;
  final Future<void> Function()? onBack;
  final int Function()? nowMs;
  final bool tv;

  @override
  State<TvAssistPanel> createState() => _TvAssistPanelState();
}

class _TvAssistPanelState extends State<TvAssistPanel> {
  final FocusNode _refreshFocus = FocusNode(debugLabel: 'tv-assist-refresh');
  final FocusNode _cancelFocus = FocusNode(debugLabel: 'tv-assist-cancel');
  final FocusNode _allowFocus = FocusNode(debugLabel: 'tv-assist-allow');
  final FocusNode _rejectFocus = FocusNode(debugLabel: 'tv-assist-reject');
  final FocusNode _endFocus = FocusNode(debugLabel: 'tv-assist-end');
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _scheduleFocus();
    _startTickerIfNeeded();
  }

  @override
  void didUpdateWidget(covariant TvAssistPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state.phase != widget.state.phase ||
        oldWidget.pending.length != widget.pending.length ||
        oldWidget.pairing?.sessionId != widget.pairing?.sessionId) {
      _scheduleFocus();
    }
    _startTickerIfNeeded();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _refreshFocus.dispose();
    _cancelFocus.dispose();
    _allowFocus.dispose();
    _rejectFocus.dispose();
    _endFocus.dispose();
    super.dispose();
  }

  void _startTickerIfNeeded() {
    final active =
        widget.state.phase == TvAssistPhase.waitingScan ||
        widget.state.phase == TvAssistPhase.waitingConfirm ||
        widget.state.phase == TvAssistPhase.connected;
    if (!active || widget.state.expiresAtMs <= 0) {
      _ticker?.cancel();
      _ticker = null;
      return;
    }
    _ticker ??= Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!mounted) return;
      setState(() {});
    });
  }

  void _scheduleFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final node = _defaultFocusNode();
      if (node != null && !node.hasFocus) node.requestFocus();
    });
  }

  FocusNode? _defaultFocusNode() {
    switch (widget.state.phase) {
      case TvAssistPhase.waitingConfirm:
        return widget.pending.isEmpty ? _cancelFocus : _rejectFocus;
      case TvAssistPhase.connected:
        return _endFocus;
      case TvAssistPhase.waitingScan:
        return _refreshFocus;
      case TvAssistPhase.off:
      case TvAssistPhase.ended:
      case TvAssistPhase.expired:
        return _refreshFocus;
    }
  }

  int get _remainingMs {
    if (widget.state.expiresAtMs > 0) {
      final now = widget.nowMs?.call() ?? DateTime.now().millisecondsSinceEpoch;
      return math.max(0, widget.state.expiresAtMs - now);
    }
    return math.max(0, widget.state.remainingMs);
  }

  String get _remainingText {
    final total = (_remainingMs / 1000).ceil();
    final minutes = (total ~/ 60).toString().padLeft(2, '0');
    final seconds = (total % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  Future<void> _handleBack() async {
    final handler = widget.onBack;
    if (handler != null) {
      await handler();
      return;
    }
    switch (widget.state.phase) {
      case TvAssistPhase.waitingScan:
      case TvAssistPhase.waitingConfirm:
        await widget.onCancel();
      case TvAssistPhase.connected:
        await widget.onEnd();
      case TvAssistPhase.off:
      case TvAssistPhase.ended:
      case TvAssistPhase.expired:
        break;
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.browserBack ||
        key == LogicalKeyboardKey.goBack) {
      _handleBack();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Focus(
      onKeyEvent: _onKey,
      child: Card(
        key: const Key('tv-assist-panel'),
        elevation: 0,
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        color: theme.colorScheme.surfaceContainerHighest.withValues(
          alpha: 0.35,
        ),
        child: Padding(
          padding: EdgeInsets.all(widget.tv ? 24 : 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              _buildHeader(theme),
              const SizedBox(height: 12),
              _buildPhaseChip(theme),
              const SizedBox(height: 12),
              ..._buildBody(theme),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(ThemeData theme) {
    final titleStyle =
        (widget.tv ? theme.textTheme.headlineSmall : theme.textTheme.titleLarge)
            ?.copyWith(fontWeight: FontWeight.w700);
    return Row(
      children: [
        Icon(
          Icons.phone_android_rounded,
          color: theme.colorScheme.primary,
          size: widget.tv ? 30 : 24,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('手机协助', style: titleStyle),
              Text(
                '手机只提交操作，订阅导入与权限确认仍由电视本机完成。',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.62),
                ),
              ),
            ],
          ),
        ),
        if (_isActive)
          Text(
            '剩余 $_remainingText',
            key: const Key('tv-assist-countdown'),
            style: theme.textTheme.titleSmall?.copyWith(
              fontFeatures: const [FontFeature.tabularFigures()],
              color: theme.colorScheme.onSurface.withValues(alpha: 0.75),
            ),
          ),
      ],
    );
  }

  bool get _isActive =>
      widget.state.phase == TvAssistPhase.waitingScan ||
      widget.state.phase == TvAssistPhase.waitingConfirm ||
      widget.state.phase == TvAssistPhase.connected;

  Widget _buildPhaseChip(ThemeData theme) {
    final color = switch (widget.state.phase) {
      TvAssistPhase.connected => theme.colorScheme.primary,
      TvAssistPhase.waitingConfirm => theme.colorScheme.tertiary,
      TvAssistPhase.waitingScan => theme.colorScheme.secondary,
      TvAssistPhase.ended || TvAssistPhase.expired => theme.colorScheme.error,
      TvAssistPhase.off => theme.colorScheme.onSurface.withValues(alpha: 0.6),
    };
    return Container(
      key: const Key('tv-assist-phase'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        _phaseLabel(widget.state.phase),
        style: theme.textTheme.labelMedium?.copyWith(
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  static String _phaseLabel(TvAssistPhase phase) => switch (phase) {
    TvAssistPhase.off => '未开启',
    TvAssistPhase.waitingScan => '等待扫码',
    TvAssistPhase.waitingConfirm => '等待电视确认',
    TvAssistPhase.connected => '已连接',
    TvAssistPhase.ended => '已结束',
    TvAssistPhase.expired => '已过期',
  };

  List<Widget> _buildBody(ThemeData theme) {
    switch (widget.state.phase) {
      case TvAssistPhase.off:
        return _buildOff(theme);
      case TvAssistPhase.waitingScan:
        return _buildScan(theme);
      case TvAssistPhase.waitingConfirm:
        return _buildConfirm(theme);
      case TvAssistPhase.connected:
        return _buildConnected(theme);
      case TvAssistPhase.ended:
      case TvAssistPhase.expired:
        return _buildClosed(theme);
    }
  }

  List<Widget> _buildOff(ThemeData theme) => [
    Text(
      '需要用手机输入或遥控时，在电视上开启手机协助。开启前不会监听端口。',
      style: theme.textTheme.bodyMedium,
    ),
    const SizedBox(height: 16),
    _primaryButton(
      key: const Key('tv-assist-refresh'),
      focusNode: _refreshFocus,
      label: '开启手机协助',
      icon: Icons.qr_code_2_rounded,
      onPressed: widget.onRefresh,
    ),
  ];

  List<Widget> _buildScan(ThemeData theme) {
    final pairing = widget.pairing;
    final payload = widget.qrPayload.isNotEmpty
        ? widget.qrPayload
        : (pairing?.toQrPayload() ?? '');
    return [
      LayoutBuilder(
        builder: (context, constraints) {
          final narrow = constraints.maxWidth < 520;
          final qr = SizedBox(
            key: const Key('tv-assist-qr'),
            width: narrow ? 220 : 260,
            height: narrow ? 220 : 260,
            child: payload.isEmpty
                ? _QrPlaceholder(theme: theme)
                : (widget.qrBuilder?.call(payload) ??
                      _QrPlaceholder(theme: theme)),
          );
          final info = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('用手机相机扫码', style: theme.textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(
                '手机需与电视在同一网络。二维码只用于本次配对，过期或结束后失效。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.66),
                ),
              ),
              const SizedBox(height: 14),
              if (pairing != null) ...[
                Text('备用短码', style: theme.textTheme.labelMedium),
                Text(
                  pairing.shortCode,
                  key: const Key('tv-assist-short-code'),
                  style:
                      (widget.tv
                              ? theme.textTheme.displaySmall
                              : theme.textTheme.headlineMedium)
                          ?.copyWith(
                            letterSpacing: 6,
                            fontWeight: FontWeight.w700,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                ),
                const SizedBox(height: 6),
                Text(
                  pairing.pairingUrl,
                  key: const Key('tv-assist-pairing-url'),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Wrap(
                spacing: 12,
                runSpacing: 10,
                children: [
                  _primaryButton(
                    key: const Key('tv-assist-refresh'),
                    focusNode: _refreshFocus,
                    label: '刷新二维码',
                    icon: Icons.refresh_rounded,
                    onPressed: widget.onRefresh,
                  ),
                  _secondaryButton(
                    key: const Key('tv-assist-cancel'),
                    focusNode: _cancelFocus,
                    label: '取消',
                    onPressed: widget.onCancel,
                  ),
                ],
              ),
            ],
          );
          if (narrow) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [qr, const SizedBox(height: 16), info],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              qr,
              const SizedBox(width: 24),
              Expanded(child: info),
            ],
          );
        },
      ),
    ];
  }

  List<Widget> _buildConfirm(ThemeData theme) {
    final pending = widget.pending;
    return [
      Text(
        '有手机申请连接。请核对来源，确认后手机才能提交导入候选和遥控动作。',
        style: theme.textTheme.bodyMedium,
      ),
      const SizedBox(height: 12),
      if (pending.isEmpty)
        Text(
          '正在等待手机申请…',
          key: const Key('tv-assist-pending-empty'),
          style: theme.textTheme.bodySmall,
        )
      else
        for (final request in pending)
          Container(
            key: Key('tv-assist-request-${request.requestId}'),
            margin: const EdgeInsets.only(bottom: 10),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.colorScheme.surface.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  request.phoneLabel.isEmpty ? '手机浏览器' : request.phoneLabel,
                  style: theme.textTheme.titleSmall,
                ),
                if (request.addressHint.isNotEmpty)
                  Text(
                    '来源 ${request.addressHint}',
                    style: theme.textTheme.labelSmall,
                  ),
                if (widget.verifyCode.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    '手机核对码：${widget.verifyCode}',
                    key: const Key('tv-assist-verify-code'),
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: theme.colorScheme.primary,
                      letterSpacing: 1.5,
                    ),
                  ),
                ],
                const SizedBox(height: 6),
                Text(
                  '允许范围：提交订阅候选、搜索、方向、确认、返回、暂停/继续、音量、上下集。'
                  '导入确认、覆盖配置和放宽家庭限制仍需电视本机操作。',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.66),
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    _primaryButton(
                      key: const Key('tv-assist-reject'),
                      focusNode: _rejectFocus,
                      label: '拒绝',
                      icon: Icons.block_rounded,
                      onPressed: () => widget.onReject(request.requestId),
                      destructive: true,
                    ),
                    _secondaryButton(
                      key: const Key('tv-assist-allow'),
                      focusNode: _allowFocus,
                      label: '允许连接',
                      onPressed: () => widget.onApprove(request.requestId),
                    ),
                  ],
                ),
              ],
            ),
          ),
      if (pending.isEmpty)
        Wrap(
          spacing: 12,
          children: [
            _secondaryButton(
              key: const Key('tv-assist-cancel'),
              focusNode: _cancelFocus,
              label: '取消等待',
              onPressed: widget.onCancel,
            ),
          ],
        ),
    ];
  }

  List<Widget> _buildConnected(ThemeData theme) {
    final state = widget.state;
    return [
      Row(
        children: [
          Icon(
            Icons.check_circle_rounded,
            color: theme.colorScheme.primary,
            size: 22,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '${state.phoneLabel.isEmpty ? '手机浏览器' : state.phoneLabel} 已连接',
              style: theme.textTheme.titleMedium,
            ),
          ),
        ],
      ),
      const SizedBox(height: 8),
      Text(
        '手机可以搜索、选片、方向、确认、返回、暂停/继续、音量和上下集。'
        '导入仍需电视本机预览并确认。',
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurface.withValues(alpha: 0.68),
        ),
      ),
      const SizedBox(height: 16),
      Wrap(
        spacing: 12,
        runSpacing: 10,
        children: [
          _primaryButton(
            key: const Key('tv-assist-end'),
            focusNode: _endFocus,
            label: '结束连接',
            icon: Icons.link_off_rounded,
            onPressed: widget.onEnd,
            destructive: true,
          ),
          _secondaryButton(
            key: const Key('tv-assist-refresh'),
            focusNode: _refreshFocus,
            label: '刷新状态',
            onPressed: widget.onRefresh,
          ),
        ],
      ),
    ];
  }

  List<Widget> _buildClosed(ThemeData theme) => [
    Text(
      widget.state.message.isEmpty
          ? (widget.state.phase == TvAssistPhase.expired
                ? '本次配对已过期，旧二维码和手机页面都不能继续操作。'
                : '手机协助已结束，旧手机页面不能继续操作。')
          : widget.state.message,
      key: const Key('tv-assist-closed-message'),
      style: theme.textTheme.bodyMedium,
    ),
    const SizedBox(height: 16),
    Wrap(
      spacing: 12,
      runSpacing: 10,
      children: [
        _primaryButton(
          key: const Key('tv-assist-refresh'),
          focusNode: _refreshFocus,
          label: '重新开启',
          icon: Icons.refresh_rounded,
          onPressed: widget.onRefresh,
        ),
        _secondaryButton(
          key: const Key('tv-assist-cancel'),
          focusNode: _cancelFocus,
          label: '关闭',
          onPressed: widget.onCancel,
        ),
      ],
    ),
  ];

  Widget _primaryButton({
    required Key key,
    required FocusNode focusNode,
    required String label,
    required Future<void> Function() onPressed,
    IconData? icon,
    bool destructive = false,
  }) {
    final style = FilledButton.styleFrom(
      minimumSize: Size(widget.tv ? 132 : 112, widget.tv ? 52 : 48),
      backgroundColor: destructive
          ? Theme.of(context).colorScheme.error
          : Theme.of(context).colorScheme.primary,
    );
    final child = icon == null
        ? Text(label)
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 20),
              const SizedBox(width: 8),
              Text(label),
            ],
          );
    return FilledButton(
      key: key,
      focusNode: focusNode,
      style: style,
      onPressed: () => onPressed(),
      child: child,
    );
  }

  Widget _secondaryButton({
    required Key key,
    required FocusNode focusNode,
    required String label,
    required Future<void> Function() onPressed,
  }) {
    return OutlinedButton(
      key: key,
      focusNode: focusNode,
      style: OutlinedButton.styleFrom(
        minimumSize: Size(widget.tv ? 120 : 104, widget.tv ? 52 : 48),
      ),
      onPressed: () => onPressed(),
      child: Text(label),
    );
  }
}

class _QrPlaceholder extends StatelessWidget {
  const _QrPlaceholder({required this.theme});

  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.qr_code_2_rounded,
              size: 64,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
            ),
            const SizedBox(height: 8),
            Text('二维码等待注入', style: theme.textTheme.labelSmall),
          ],
        ),
      ),
    );
  }
}
