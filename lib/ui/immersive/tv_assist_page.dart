// MISA-06-01 A1：电视端「手机协助」宿主。
//
// 只在用户打开本页时启动 B 的配对服务；页面负责装配 C 的面板、二维码、
// 订阅预览与本机确认，并把手机动作为当前页面/播放器执行。
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../app.dart';
import '../../models/tv_assist_contract.dart';
import '../../services/playback/tv_assist_action_router.dart';
import '../../services/tv_assist/tv_assist_service.dart';
import '../../state/app_state.dart';
import '../tv_assist/tv_assist_panel.dart';

/// 电视本机确认框打开时置位：手机确认不得穿透，只能由遥控器操作。
abstract final class TvAssistLocalConfirmGuard {
  static bool blocked = false;

  static void resetForTest() => blocked = false;
}

class TvAssistHostPage extends StatefulWidget {
  const TvAssistHostPage({super.key, this.bindAddress, this.port});

  /// 测试可注入回环地址/临时端口；正式入口使用默认任意网卡 + 19880。
  final InternetAddress? bindAddress;
  final int? port;

  @override
  State<TvAssistHostPage> createState() => _TvAssistHostPageState();
}

class _TvAssistHostPageState extends State<TvAssistHostPage> {
  TvAssistService? _service;
  StreamSubscription<TvAssistSessionState>? _sub;
  List<TvAssistPairRequest> _pending = const [];
  bool _starting = true;
  String _error = '';
  bool _previewing = false;

  AppState? _app;
  Map<String, String> _assets = const <String, String>{};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context);
    if (identical(_app, app)) return;
    _app = app;
    unawaited(_start(app));
  }

  Future<Map<String, String>> _loadAssets() async {
    final out = <String, String>{};
    try {
      // C 的页面引用 assets/app.css 与 assets/phone.js；B 的服务按相对路径
      // 直接取文件名，因此键必须与 HTML 中的文件名一致。
      final html = await rootBundle.loadString('assets/tv_assist/index.html');
      final css = await rootBundle.loadString('assets/tv_assist/app.css');
      final js = await rootBundle.loadString('assets/tv_assist/phone.js');
      out['index.html'] = html;
      out['app.css'] = css;
      out['phone.js'] = js;
    } catch (_) {}
    return out;
  }

  Future<void> _start(AppState app) async {
    setState(() {
      _starting = true;
      _error = '';
    });
    try {
      final assets = await _loadAssets();
      _assets = assets;
      final service = TvAssistService(
        currentMemberIdProvider: () => app.activeViewerId.value,
        memberAllowedProvider: () => true,
        allowsActionProvider: (action) => switch (action) {
          TvAssistAction.submitImport => !_previewing,
          _ => true,
        },
        localConfirmRequiredProvider: () => TvAssistLocalConfirmGuard.blocked,
        defaultPort: widget.port ?? 19880,
      );
      service.setActionHandler(_handleAction);
      _service = service;
      _sub = service.states.listen((_) {
        if (!mounted) return;
        setState(() {});
        unawaited(_refreshPending());
      });
      await service.start(
        memberId: app.activeViewerId.value,
        tvName: app.syncDeviceName,
        assetReader: (name) => assets[name] ?? '',
        bindAddress: widget.bindAddress,
        port: widget.port,
      );
      if (!mounted) return;
      setState(() => _starting = false);
      await _refreshPending();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _starting = false;
        _error = '手机协助启动失败：$error';
      });
    }
  }

  Future<void> _refreshPending() async {
    final service = _service;
    if (service == null || !mounted) return;
    try {
      final pending = await service.pendingRequests();
      if (!mounted) return;
      setState(() => _pending = pending);
    } catch (_) {}
  }

  Future<TvAssistActionOutcome> _handleAction(
    TvAssistActionCommand command,
  ) async {
    final app = _app;
    if (app == null) {
      return TvAssistActionOutcome.reject(
        reason: TvAssistRejectReason.internal,
        message: '电视页面尚未就绪',
      );
    }
    switch (command.action) {
      case TvAssistAction.submitImport:
        return _handleImport(command);
      case TvAssistAction.search:
        final query = command.query ?? '';
        if (query.isEmpty) {
          return TvAssistActionOutcome.reject(
            reason: TvAssistRejectReason.invalidParams,
            message: '搜索词为空',
          );
        }
        if (mounted) Navigator.of(context).maybePop();
        app.requestSearch(query);
        return TvAssistActionOutcome.done(message: '已在电视打开搜索');
      case TvAssistAction.direction:
        final direction = command.direction;
        if (direction == null) {
          return TvAssistActionOutcome.reject(
            reason: TvAssistRejectReason.invalidParams,
            message: '方向参数无效',
          );
        }
        final focus = FocusManager.instance.primaryFocus;
        if (focus == null) {
          return TvAssistActionOutcome.reject(
            reason: TvAssistRejectReason.targetUnavailable,
            message: '电视当前没有可用焦点',
          );
        }
        focus.focusInDirection(switch (direction) {
          TvAssistDirection.up => TraversalDirection.up,
          TvAssistDirection.down => TraversalDirection.down,
          TvAssistDirection.left => TraversalDirection.left,
          TvAssistDirection.right => TraversalDirection.right,
        });
        return TvAssistActionOutcome.done();
      case TvAssistAction.confirm:
        if (TvAssistLocalConfirmGuard.blocked) {
          return TvAssistActionOutcome.reject(
            reason: TvAssistRejectReason.unauthorized,
            message: '需要电视遥控器确认导入或配置变更',
          );
        }
        final focus = FocusManager.instance.primaryFocus;
        if (focus?.context == null) {
          return TvAssistActionOutcome.reject(
            reason: TvAssistRejectReason.targetUnavailable,
            message: '电视当前没有可确认的焦点',
          );
        }
        try {
          Actions.invoke(focus!.context!, const ActivateIntent());
        } catch (_) {
          return TvAssistActionOutcome.reject(
            reason: TvAssistRejectReason.targetUnavailable,
            message: '当前焦点不支持确认',
          );
        }
        return TvAssistActionOutcome.done();
      case TvAssistAction.back:
        final navigator = Navigator.of(context);
        if (navigator.canPop()) {
          navigator.maybePop();
          return TvAssistActionOutcome.done(message: '已返回');
        }
        return TvAssistActionOutcome.reject(
          reason: TvAssistRejectReason.targetUnavailable,
          message: '已经在电视首页',
        );
      default:
        return TvAssistActionRouter.dispatch(command);
    }
  }

  Future<TvAssistActionOutcome> _handleImport(
    TvAssistActionCommand command,
  ) async {
    if (_previewing) {
      return TvAssistActionOutcome.reject(
        reason: TvAssistRejectReason.busy,
        retryable: true,
        message: '电视正在处理上一条订阅预览',
      );
    }
    final candidate = TvAssistImportCandidate.tryFromParams(command.params);
    if (candidate == null) {
      return TvAssistActionOutcome.reject(
        reason: TvAssistRejectReason.invalidParams,
        message: '订阅地址为空或过长',
      );
    }
    final uri = Uri.tryParse(candidate.url);
    if (uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      return TvAssistActionOutcome.reject(
        reason: TvAssistRejectReason.invalidParams,
        message: '只支持 http/https 订阅地址',
      );
    }
    _previewing = true;
    // 先回手机“电视正在读取预览”，真正导入仍需电视本机确认。
    unawaited(_previewAndConfirm(candidate));
    return TvAssistActionOutcome.done(message: '已收到，请在电视上确认导入预览');
  }

  Future<void> _previewAndConfirm(TvAssistImportCandidate candidate) async {
    final app = _app;
    if (app == null) return;
    try {
      if (!mounted) return;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const AlertDialog(
          content: Row(
            children: [
              SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              SizedBox(width: 14),
              Expanded(child: Text('电视正在读取订阅预览…')),
            ],
          ),
        ),
      );
      final preview = await app.previewImportFromUrl(candidate.url);
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      TvAssistLocalConfirmGuard.blocked = true;
      final confirmed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('确认导入订阅'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('来源：${candidate.displaySource}'),
                const SizedBox(height: 6),
                Text('名称：${preview.name}'),
                Text('点播源 ${preview.siteCount} · 直播源 ${preview.liveCount}'),
                Text(
                  '新增 ${preview.added} · 更新 ${preview.changed} · 移除 ${preview.removed}',
                ),
                if (preview.warnings.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  for (final warning in preview.warnings.take(3))
                    Text('· $warning'),
                ],
                const SizedBox(height: 10),
                const Text(
                  '需要电视遥控器确认；手机确认不能代替此步骤。',
                  style: TextStyle(fontSize: 12),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('确认导入'),
            ),
          ],
        ),
      );
      TvAssistLocalConfirmGuard.blocked = false;
      if (confirmed != true || !mounted) return;
      final outcome = await app.commitImportPreview(preview);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '订阅已导入：${outcome.profile.name} · ${outcome.siteCount} 个站点',
          ),
        ),
      );
    } catch (error) {
      if (mounted) Navigator.of(context, rootNavigator: true).maybePop();
      TvAssistLocalConfirmGuard.blocked = false;
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('订阅预览失败：$error')));
    } finally {
      _previewing = false;
    }
  }

  @override
  void dispose() {
    TvAssistLocalConfirmGuard.blocked = false;
    unawaited(_sub?.cancel());
    unawaited(_service?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final service = _service;
    final theme = Theme.of(context);
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('手机协助'),
      ),
      body: SafeArea(
        child: _starting
            ? const Center(child: CircularProgressIndicator())
            : _error.isNotEmpty
            ? Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _error,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: () {
                        final app = _app;
                        if (app != null) unawaited(_start(app));
                      },
                      child: const Text('重试'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.of(context).maybePop(),
                      child: const Text('返回遥控器导入'),
                    ),
                  ],
                ),
              )
            : service == null
            ? const Center(child: Text('手机协助未启动'))
            : TvAssistPanel(
                state: service.state,
                pairing: service.pairing,
                // 二维码必须是 B 的真实入口（HTTP 地址 + fragment secret）；
                // contract 的 misatv:// 只是演示格式，手机页无法使用。
                qrPayload: service.qrEntryUrl ?? '',
                pending: _pending,
                tv: true,
                qrBuilder: (payload) => Container(
                  color: Colors.white,
                  padding: const EdgeInsets.all(8),
                  child: QrImageView(
                    data: payload,
                    version: QrVersions.auto,
                    size: 220,
                    backgroundColor: Colors.white,
                    errorCorrectionLevel: QrErrorCorrectLevel.M,
                  ),
                ),
                onRefresh: () async {
                  // 取消/结束后监听可能已经释放；“重新开启”必须重新绑定，
                  // 不能只换二维码却留下一个不再监听的端口。
                  if (!service.running) {
                    final app = _app;
                    if (app != null) {
                      await service.start(
                        memberId: app.activeViewerId.value,
                        tvName: app.syncDeviceName,
                        assetReader: (name) => _assets[name] ?? '',
                        bindAddress: widget.bindAddress,
                        port: widget.port,
                      );
                    }
                  } else {
                    await service.refreshPairing();
                  }
                  await _refreshPending();
                },
                onCancel: () => service.stop(reason: 'tvCancel'),
                onApprove: (id) async {
                  await service.approve(id);
                  await _refreshPending();
                },
                onReject: (id) async {
                  await service.reject(id);
                  await _refreshPending();
                },
                // 结束连接只作废当前会话与令牌，保留监听：手机能收到
                // “已结束”提示，电视也能直接刷新二维码再次配对。
                onEnd: () => service.revokeSession(reason: 'tvEnd'),
                onBack: () async => Navigator.of(context).maybePop(),
              ),
      ),
    );
  }
}
