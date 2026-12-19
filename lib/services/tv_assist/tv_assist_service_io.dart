// MISA-06-01 手机协助电视：B 的本机短时配对与遥控服务（IO 实现）。
//
// 设计边界：
//   · 只在电视用户主动打开“手机协助”时启动；默认不监听任何端口；
//   · 监听与授权完全独立于 lan_server（同步/设备流转）与播放中继；
//     停止本服务不影响原有同步、流转或播放；
//   · 配对凭据（secret/短码）一次性、短时有效；批准后才发放当前会话令牌；
//   · 手机只提交候选导入地址与限定动作，不接触订阅原文、历史或本地路径；
//   · 导入确认、替换配置、放宽家庭限制、中断其他播放只能由电视本机确认；
//   · 凭据、令牌、订阅地址不写日志/统计/审计事件。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../../models/tv_assist_contract.dart';
import 'tv_assist_types.dart';

/// 手机协助电视服务（IO 平台真实本机 HTTP）。
class TvAssistService {
  TvAssistService({
    DateTime Function()? now,
    this.currentMemberIdProvider,
    this.memberAllowedProvider,
    this.allowsActionProvider,
    this.targetAvailableProvider,
    this.localConfirmRequiredProvider,
    this.scanTtl = kTvAssistScanTtl,
    this.idleTtl = kTvAssistIdleTtl,
    this.sessionTtl = kTvAssistSessionTtl,
    this.limits = const TvAssistLimits(),
    this.defaultPort = 19880,
    TvAssistServiceMetrics? metrics,
  }) : _now = now ?? DateTime.now,
       metrics = metrics ?? TvAssistServiceMetrics();

  final DateTime Function() _now;

  /// 当前电视档案；与启动时成员不一致时立即结束连接（A 注入 activeViewerId）。
  final String Function()? currentMemberIdProvider;

  /// 当前成员是否仍允许手机协助（A 注入家庭权限/儿童规则）。
  final bool Function()? memberAllowedProvider;

  /// 该动作在当前成员/页面是否允许（例如锁定、儿童档案、无播放器）。
  final bool Function(TvAssistAction action)? allowsActionProvider;

  /// 该动作的目标页面是否可用（不可用时拒绝且不执行）。
  final bool Function(TvAssistAction action)? targetAvailableProvider;

  /// 电视上正显示需要本机确认的对话框（导入确认/替换配置/放宽限制/中断播放）
  /// 时返回 true；此时手机的 confirm 不得穿透，必须由电视遥控器操作。
  final bool Function()? localConfirmRequiredProvider;

  final Duration scanTtl;
  final Duration idleTtl;
  final Duration sessionTtl;
  final TvAssistLimits limits;
  final int defaultPort;
  final TvAssistServiceMetrics metrics;

  Future<TvAssistActionOutcome> Function(TvAssistActionCommand command)?
  _actionHandler;

  void setActionHandler(
    Future<TvAssistActionOutcome> Function(TvAssistActionCommand) handler,
  ) {
    _actionHandler = handler;
  }

  HttpServer? _server;
  Timer? _timer;
  int _port = 0;
  InternetAddress? _boundAddress;
  String _host = '';
  Set<String> _allowedHosts = <String>{};
  String _memberId = '';
  String _tvName = 'MisaTV';
  String Function(String path)? _assetReader;
  String _sessionId = '';

  TvAssistPhase _phase = TvAssistPhase.off;
  String _message = '';
  String _endedReason = '';
  bool _ticking = false;
  bool _disposed = false;

  DateTime? _entryCreatedAt;
  DateTime? _entryExpiresAt;
  String _pairingSecret = '';
  String _shortCode = '';
  int _pairAttempts = 0;

  _PendingRequest? _pending;
  final Map<String, _PendingRequest> _approvedPending =
      <String, _PendingRequest>{};
  _Session? _session;

  final Map<String, _DedupeEntry> _dedupe = <String, _DedupeEntry>{};
  final Map<String, _HoldState> _holds = <String, _HoldState>{};
  final List<DateTime> _sessionActionTimes = <DateTime>[];

  final Map<String, List<DateTime>> _ipRequests = <String, List<DateTime>>{};
  final Map<String, List<DateTime>> _ipPairFailures =
      <String, List<DateTime>>{};

  Future<void> _queueTail = Future<void>.value();
  int _queued = 0;
  int _generation = 0;

  final StreamController<TvAssistSessionState> _statesController =
      StreamController<TvAssistSessionState>.broadcast();

  final Random _random = Random.secure();

  bool get running => _server != null;
  int get port => _port;
  String get tvName => _tvName;

  /// 当前状态；读取时按可控时钟结算过期。
  TvAssistSessionState get state {
    _tick();
    return _buildState();
  }

  /// 状态变化流（电视面板/宿主监听）。
  Stream<TvAssistSessionState> get states => _statesController.stream;

  /// 当前有效的配对入口（二维码 secret 只在此返回，不进入状态 JSON 或日志）。
  TvAssistPairingInfo? get pairing {
    _tick();
    final exp = _entryExpiresAt;
    if (exp == null || _pairingSecret.isEmpty) return null;
    if (_phase != TvAssistPhase.waitingScan &&
        _phase != TvAssistPhase.connected) {
      return null;
    }
    if (!_now().isBefore(exp)) return null;
    return TvAssistPairingInfo(
      sessionId: _sessionId,
      secret: _pairingSecret,
      pairingUrl: pairingUrl,
      shortCode: _shortCode,
      expiresAtMs: exp.millisecondsSinceEpoch,
      tvName: _tvName,
    );
  }

  /// 手机浏览器可直接打开的配对入口地址（页面内从 URL fragment 读取一次性
  /// secret；fragment 不随 HTTP 请求发送，不进入访问日志）。
  String? get qrEntryUrl {
    final info = pairing;
    if (info == null) return null;
    return '${info.pairingUrl}#session=${info.sessionId}&secret=${info.secret}';
  }

  String get pairingUrl => _port > 0 ? 'http://$_host:$_port/assist/' : '';

  /// 启动监听并生成一次性配对入口。端口被占用时回落到临时端口。
  Future<TvAssistSessionState> start({
    required String memberId,
    required String tvName,
    String Function(String path)? assetReader,
    InternetAddress? bindAddress,
    int? port,
    String? hostAddress,
  }) async {
    final member = memberId.trim();
    if (member.isEmpty) {
      throw ArgumentError.value(memberId, 'memberId', '必须指定当前成员');
    }
    if (_disposed) throw StateError('服务已释放');
    if (_server != null) {
      await stop(reason: 'restart');
    }
    _memberId = member;
    _tvName = tvName.trim().isEmpty ? 'MisaTV' : tvName.trim();
    _assetReader = assetReader;
    final address = bindAddress ?? InternetAddress.anyIPv4;
    final wantPort = port ?? defaultPort;
    HttpServer server;
    try {
      server = await HttpServer.bind(address, wantPort);
    } on SocketException {
      if (wantPort == 0) rethrow;
      server = await HttpServer.bind(address, 0);
    }
    _server = server;
    _port = server.port;
    _boundAddress = address;
    _host = await _resolveHost(address, hostAddress);
    _allowedHosts = await _resolveAllowedHosts(_host);
    server.listen((request) {
      unawaited(_handle(request));
    }, onError: (_) {});
    _sessionId = 'sess-${_randomHex(6)}';
    _session = null;
    _pending = null;
    _approvedPending.clear();
    _dedupe.clear();
    _holds.clear();
    _sessionActionTimes.clear();
    _ipRequests.clear();
    _ipPairFailures.clear();
    _queued = 0;
    _generation = 0;
    _queueTail = Future<void>.value();
    _phase = TvAssistPhase.waitingScan;
    _message = '';
    _endedReason = '';
    _newEntry();
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    _emit();
    return _buildState();
  }

  /// 停止监听并作废全部凭据、待确认申请、会话与未执行请求。
  Future<void> stop({String reason = 'user'}) async {
    if (_phase == TvAssistPhase.off && _server == null) return;
    _timer?.cancel();
    _timer = null;
    final server = _server;
    _server = null;
    _port = 0;
    _clearEntry();
    _session = null;
    _pending = null;
    _approvedPending.clear();
    _dedupe.clear();
    _holds.clear();
    _sessionActionTimes.clear();
    _queued = 0;
    _generation = 0;
    _queueTail = Future<void>.value();
    _phase = TvAssistPhase.ended;
    _endedReason = reason;
    _message = _messageForEndReason(reason);
    _emit();
    if (server != null) {
      try {
        await server.close(force: true);
      } catch (_) {}
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    await stop(reason: 'dispose');
    _disposed = true;
    await _statesController.close();
  }

  /// 生成新的配对入口：
  /// · 未连接/已结束/已过期：作废旧申请，回到等待扫码；
  /// · 已连接：保留旧连接，仅生成“换机申请”入口，新手机申请后仍需电视确认，
  ///   批准时先撤销旧连接再切换。
  Future<TvAssistSessionState> refreshPairing() async {
    if (_phase == TvAssistPhase.off) return state;
    _tick();
    if (_phase == TvAssistPhase.connected) {
      _newEntry();
      _message = '';
      _emit();
      return _buildState();
    }
    _pending = null;
    _newEntry();
    _phase = TvAssistPhase.waitingScan;
    _endedReason = '';
    _message = '';
    _emit();
    return _buildState();
  }

  /// 电视查看待确认申请（最多一条；连接中可能是换机申请）。
  Future<List<TvAssistPairRequest>> pendingRequests() async {
    _tick();
    final p = _pending;
    if (p == null) return const <TvAssistPairRequest>[];
    return <TvAssistPairRequest>[
      TvAssistPairRequest(
        requestId: p.requestId,
        sessionId: _sessionId,
        phoneLabel: p.phoneLabel,
        requestedAtMs: p.requestedAt.millisecondsSinceEpoch,
        addressHint: p.addressHint,
      ),
    ];
  }

  bool isSwitchRequest(String requestId) =>
      _pending != null &&
      _pending!.requestId == requestId &&
      _pending!.switchRequest;

  /// 电视本机批准连接申请；连接中批准换机时先撤销旧连接再发放新令牌。
  Future<TvAssistSessionState> approve(String requestId) async {
    if (_phase == TvAssistPhase.off) return state;
    _tick();
    final p = _pending;
    if (p == null || p.requestId != requestId) return _buildState();
    final member = currentMemberIdProvider?.call() ?? _memberId;
    if (member.isEmpty || member != _memberId) {
      _pending = null;
      _clearEntry();
      _phase = TvAssistPhase.ended;
      _endedReason = 'memberChanged';
      _message = '当前档案已切换，连接申请已失效';
      metrics.memberChanges++;
      _event({
        'type': 'approve',
        'requestId': p.requestId,
        'result': 'rejected',
        'reason': 'memberChanged',
      });
      _emit();
      return _buildState();
    }
    if (memberAllowedProvider != null && memberAllowedProvider!() != true) {
      _pending = null;
      _clearEntry();
      _phase = TvAssistPhase.ended;
      _endedReason = 'permissionDenied';
      _message = '当前档案没有手机协助权限，连接申请已失效';
      metrics.permissionRevokes++;
      _event({
        'type': 'approve',
        'requestId': p.requestId,
        'result': 'rejected',
        'reason': 'permissionDenied',
      });
      _emit();
      return _buildState();
    }
    final now = _now();
    final token = _randomToken(32);
    final hadOldSession = _session != null;
    if (hadOldSession) metrics.revokes++;
    _dedupe.clear();
    _holds.clear();
    _sessionActionTimes.clear();
    _session = _Session(
      sessionId: _sessionId,
      memberId: member,
      phoneLabel: p.phoneLabel,
      token: token,
      createdAt: now,
      lastActivityAt: now,
      maxExpiresAt: now.add(sessionTtl),
    );
    p.approved = true;
    p.sessionToken = token;
    p.approvedAt = now;
    _pending = null;
    _approvedPending[p.pendingToken] = p;
    _clearEntry();
    _phase = TvAssistPhase.connected;
    _endedReason = '';
    _message = '';
    metrics.approvals++;
    _event({
      'type': 'approve',
      'requestId': p.requestId,
      'result': 'approved',
      'switchPhone': p.switchRequest,
      'replacedSession': hadOldSession,
    });
    _emit();
    return _buildState();
  }

  /// 电视本机拒绝申请；连接中拒绝换机时旧连接保持不变。
  Future<TvAssistSessionState> reject(String requestId) async {
    if (_phase == TvAssistPhase.off) return state;
    _tick();
    final p = _pending;
    if (p == null || p.requestId != requestId) return _buildState();
    _pending = null;
    metrics.rejections++;
    if (_phase == TvAssistPhase.connected) {
      _clearEntry();
      _message = '';
      _event({
        'type': 'reject',
        'requestId': p.requestId,
        'result': 'rejected',
        'switchPhone': true,
      });
      _emit();
      return _buildState();
    }
    _clearEntry();
    _phase = TvAssistPhase.ended;
    _endedReason = 'rejected';
    _message = '电视已拒绝连接申请，请在电视上刷新配对码';
    _event({
      'type': 'reject',
      'requestId': p.requestId,
      'result': 'rejected',
      'switchPhone': false,
    });
    _emit();
    return _buildState();
  }

  /// 电视结束当前连接/待确认申请（旧令牌立即失效）；监听保留以便刷新配对码。
  Future<TvAssistSessionState> revokeSession({
    String reason = 'endedByTv',
  }) async {
    if (_phase == TvAssistPhase.off) return state;
    _tick();
    if (_phase == TvAssistPhase.waitingScan &&
        _entryExpiresAt == null &&
        _session == null &&
        _pending == null) {
      return _buildState();
    }
    _endSession(reason, _messageForEndReason(reason), expired: false);
    _emit();
    return _buildState();
  }

  /// 宿主通知上下文变化。
  ///
  /// [subscriptionChanged] = true 表示电视刚完成一次订阅导入/提交：保留当前
  /// 手机连接（仅限原成员与仍允许的遥控动作），作废全部旧预览/去重结果与
  /// 排队中的旧请求。其他上下文变化（切档、撤权、换网络、退出等）无法确定
  /// 时直接结束连接与待确认申请。
  void notifyContextChanged({
    String reason = 'contextChanged',
    bool subscriptionChanged = false,
    String? memberId,
  }) {
    if (_phase == TvAssistPhase.off) return;
    _tick();
    if (subscriptionChanged) {
      // 订阅变化：保留当前手机连接与原请求去重记录（重复 ID 仍返回原结果，
      // 不会重复执行）；递增上下文代号，使排队中尚未执行的旧请求在出队时
      // 作废，并清空长按状态（旧页面预览全部失效）。
      _generation++;
      _holds.clear();
      metrics.contextInvalidations++;
      final s = _session;
      if (s != null && !_sessionContextValid(s, overrideMemberId: memberId)) {
        _endForContext(s);
      }
      _event({'type': 'context', 'result': 'subscriptionChanged'});
      _emit();
      return;
    }
    _endSession(reason, _messageForEndReason(reason), expired: false);
    _event({'type': 'context', 'result': 'ended', 'reason': reason});
    _emit();
  }

  /// 可控时钟测试或宿主定时器调用：结算过期、清理长按与已批准令牌。
  void checkExpiry() => _tick();

  /// 进程内提交手机请求（供 A 的集成测试/宿主调用；HTTP 路径会先校验令牌）。
  Future<TvAssistResponse> submitFromPhone(TvAssistRequest request) async {
    _tick();
    final s = _session;
    if (s == null ||
        _phase != TvAssistPhase.connected ||
        request.sessionId.isEmpty ||
        request.sessionId != s.sessionId) {
      metrics.actionsUnauthorized++;
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.unauthorized,
        message: '电视尚未确认连接或连接已结束',
        state: _staleState(),
      );
    }
    if (!_sessionContextValid(s)) {
      _endForContext(s);
      _emit();
      metrics.actionsUnauthorized++;
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.unauthorized,
        message: '当前档案或权限已变化，连接已结束',
        state: _staleState(),
      );
    }
    if (request.protocolVersion != kTvAssistProtocolVersion) {
      metrics.actionsRejected++;
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.unsupported,
        message: '协议版本不受支持',
        state: _phoneStateForSession(s),
      );
    }
    return _enqueueOrDedupe(s, request);
  }

  // ---------------------------------------------------------------------------
  // 状态与过期
  // ---------------------------------------------------------------------------

  void _newEntry() {
    final now = _now();
    _entryCreatedAt = now;
    _entryExpiresAt = now.add(scanTtl);
    _pairingSecret = _randomToken(24);
    String code;
    do {
      code = (100000 + _random.nextInt(900000)).toString();
    } while (code == _shortCode);
    _shortCode = code;
    _pairAttempts = 0;
  }

  void _clearEntry() {
    _entryCreatedAt = null;
    _entryExpiresAt = null;
    _pairingSecret = '';
    _shortCode = '';
    _pairAttempts = 0;
  }

  bool _sessionContextValid(_Session session, {String? overrideMemberId}) {
    final current = overrideMemberId ?? currentMemberIdProvider?.call();
    if (overrideMemberId != null && overrideMemberId != session.memberId) {
      return false;
    }
    if (currentMemberIdProvider != null && current != session.memberId) {
      return false;
    }
    if (memberAllowedProvider != null && memberAllowedProvider!() != true) {
      return false;
    }
    return true;
  }

  void _endForContext(_Session session) {
    final memberChanged =
        currentMemberIdProvider != null &&
        currentMemberIdProvider!.call() != session.memberId;
    final permission =
        memberAllowedProvider != null && memberAllowedProvider!() != true;
    final reason = memberChanged
        ? 'memberChanged'
        : (permission ? 'permissionDenied' : 'contextChanged');
    final message = memberChanged
        ? '当前档案已切换，连接已结束'
        : (permission ? '当前档案权限已变化，连接已结束' : '上下文已变化，连接已结束');
    _endSession(reason, message, expired: false);
  }

  void _endSession(String reason, String message, {required bool expired}) {
    final hadSession = _session != null;
    final hadPending = _pending != null;
    _session = null;
    _pending = null;
    _approvedPending.clear();
    _dedupe.clear();
    _holds.clear();
    _sessionActionTimes.clear();
    _clearEntry();
    _phase = expired ? TvAssistPhase.expired : TvAssistPhase.ended;
    _endedReason = reason;
    _message = message;
    if (hadSession || hadPending) {
      switch (reason) {
        case 'expired':
          metrics.expiries++;
        case 'memberChanged':
          metrics.memberChanges++;
        case 'permissionDenied':
          metrics.permissionRevokes++;
        default:
          metrics.revokes++;
      }
    }
    _event({
      'type': 'end',
      'reason': reason,
      'hadSession': hadSession,
      'hadPending': hadPending,
    });
  }

  String _messageForEndReason(String reason) {
    switch (reason) {
      case 'expired':
        return '连接已过期，请重新扫码';
      case 'memberChanged':
        return '当前档案已切换，连接已结束';
      case 'permissionDenied':
        return '当前档案权限已变化，连接已结束';
      case 'networkChanged':
        return '网络已变化，请在电视上刷新配对码后重新连接';
      case 'replacedByNewPhone':
        return '电视已切换为新的手机连接';
      case 'rejected':
        return '电视已拒绝连接申请';
      case 'tvExit':
      case 'dispose':
      case 'user':
        return '手机协助已结束';
      default:
        return '连接已结束，请重新扫码';
    }
  }

  void _tick() {
    if (_ticking) return;
    if (_phase == TvAssistPhase.off) return;
    _ticking = true;
    try {
      final now = _now();
      var changed = false;
      _cleanupHolds(now);
      _approvedPending.removeWhere((_, p) {
        final at = p.approvedAt;
        return at == null || now.difference(at) > limits.approvedTokenGrace;
      });
      if (_entryExpiresAt != null && !now.isBefore(_entryExpiresAt!)) {
        if (_phase == TvAssistPhase.waitingScan) {
          _clearEntry();
          _phase = TvAssistPhase.expired;
          _endedReason = 'expired';
          _message = '配对码已过期，请在电视上刷新';
          metrics.expiries++;
          _event({'type': 'expire', 'what': 'pairingEntry'});
          changed = true;
        } else if (_phase == TvAssistPhase.waitingConfirm) {
          _pending = null;
          _clearEntry();
          _phase = TvAssistPhase.expired;
          _endedReason = 'expired';
          _message = '等待电视确认已超时，请刷新配对码';
          metrics.expiries++;
          _event({'type': 'expire', 'what': 'pendingRequest'});
          changed = true;
        } else if (_phase == TvAssistPhase.connected) {
          // 换机入口过期：旧连接不受影响。
          _clearEntry();
          changed = true;
        }
      }
      if (_phase == TvAssistPhase.connected) {
        final s = _session;
        if (s == null) {
          _phase = TvAssistPhase.ended;
          _endedReason = 'contextChanged';
          _message = '连接已结束';
          changed = true;
        } else if (!_sessionContextValid(s)) {
          _endForContext(s);
          changed = true;
        } else if (!now.isBefore(s.maxExpiresAt) ||
            !now.isBefore(s.lastActivityAt.add(idleTtl))) {
          _endSession('expired', '连接已过期，请重新扫码', expired: true);
          changed = true;
        }
      }
      if (changed) _emit();
    } finally {
      _ticking = false;
    }
  }

  void _emit() {
    if (_disposed || _statesController.isClosed) return;
    _statesController.add(_buildState());
  }

  TvAssistSessionState _buildState() {
    final now = _now();
    switch (_phase) {
      case TvAssistPhase.off:
        return TvAssistSessionState(
          phase: TvAssistPhase.off,
          tvName: _tvName,
          message: _message,
        );
      case TvAssistPhase.waitingScan:
        return TvAssistSessionState(
          phase: TvAssistPhase.waitingScan,
          sessionId: _sessionId,
          memberId: _memberId,
          tvName: _tvName,
          shortCode: _shortCode,
          pairingUrl: pairingUrl,
          createdAtMs: _entryCreatedAt?.millisecondsSinceEpoch ?? 0,
          expiresAtMs: _entryExpiresAt?.millisecondsSinceEpoch ?? 0,
          remainingMs: _remainingMs(_entryExpiresAt, now),
          canControl: false,
          awaitingConfirm: false,
          message: _message,
        );
      case TvAssistPhase.waitingConfirm:
        final p = _pending;
        return TvAssistSessionState(
          phase: TvAssistPhase.waitingConfirm,
          sessionId: _sessionId,
          memberId: _memberId,
          tvName: _tvName,
          phoneLabel: p?.phoneLabel ?? '',
          shortCode: '',
          pairingUrl: pairingUrl,
          createdAtMs: _entryCreatedAt?.millisecondsSinceEpoch ?? 0,
          expiresAtMs: _entryExpiresAt?.millisecondsSinceEpoch ?? 0,
          remainingMs: _remainingMs(_entryExpiresAt, now),
          canControl: false,
          awaitingConfirm: true,
          message: _message.isEmpty ? '等待电视确认' : _message,
        );
      case TvAssistPhase.connected:
        final s = _session;
        if (s == null) {
          return TvAssistSessionState(
            phase: TvAssistPhase.ended,
            tvName: _tvName,
            message: '连接已结束',
          );
        }
        final expiresAt = _sessionExpiresAt(s);
        return TvAssistSessionState(
          phase: TvAssistPhase.connected,
          sessionId: s.sessionId,
          memberId: s.memberId,
          tvName: _tvName,
          phoneLabel: s.phoneLabel,
          shortCode: _entryExpiresAt != null ? _shortCode : '',
          pairingUrl: pairingUrl,
          createdAtMs: s.createdAt.millisecondsSinceEpoch,
          expiresAtMs: expiresAt.millisecondsSinceEpoch,
          remainingMs: _remainingMs(expiresAt, now),
          canControl: true,
          awaitingConfirm: false,
          message: '',
        );
      case TvAssistPhase.ended:
      case TvAssistPhase.expired:
        return TvAssistSessionState(
          phase: _phase,
          sessionId: _sessionId,
          tvName: _tvName,
          message: _message,
        );
    }
  }

  DateTime _sessionExpiresAt(_Session s) {
    final idle = s.lastActivityAt.add(idleTtl);
    return s.maxExpiresAt.isBefore(idle) ? s.maxExpiresAt : idle;
  }

  int _remainingMs(DateTime? expiry, DateTime now) {
    if (expiry == null) return 0;
    final diff = expiry.difference(now).inMilliseconds;
    return diff > 0 ? diff : 0;
  }

  TvAssistSessionState _phoneStateForSession(_Session s) {
    final now = _now();
    final expiresAt = _sessionExpiresAt(s);
    final remaining = _remainingMs(expiresAt, now);
    return TvAssistSessionState(
      phase: TvAssistPhase.connected,
      sessionId: s.sessionId,
      memberId: s.memberId,
      tvName: _tvName,
      phoneLabel: s.phoneLabel,
      createdAtMs: s.createdAt.millisecondsSinceEpoch,
      expiresAtMs: expiresAt.millisecondsSinceEpoch,
      remainingMs: remaining,
      canControl: remaining > 0,
      awaitingConfirm: false,
      message: '',
    );
  }

  TvAssistSessionState _pendingState(_PendingRequest p) {
    final now = _now();
    final remaining = _remainingMs(p.expiresAt, now);
    return TvAssistSessionState(
      phase: TvAssistPhase.waitingConfirm,
      sessionId: _sessionId,
      tvName: _tvName,
      phoneLabel: p.phoneLabel,
      createdAtMs: p.requestedAt.millisecondsSinceEpoch,
      expiresAtMs: p.expiresAt.millisecondsSinceEpoch,
      remainingMs: remaining,
      canControl: false,
      awaitingConfirm: true,
      message: p.switchRequest ? '等待电视确认更换手机' : '等待电视确认',
    );
  }

  TvAssistSessionState _publicState() {
    final now = _now();
    switch (_phase) {
      case TvAssistPhase.off:
        return TvAssistSessionState(
          phase: TvAssistPhase.off,
          tvName: _tvName,
          message: _message,
        );
      case TvAssistPhase.waitingScan:
        return TvAssistSessionState(
          phase: TvAssistPhase.waitingScan,
          tvName: _tvName,
          remainingMs: _remainingMs(_entryExpiresAt, now),
          canControl: false,
          awaitingConfirm: false,
        );
      case TvAssistPhase.waitingConfirm:
        return TvAssistSessionState(
          phase: TvAssistPhase.waitingConfirm,
          tvName: _tvName,
          remainingMs: _remainingMs(_entryExpiresAt, now),
          canControl: false,
          awaitingConfirm: true,
        );
      case TvAssistPhase.connected:
        final s = _session;
        return TvAssistSessionState(
          phase: TvAssistPhase.connected,
          tvName: _tvName,
          remainingMs: s == null ? 0 : _remainingMs(_sessionExpiresAt(s), now),
          canControl: false,
          awaitingConfirm: false,
        );
      case TvAssistPhase.ended:
      case TvAssistPhase.expired:
        return TvAssistSessionState(
          phase: _phase,
          tvName: _tvName,
          message: _message,
        );
    }
  }

  /// 旧令牌/失效凭据返回的状态：不泄露新连接的 sessionId 或可控制状态。
  TvAssistSessionState _staleState() {
    if (_phase == TvAssistPhase.connected) {
      return TvAssistSessionState(
        phase: TvAssistPhase.ended,
        tvName: _tvName,
        message: _staleMessage(),
      );
    }
    final pub = _publicState();
    if (pub.phase == TvAssistPhase.waitingScan ||
        pub.phase == TvAssistPhase.waitingConfirm) {
      return TvAssistSessionState(
        phase: TvAssistPhase.ended,
        tvName: _tvName,
        message: _staleMessage(),
      );
    }
    return pub;
  }

  String _staleMessage() {
    if (_phase == TvAssistPhase.connected) {
      return '连接已结束或已被新手机替换，请重新扫码';
    }
    if (_message.isNotEmpty) return _message;
    return '电视尚未确认连接或连接已结束';
  }

  Map<String, dynamic> _pendingInfo(_PendingRequest p) => {
    'requestId': p.requestId,
    'verifyCode': p.verifyCode,
    'phoneLabel': p.phoneLabel,
    'addressHint': p.addressHint,
    'expiresAtMs': p.expiresAt.millisecondsSinceEpoch,
    'switchPhone': p.switchRequest,
  };

  // ---------------------------------------------------------------------------
  // 配对申请
  // ---------------------------------------------------------------------------

  TvAssistResponse _applyRejected(
    String requestId,
    TvAssistRejectReason reason,
    String message, {
    bool retryable = false,
    TvAssistSessionState? state,
  }) {
    metrics.pairRejected++;
    _event({
      'type': 'pair',
      'requestId': requestId,
      'result': 'rejected',
      'reason': reason.wire,
      'retryable': retryable,
    });
    return TvAssistResponse.rejected(
      requestId: requestId,
      reason: reason,
      retryable: retryable,
      message: message,
      state: state ?? _publicState(),
    );
  }

  TvAssistResponse _apply(
    Map<String, dynamic> body,
    InternetAddress remote,
    String remoteKey,
  ) {
    _tick();
    metrics.pairAttempts++;
    final requestId = (body['requestId'] ?? '').toString().trim();
    final proto = (body['protocolVersion'] ?? '').toString().trim();
    if (proto != kTvAssistProtocolVersion) {
      return _applyRejected(
        requestId,
        TvAssistRejectReason.unsupported,
        '协议版本不受支持',
      );
    }
    final now = _now();
    final failures = _ipPairFailures[remoteKey];
    if (failures != null) {
      failures.removeWhere(
        (t) => now.difference(t) > const Duration(minutes: 1),
      );
      if (failures.length >= limits.ipFailedPairAttempts) {
        metrics.pairRateLimited++;
        return _applyRejected(
          requestId,
          TvAssistRejectReason.busy,
          '尝试次数过多，请稍后再试',
          retryable: true,
        );
      }
    }
    if (_pending != null) {
      return _applyRejected(
        requestId,
        TvAssistRejectReason.busy,
        '已有待电视确认的申请，请稍候',
        retryable: true,
      );
    }
    final entryActive =
        _entryExpiresAt != null &&
        _pairingSecret.isNotEmpty &&
        now.isBefore(_entryExpiresAt!);
    if (!entryActive) {
      if (_phase == TvAssistPhase.connected) {
        return _applyRejected(
          requestId,
          TvAssistRejectReason.unauthorized,
          '当前已有手机连接，请在电视上结束连接后重新扫码',
        );
      }
      if (_phase == TvAssistPhase.expired) {
        return _applyRejected(
          requestId,
          TvAssistRejectReason.expired,
          '配对码已过期，请在电视上刷新',
        );
      }
      return _applyRejected(
        requestId,
        TvAssistRejectReason.unauthorized,
        '配对码已失效，请在电视上刷新',
      );
    }
    final secret = (body['secret'] ?? '').toString().trim();
    final shortCode = (body['shortCode'] ?? '').toString().trim();
    final secretOk =
        secret.isNotEmpty && _constantTimeEquals(secret, _pairingSecret);
    final codeOk =
        shortCode.isNotEmpty && _constantTimeEquals(shortCode, _shortCode);
    if (!secretOk && !codeOk) {
      _pairAttempts++;
      metrics.pairWrongCode++;
      _ipPairFailures.putIfAbsent(remoteKey, () => <DateTime>[]).add(now);
      final exhausted = _pairAttempts >= limits.maxPairAttempts;
      if (exhausted) {
        _clearEntry();
        _phase = TvAssistPhase.expired;
        _endedReason = 'expired';
        _message = '尝试次数过多，请在电视上刷新配对码';
        metrics.expiries++;
        _emit();
      }
      return _applyRejected(
        requestId,
        TvAssistRejectReason.unauthorized,
        exhausted ? '尝试次数过多，请在电视上刷新配对码' : '配对码或短码不正确',
      );
    }
    var phoneLabel = _sanitizeLabel(
      (body['phoneLabel'] ?? '').toString(),
      fallback: '手机浏览器',
    );
    if (phoneLabel.isEmpty) phoneLabel = '手机浏览器';
    final isSwitch = _phase == TvAssistPhase.connected && _session != null;
    final pending = _PendingRequest(
      requestId: 'req-${_randomHex(8)}',
      pendingToken: _randomToken(24),
      phoneLabel: phoneLabel,
      verifyCode: _randomDigits(6),
      addressHint: _maskAddress(remote),
      requestedAt: now,
      expiresAt: _entryExpiresAt!,
      switchRequest: isSwitch,
    );
    _pending = pending;
    // 扫码口令/短码一次性使用：申请提交后立即失效，需电视刷新才能再次使用。
    _pairingSecret = '';
    _shortCode = '';
    _pairAttempts = 0;
    if (!isSwitch) {
      _phase = TvAssistPhase.waitingConfirm;
      _message = '等待电视确认';
    }
    metrics.pairAccepted++;
    if (isSwitch) metrics.switchRequests++;
    _event({
      'type': 'pair',
      'requestId': pending.requestId,
      'result': 'accepted',
      'switchPhone': isSwitch,
      'phoneLabel': phoneLabel,
    });
    _emit();
    return TvAssistResponse.accepted(
      requestId: pending.requestId,
      result: 'accepted',
      message: isSwitch ? '等待电视确认更换手机' : '等待电视确认',
      state: _pendingState(pending),
      payload: <String, dynamic>{
        'pendingToken': pending.pendingToken,
        'verifyCode': pending.verifyCode,
        'phoneLabel': pending.phoneLabel,
        'addressHint': pending.addressHint,
        'expiresAtMs': pending.expiresAt.millisecondsSinceEpoch,
        'tvName': _tvName,
        'switchPhone': isSwitch,
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 动作：鉴权、去重、排队、执行与返回前复核
  // ---------------------------------------------------------------------------

  Future<TvAssistResponse> _enqueueOrDedupe(
    _Session session,
    TvAssistRequest request,
  ) async {
    metrics.actionsReceived++;
    final fingerprint = _fingerprint(request);
    final existing = _dedupe[request.requestId];
    if (existing != null) {
      if (existing.fingerprint != fingerprint) {
        metrics.actionsInvalid++;
        metrics.actionsRejected++;
        return TvAssistResponse.rejected(
          requestId: request.requestId,
          reason: TvAssistRejectReason.invalidParams,
          message: '请求 ID 与先前内容不一致，已拒绝',
          state: _phoneStateForSession(session),
        );
      }
      final original = await existing.future;
      metrics.actionsDeduplicated++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': original.result,
        'reason': original.reason.wire,
        'executed': original.ok,
        'duplicate': true,
      });
      return _withDuplicate(original);
    }
    if (_queued >= limits.maxQueueDepth) {
      metrics.actionsBusy++;
      metrics.actionsRejected++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'rejected',
        'reason': TvAssistRejectReason.busy.wire,
        'executed': false,
      });
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.busy,
        retryable: true,
        message: '操作排队已满，请稍后重试',
        state: _phoneStateForSession(session),
      );
    }
    final completer = Completer<TvAssistResponse>();
    final generation = _generation;
    _dedupe[request.requestId] = _DedupeEntry(
      fingerprint: fingerprint,
      future: completer.future,
      generation: generation,
    );
    _trimDedupe();
    _queued++;
    final previous = _queueTail;
    final gate = Completer<void>();
    _queueTail = gate.future;
    unawaited(
      previous.then((_) async {
        try {
          final response = await _executeAction(
            session,
            request,
            generation: generation,
          );
          if (!completer.isCompleted) completer.complete(response);
        } catch (_) {
          if (!completer.isCompleted) {
            completer.complete(
              TvAssistResponse.rejected(
                requestId: request.requestId,
                reason: TvAssistRejectReason.internal,
                retryable: true,
                message: '电视处理失败',
                state: _phoneStateForSession(session),
              ),
            );
          }
        } finally {
          _queued--;
          if (!gate.isCompleted) gate.complete();
        }
      }),
    );
    return completer.future;
  }

  Future<TvAssistResponse> _executeAction(
    _Session session,
    TvAssistRequest request, {
    required int generation,
  }) async {
    _tick();
    if (generation != _generation) {
      metrics.actionsRejected++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'rejected',
        'reason': TvAssistRejectReason.unauthorized.wire,
        'executed': false,
        'staleContext': true,
      });
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.unauthorized,
        message: '电视内容已更新，旧操作未执行',
        state: _phoneStateForSession(session),
      );
    }
    if (!identical(_session, session) || !_sessionContextValid(session)) {
      if (identical(_session, session)) {
        _endForContext(session);
        _emit();
      }
      metrics.actionsUnauthorized++;
      metrics.actionsRejected++;
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.unauthorized,
        message: '连接已结束，操作未执行',
        state: _staleState(),
      );
    }
    final invalid = _validateParams(request);
    if (invalid != null) {
      metrics.actionsInvalid++;
      metrics.actionsRejected++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'rejected',
        'reason': invalid.reason.wire,
        'executed': false,
      });
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: invalid.reason,
        message: invalid.message,
        state: _phoneStateForSession(session),
      );
    }
    final holdReject = _checkDirectionHold(request);
    if (holdReject != null) {
      metrics.actionsRejected++;
      if (holdReject.limited) metrics.actionsRepeatLimited++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'rejected',
        'reason': holdReject.reason.wire,
        'executed': false,
        'limited': holdReject.limited,
      });
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: holdReject.reason,
        retryable: holdReject.retryable,
        message: holdReject.message,
        state: _phoneStateForSession(session),
      );
    }
    final now = _now();
    _sessionActionTimes.removeWhere(
      (t) => now.difference(t) >= const Duration(seconds: 1),
    );
    if (_sessionActionTimes.length >= limits.maxActionsPerSecond) {
      metrics.actionsBusy++;
      metrics.actionsRejected++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'rejected',
        'reason': TvAssistRejectReason.busy.wire,
        'executed': false,
      });
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.busy,
        retryable: true,
        message: '操作过于频繁，请稍后重试',
        state: _phoneStateForSession(session),
      );
    }
    if (request.action == TvAssistAction.confirm &&
        (localConfirmRequiredProvider?.call() ?? false)) {
      metrics.actionsLocalConfirmBlocked++;
      metrics.actionsRejected++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'rejected',
        'reason': TvAssistRejectReason.targetUnavailable.wire,
        'executed': false,
        'localConfirmBlocked': true,
      });
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.targetUnavailable,
        message: '该确认需在电视上操作，手机不能代为确认',
        state: _phoneStateForSession(session),
      );
    }
    final allows = allowsActionProvider;
    if (allows != null && !allows(request.action)) {
      metrics.actionsRejected++;
      metrics.actionsUnauthorized++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'rejected',
        'reason': TvAssistRejectReason.unauthorized.wire,
        'executed': false,
      });
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.unauthorized,
        message: '当前档案或页面不允许该操作',
        state: _phoneStateForSession(session),
      );
    }
    final targetAvailable = targetAvailableProvider;
    if (targetAvailable != null && !targetAvailable(request.action)) {
      metrics.actionsTargetUnavailable++;
      metrics.actionsRejected++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'rejected',
        'reason': TvAssistRejectReason.targetUnavailable.wire,
        'executed': false,
      });
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.targetUnavailable,
        retryable: true,
        message: '当前页面不可用，操作未执行',
        state: _phoneStateForSession(session),
      );
    }
    final handler = _actionHandler;
    if (handler == null) {
      metrics.actionsRejected++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'rejected',
        'reason': TvAssistRejectReason.unsupported.wire,
        'executed': false,
      });
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.unsupported,
        message: '电视尚未接入操作处理',
        state: _phoneStateForSession(session),
      );
    }
    session.lastActivityAt = now;
    _sessionActionTimes.add(now);
    TvAssistActionOutcome outcome;
    try {
      outcome = await handler(
        TvAssistActionCommand(
          requestId: request.requestId,
          action: request.action,
          params: Map<String, dynamic>.unmodifiable(request.params),
        ),
      ).timeout(limits.maxActionTimeout);
    } on TimeoutException {
      metrics.actionsRejected++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'rejected',
        'reason': TvAssistRejectReason.internal.wire,
        'executed': false,
        'timeout': true,
      });
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.internal,
        retryable: true,
        message: '电视响应超时，请重试',
        state: _phoneStateForSession(session),
      );
    } catch (_) {
      metrics.actionsRejected++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'rejected',
        'reason': TvAssistRejectReason.internal.wire,
        'executed': false,
      });
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.internal,
        retryable: true,
        message: '电视处理失败',
        state: _phoneStateForSession(session),
      );
    }
    // 异步结果返回前复核：会话/成员/权限/上下文在等待期间变化时不得按成功返回。
    final contextChanged = generation != _generation;
    final stillActive =
        identical(_session, session) &&
        _sessionContextValid(session) &&
        !contextChanged;
    if (!stillActive) {
      final keptForContextChange =
          contextChanged &&
          identical(_session, session) &&
          _sessionContextValid(session);
      if (!keptForContextChange && identical(_session, session)) {
        _endForContext(session);
        _emit();
      }
      metrics.actionsSessionLostAfterAwait++;
      if (outcome.executed) {
        if (request.action == TvAssistAction.submitImport) {
          metrics.actionsAccepted++;
        } else {
          metrics.actionsExecuted++;
        }
      } else {
        metrics.actionsRejected++;
      }
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'rejected',
        'reason': TvAssistRejectReason.unauthorized.wire,
        'executed': outcome.executed,
        'sessionLostAfterAwait': true,
      });
      return TvAssistResponse.rejected(
        requestId: request.requestId,
        reason: TvAssistRejectReason.unauthorized,
        message: keptForContextChange ? '电视内容已更新，操作结果未生效' : '连接已结束，操作结果未生效',
        state: keptForContextChange
            ? _phoneStateForSession(session)
            : _staleState(),
      );
    }
    session.lastActivityAt = _now();
    if (outcome.executed) {
      _approvedPending.removeWhere((_, p) => p.sessionToken == session.token);
      if (request.action == TvAssistAction.submitImport) {
        metrics.actionsAccepted++;
        _event({
          'type': 'action',
          'requestId': request.requestId,
          'action': request.action.wire,
          'result': 'accepted',
          'reason': TvAssistRejectReason.none.wire,
          'executed': true,
        });
        return TvAssistResponse.accepted(
          requestId: request.requestId,
          result: 'accepted',
          message: outcome.message.isNotEmpty ? outcome.message : '已交给电视预览',
          state: _phoneStateForSession(session),
        );
      }
      metrics.actionsExecuted++;
      _event({
        'type': 'action',
        'requestId': request.requestId,
        'action': request.action.wire,
        'result': 'executed',
        'reason': TvAssistRejectReason.none.wire,
        'executed': true,
      });
      return TvAssistResponse.accepted(
        requestId: request.requestId,
        result: 'executed',
        message: outcome.message,
        state: _phoneStateForSession(session),
      );
    }
    metrics.actionsRejected++;
    final reason = outcome.reason == TvAssistRejectReason.none
        ? TvAssistRejectReason.targetUnavailable
        : outcome.reason;
    if (reason == TvAssistRejectReason.busy) metrics.actionsBusy++;
    _event({
      'type': 'action',
      'requestId': request.requestId,
      'action': request.action.wire,
      'result': 'rejected',
      'reason': reason.wire,
      'executed': false,
      'retryable': outcome.retryable,
    });
    return TvAssistResponse.rejected(
      requestId: request.requestId,
      reason: reason,
      retryable: outcome.retryable,
      message: outcome.message.isNotEmpty
          ? outcome.message
          : _defaultRejectMessage(reason),
      state: _phoneStateForSession(session),
    );
  }

  String _defaultRejectMessage(TvAssistRejectReason reason) {
    switch (reason) {
      case TvAssistRejectReason.busy:
        return '电视正忙，请稍后重试';
      case TvAssistRejectReason.targetUnavailable:
        return '当前页面不可用，操作未执行';
      case TvAssistRejectReason.unauthorized:
        return '当前不允许该操作';
      case TvAssistRejectReason.waitingConfirm:
        return '请先在电视上确认连接';
      case TvAssistRejectReason.expired:
        return '连接已过期，请重新扫码';
      case TvAssistRejectReason.unsupported:
        return '当前不支持该操作';
      case TvAssistRejectReason.noSession:
        return '尚未连接';
      case TvAssistRejectReason.invalidParams:
        return '参数无效';
      case TvAssistRejectReason.unknownAction:
        return '未知动作';
      case TvAssistRejectReason.internal:
        return '电视处理失败';
      case TvAssistRejectReason.none:
        return '';
    }
  }

  TvAssistResponse _withDuplicate(TvAssistResponse original) {
    return TvAssistResponse(
      requestId: original.requestId,
      ok: original.ok,
      result: original.result,
      protocolVersion: original.protocolVersion,
      reason: original.reason,
      retryable: original.retryable,
      message: original.message,
      state: original.state,
      payload: <String, dynamic>{...original.payload, 'duplicate': true},
    );
  }

  String _fingerprint(TvAssistRequest request) {
    return '${request.action.wire}|${_canonicalJson(request.params)}';
  }

  String _canonicalJson(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((k) => k.toString()).toList()..sort();
      final parts = <String>[];
      for (final k in keys) {
        parts.add('${jsonEncode(k)}:${_canonicalJson(value[k])}');
      }
      return '{${parts.join(',')}}';
    }
    if (value is List) {
      return '[${value.map(_canonicalJson).join(',')}]';
    }
    return jsonEncode(value);
  }

  void _trimDedupe() {
    while (_dedupe.length > limits.maxDedupeEntries) {
      _dedupe.remove(_dedupe.keys.first);
    }
  }

  // ---------------------------------------------------------------------------
  // 参数校验与长按上限
  // ---------------------------------------------------------------------------

  ({TvAssistRejectReason reason, String message})? _validateParams(
    TvAssistRequest request,
  ) {
    final params = request.params;
    ({TvAssistRejectReason reason, String message}) invalid(String message) =>
        (reason: TvAssistRejectReason.invalidParams, message: message);
    bool onlyKeys(Set<String> allowed) =>
        params.keys.every((k) => allowed.contains(k));
    switch (request.action) {
      case TvAssistAction.search:
        if (!onlyKeys(const {'query'})) return invalid('搜索动作包含未约定的参数');
        final raw = params['query'];
        if (raw is! String) return invalid('搜索词格式无效');
        final query = raw.trim();
        if (query.isEmpty ||
            query.length > kTvAssistMaxSearchLength ||
            _hasControlChars(query)) {
          return invalid('搜索词不能为空且不超过 $kTvAssistMaxSearchLength 字');
        }
        return null;
      case TvAssistAction.submitImport:
        if (!onlyKeys(const {'url', 'note'})) {
          return invalid('导入候选包含未约定的参数');
        }
        final rawUrl = params['url'];
        if (rawUrl is! String) return invalid('订阅地址格式无效');
        final url = rawUrl.trim();
        if (url.isEmpty || url.length > kTvAssistMaxImportUrlLength) {
          return invalid('订阅地址为空或超过 $kTvAssistMaxImportUrlLength 字符');
        }
        final uri = Uri.tryParse(url);
        if (uri == null ||
            uri.host.isEmpty ||
            (uri.scheme != 'http' && uri.scheme != 'https')) {
          return invalid('仅支持 http/https 订阅地址');
        }
        if (uri.userInfo.isNotEmpty || _hasSensitiveCredential(uri)) {
          return invalid('弱保护传输不接收含账号、口令或令牌的地址，请在电视本地导入');
        }
        if (params.containsKey('note')) {
          final note = params['note'];
          if (note is! String || note.length > 200 || _hasControlChars(note)) {
            return invalid('备注格式无效或超过 200 字');
          }
        }
        return null;
      case TvAssistAction.direction:
        if (!onlyKeys(const {'direction', 'holdId', 'seq'})) {
          return invalid('方向动作包含未约定的参数');
        }
        if (TvAssistDirection.tryFromWire(params['direction']) == null) {
          return invalid('方向参数无效');
        }
        final holdRaw = params['holdId'];
        if (holdRaw != null) {
          if (holdRaw is! String ||
              holdRaw.isEmpty ||
              holdRaw.length > 64 ||
              !RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(holdRaw)) {
            return invalid('长按标识无效');
          }
        }
        final seqRaw = params['seq'];
        if (seqRaw != null) {
          if (seqRaw is! int ||
              seqRaw < 0 ||
              seqRaw > limits.maxDirectionRepeats) {
            return invalid('长按序号无效');
          }
          if (seqRaw > 0 && holdRaw == null) {
            return invalid('长按序号缺少长按标识');
          }
        }
        return null;
      case TvAssistAction.confirm:
      case TvAssistAction.back:
      case TvAssistAction.pause:
      case TvAssistAction.resume:
      case TvAssistAction.volumeUp:
      case TvAssistAction.volumeDown:
      case TvAssistAction.previousEpisode:
      case TvAssistAction.nextEpisode:
        if (params.isNotEmpty) return invalid('该动作不接受参数');
        return null;
    }
  }

  bool _hasControlChars(String value) {
    for (final unit in value.codeUnits) {
      if (unit < 0x20 || unit == 0x7f) return true;
    }
    return false;
  }

  bool _hasSensitiveCredential(Uri uri) {
    final keys = <String>[
      ...uri.queryParameters.keys,
      for (final part in uri.fragment.split('&'))
        if (part.contains('=')) part.split('=').first,
    ];
    for (final raw in keys) {
      final key = raw.trim().toLowerCase();
      if (key.isEmpty) continue;
      if (const {
        'key',
        'sign',
        'code',
        'user',
        'uid',
        'pwd',
        'pass',
        'sid',
      }.contains(key)) {
        return true;
      }
      for (final marker in const [
        'token',
        'passw',
        'secret',
        'apikey',
        'api_key',
        'auth',
        'cookie',
        'session',
        'account',
        'username',
        'credential',
      ]) {
        if (key.contains(marker)) return true;
      }
    }
    return false;
  }

  ({TvAssistRejectReason reason, String message, bool retryable, bool limited})?
  _checkDirectionHold(TvAssistRequest request) {
    if (request.action != TvAssistAction.direction) return null;
    final holdId = (request.params['holdId'] ?? '').toString();
    if (holdId.isEmpty) return null;
    final direction = (request.params['direction'] ?? '').toString();
    final seq = (request.params['seq'] as int?) ?? 0;
    final now = _now();
    final state = _holds[holdId];
    if (seq == 0) {
      _holds[holdId] = _HoldState(count: 1, lastAt: now, direction: direction);
      return null;
    }
    if (state == null || state.direction != direction) {
      return (
        reason: TvAssistRejectReason.busy,
        message: '长按已结束，请松开后重试',
        retryable: false,
        limited: false,
      );
    }
    if (state.count >= limits.maxDirectionRepeats) {
      return (
        reason: TvAssistRejectReason.busy,
        message: '长按次数已达上限，请松开后重试',
        retryable: false,
        limited: true,
      );
    }
    if (seq != state.count) {
      return (
        reason: TvAssistRejectReason.invalidParams,
        message: '长按序列不连续',
        retryable: false,
        limited: false,
      );
    }
    if (now.difference(state.lastAt) < limits.minDirectionRepeatInterval) {
      return (
        reason: TvAssistRejectReason.busy,
        message: '操作过快，请稍后重试',
        retryable: true,
        limited: false,
      );
    }
    state.count++;
    state.lastAt = now;
    return null;
  }

  void _cleanupHolds(DateTime now) {
    _holds.removeWhere((_, s) => now.difference(s.lastAt) > limits.maxHoldAge);
  }

  // ---------------------------------------------------------------------------
  // HTTP 层
  // ---------------------------------------------------------------------------

  Future<void> _handle(HttpRequest request) async {
    metrics.httpRequests++;
    final res = request.response;
    try {
      final remote = request.connectionInfo?.remoteAddress;
      if (remote == null || !_isAllowedRemote(remote)) {
        metrics.httpRejected++;
        return await _plainError(res, 403, 'forbidden');
      }
      if (!_isAllowedHost(request)) {
        metrics.httpRejected++;
        return await _plainError(res, 403, 'forbiddenHost');
      }
      final path = request.uri.path;
      if (path.startsWith('/assist/')) {
        final remoteKey = remote.address;
        if (!_recordIpRequest(remoteKey)) {
          metrics.httpRejected++;
          return await _json(res, 429, <String, dynamic>{
            'protocolVersion': kTvAssistProtocolVersion,
            'requestId': '',
            'ok': false,
            'result': 'rejected',
            'reason': TvAssistRejectReason.busy.wire,
            'retryable': true,
            'message': '请求过于频繁，请稍后重试',
          });
        }
      }
      if (path == '/assist') {
        if (request.method != 'GET') {
          return await _plainError(res, 405, 'methodNotAllowed', allow: 'GET');
        }
        res.statusCode = 308;
        res.headers.set(HttpHeaders.locationHeader, '/assist/');
        await res.close();
        return;
      }
      if (path == '/assist/' || path == '/assist/index.html') {
        if (request.method != 'GET') {
          return await _plainError(res, 405, 'methodNotAllowed', allow: 'GET');
        }
        return await _serveAsset(res, 'index.html');
      }
      if (path.startsWith('/assist/assets/')) {
        if (request.method != 'GET') {
          return await _plainError(res, 405, 'methodNotAllowed', allow: 'GET');
        }
        return await _serveAsset(res, path.substring('/assist/assets/'.length));
      }
      if (path == '/assist/state') {
        if (request.method != 'GET') {
          return await _plainError(res, 405, 'methodNotAllowed', allow: 'GET');
        }
        return await _handleState(request, res);
      }
      if (path == '/assist/apply') {
        if (request.method != 'POST') {
          return await _plainError(res, 405, 'methodNotAllowed', allow: 'POST');
        }
        if (!_originAllowed(request)) {
          metrics.httpRejected++;
          return await _plainError(res, 403, 'forbiddenOrigin');
        }
        return await _handleApplyHttp(request, res, remote);
      }
      if (path == '/assist/action') {
        if (request.method != 'POST') {
          return await _plainError(res, 405, 'methodNotAllowed', allow: 'POST');
        }
        if (!_originAllowed(request)) {
          metrics.httpRejected++;
          return await _plainError(res, 403, 'forbiddenOrigin');
        }
        return await _handleActionHttp(request, res);
      }
      return await _plainError(res, 404, 'notFound');
    } catch (_) {
      try {
        await _plainError(res, 500, 'internal');
      } catch (_) {}
    }
  }

  Future<void> _handleApplyHttp(
    HttpRequest request,
    HttpResponse res,
    InternetAddress remote,
  ) async {
    final body = await _readJsonBody(request, res);
    if (body == null) return;
    final response = _apply(body, remote, remote.address);
    await _json(res, 200, response.toJson());
  }

  Future<void> _handleActionHttp(HttpRequest request, HttpResponse res) async {
    final token = _sessionTokenOf(request);
    final body = await _readJsonBody(request, res);
    if (body == null) return;
    final rawRequestId = (body['requestId'] ?? '').toString().trim();
    if (token.isEmpty) {
      metrics.actionsUnauthorized++;
      metrics.actionsRejected++;
      await _json(
        res,
        200,
        TvAssistResponse.rejected(
          requestId: rawRequestId,
          reason: TvAssistRejectReason.unauthorized,
          message: '电视尚未确认连接或连接已结束',
          state: _staleState(),
        ).toJson(),
      );
      return;
    }
    final session = _sessionByToken(token);
    if (session == null) {
      metrics.actionsUnauthorized++;
      metrics.actionsRejected++;
      _event({
        'type': 'action',
        'requestId': rawRequestId,
        'result': 'rejected',
        'reason': TvAssistRejectReason.unauthorized.wire,
        'executed': false,
      });
      await _json(
        res,
        200,
        TvAssistResponse.rejected(
          requestId: rawRequestId,
          reason: TvAssistRejectReason.unauthorized,
          message: _staleMessage(),
          state: _staleState(),
        ).toJson(),
      );
      return;
    }
    _tick();
    if (!identical(_session, session) || !_sessionContextValid(session)) {
      if (identical(_session, session)) {
        _endForContext(session);
        _emit();
      }
      metrics.actionsUnauthorized++;
      metrics.actionsRejected++;
      await _json(
        res,
        200,
        TvAssistResponse.rejected(
          requestId: rawRequestId,
          reason: TvAssistRejectReason.unauthorized,
          message: _staleMessage(),
          state: _staleState(),
        ).toJson(),
      );
      return;
    }
    if (!body.keys.every(
      const {
        'protocolVersion',
        'requestId',
        'sessionId',
        'action',
        'params',
        'clientTimeMs',
      }.contains,
    )) {
      metrics.actionsInvalid++;
      metrics.actionsRejected++;
      await _json(
        res,
        200,
        TvAssistResponse.rejected(
          requestId: rawRequestId,
          reason: TvAssistRejectReason.invalidParams,
          message: '请求包含未约定的字段',
          state: _phoneStateForSession(session),
        ).toJson(),
      );
      return;
    }
    if (rawRequestId.isEmpty || rawRequestId.length > 128) {
      metrics.actionsInvalid++;
      metrics.actionsRejected++;
      await _json(
        res,
        200,
        TvAssistResponse.rejected(
          requestId: rawRequestId,
          reason: TvAssistRejectReason.invalidParams,
          message: '缺少请求 ID 或长度超限',
          state: _phoneStateForSession(session),
        ).toJson(),
      );
      return;
    }
    final action = TvAssistAction.tryFromWire(body['action']);
    if (action == null) {
      metrics.actionsUnknown++;
      metrics.actionsRejected++;
      _event({
        'type': 'action',
        'requestId': rawRequestId,
        'result': 'rejected',
        'reason': TvAssistRejectReason.unknownAction.wire,
        'executed': false,
      });
      await _json(
        res,
        200,
        TvAssistResponse.rejected(
          requestId: rawRequestId,
          reason: TvAssistRejectReason.unknownAction,
          message: '未知动作，未执行',
          state: _phoneStateForSession(session),
        ).toJson(),
      );
      return;
    }
    final proto = (body['protocolVersion'] ?? '').toString().trim();
    if (proto != kTvAssistProtocolVersion) {
      metrics.actionsRejected++;
      await _json(
        res,
        200,
        TvAssistResponse.rejected(
          requestId: rawRequestId,
          reason: TvAssistRejectReason.unsupported,
          message: '协议版本不受支持',
          state: _phoneStateForSession(session),
        ).toJson(),
      );
      return;
    }
    final rawParams = body['params'];
    if (rawParams != null && rawParams is! Map) {
      metrics.actionsInvalid++;
      metrics.actionsRejected++;
      await _json(
        res,
        200,
        TvAssistResponse.rejected(
          requestId: rawRequestId,
          reason: TvAssistRejectReason.invalidParams,
          message: '参数格式无效',
          state: _phoneStateForSession(session),
        ).toJson(),
      );
      return;
    }
    final phoneRequest = TvAssistRequest(
      protocolVersion: proto,
      requestId: rawRequestId,
      sessionId: (body['sessionId'] ?? '').toString(),
      action: action,
      params: rawParams is Map
          ? Map<String, dynamic>.from(rawParams)
          : const <String, dynamic>{},
      clientTimeMs: (body['clientTimeMs'] as num?)?.toInt() ?? 0,
    );
    if (phoneRequest.sessionId.isNotEmpty &&
        phoneRequest.sessionId != session.sessionId) {
      metrics.actionsUnauthorized++;
      metrics.actionsRejected++;
      await _json(
        res,
        200,
        TvAssistResponse.rejected(
          requestId: rawRequestId,
          reason: TvAssistRejectReason.unauthorized,
          message: '会话不匹配',
          state: _phoneStateForSession(session),
        ).toJson(),
      );
      return;
    }
    final response = await _enqueueOrDedupe(session, phoneRequest);
    await _json(res, 200, response.toJson());
  }

  Future<void> _handleState(HttpRequest request, HttpResponse res) async {
    _tick();
    final token = _sessionTokenOf(request);
    final pendingToken = (request.headers.value('x-misa-pending') ?? '').trim();
    Map<String, dynamic> body;
    if (token.isNotEmpty) {
      final session = _sessionByToken(token);
      if (session != null && identical(_session, session)) {
        if (!_sessionContextValid(session)) {
          _endForContext(session);
          _emit();
          body = <String, dynamic>{
            'protocolVersion': kTvAssistProtocolVersion,
            'ok': false,
            'reason': _endedReason.isEmpty ? 'unauthorized' : _endedReason,
            'state': _staleState().toPhoneJson(),
            'message': _staleMessage(),
          };
        } else {
          session.lastActivityAt = _now();
          body = <String, dynamic>{
            'protocolVersion': kTvAssistProtocolVersion,
            'ok': true,
            'state': _phoneStateForSession(session).toPhoneJson(),
          };
        }
      } else {
        body = <String, dynamic>{
          'protocolVersion': kTvAssistProtocolVersion,
          'ok': false,
          'reason': _endedReason.isEmpty ? 'unauthorized' : _endedReason,
          'state': _staleState().toPhoneJson(),
          'message': _staleMessage(),
        };
      }
    } else if (pendingToken.isNotEmpty) {
      final pending = _pending;
      if (pending != null &&
          _constantTimeEquals(pendingToken, pending.pendingToken)) {
        body = <String, dynamic>{
          'protocolVersion': kTvAssistProtocolVersion,
          'ok': true,
          'state': _pendingState(pending).toPhoneJson(),
          'pending': _pendingInfo(pending),
          'message': pending.switchRequest ? '等待电视确认更换手机' : '等待电视确认',
        };
      } else {
        _PendingRequest? approved;
        for (final entry in _approvedPending.entries) {
          if (_constantTimeEquals(pendingToken, entry.key)) {
            approved = entry.value;
            break;
          }
        }
        final session = _session;
        if (approved != null &&
            approved.approved &&
            approved.sessionToken.isNotEmpty &&
            session != null &&
            identical(_session, session) &&
            session.token == approved.sessionToken &&
            _sessionContextValid(session)) {
          session.lastActivityAt = _now();
          body = <String, dynamic>{
            'protocolVersion': kTvAssistProtocolVersion,
            'ok': true,
            'state': _phoneStateForSession(session).toPhoneJson(),
            'pending': _pendingInfo(approved),
            'sessionToken': approved.sessionToken,
          };
        } else {
          final reason = _phase == TvAssistPhase.expired
              ? TvAssistRejectReason.expired
              : (_phase == TvAssistPhase.ended
                    ? TvAssistRejectReason.unauthorized
                    : TvAssistRejectReason.unauthorized);
          final message = _phase == TvAssistPhase.expired
              ? (_message.isNotEmpty ? _message : '配对申请已过期，请重新扫码')
              : (_phase == TvAssistPhase.ended
                    ? (_message.isNotEmpty ? _message : '连接申请已被拒绝或已结束')
                    : '配对申请已失效，请重新扫码');
          body = <String, dynamic>{
            'protocolVersion': kTvAssistProtocolVersion,
            'ok': false,
            'reason': reason.wire,
            'state': _staleState().toPhoneJson(),
            'message': message,
          };
        }
      }
    } else {
      body = <String, dynamic>{
        'protocolVersion': kTvAssistProtocolVersion,
        'ok': true,
        'state': _publicState().toPhoneJson(),
      };
    }
    await _json(res, 200, body);
  }

  Future<void> _serveAsset(HttpResponse res, String name) async {
    const contentTypes = <String, String>{
      'index.html': 'text/html; charset=utf-8',
      'app.css': 'text/css; charset=utf-8',
      'styles.css': 'text/css; charset=utf-8',
      'app.js': 'text/javascript; charset=utf-8',
      'phone.js': 'text/javascript; charset=utf-8',
      'manifest.json': 'application/json; charset=utf-8',
      'icon.svg': 'image/svg+xml',
    };
    final contentType = contentTypes[name];
    if (contentType == null) {
      return _plainError(res, 404, 'notFound');
    }
    final reader = _assetReader;
    String content = '';
    if (reader != null) {
      try {
        content = reader(name).trim();
      } catch (_) {
        content = '';
      }
    }
    if (content.isEmpty) {
      if (name == 'index.html') {
        const fallback =
            '<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width,initial-scale=1">'
            '<title>MisaTV 手机协助</title></head><body>'
            '<h1>手机页面资源未注入</h1>'
            '<p>请在电视上使用遥控器操作，或由电视端重新打开手机协助。</p>'
            '</body></html>';
        return _bytes(
          res,
          503,
          utf8.encode(fallback),
          'text/html; charset=utf-8',
          html: true,
        );
      }
      return _plainError(res, 404, 'notFound');
    }
    return _bytes(
      res,
      200,
      utf8.encode(content),
      contentType,
      html: name == 'index.html',
    );
  }

  Future<Map<String, dynamic>?> _readJsonBody(
    HttpRequest request,
    HttpResponse res,
  ) async {
    final contentType = request.headers.contentType;
    if (contentType == null ||
        contentType.mimeType.toLowerCase() != 'application/json') {
      await _plainError(res, 415, 'unsupportedMediaType');
      return null;
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request) {
      builder.add(chunk);
      if (builder.length > limits.maxBodyBytes) {
        await _json(res, 413, <String, dynamic>{
          'protocolVersion': kTvAssistProtocolVersion,
          'requestId': '',
          'ok': false,
          'result': 'rejected',
          'reason': TvAssistRejectReason.invalidParams.wire,
          'retryable': false,
          'message': '请求内容过大',
        });
        return null;
      }
    }
    if (builder.isEmpty) {
      await _json(res, 400, <String, dynamic>{
        'protocolVersion': kTvAssistProtocolVersion,
        'requestId': '',
        'ok': false,
        'result': 'rejected',
        'reason': TvAssistRejectReason.invalidParams.wire,
        'retryable': false,
        'message': '请求内容为空',
      });
      return null;
    }
    try {
      final decoded = jsonDecode(utf8.decode(builder.takeBytes()));
      if (decoded is! Map) throw const FormatException('not map');
      return Map<String, dynamic>.from(decoded);
    } catch (_) {
      await _json(res, 400, <String, dynamic>{
        'protocolVersion': kTvAssistProtocolVersion,
        'requestId': '',
        'ok': false,
        'result': 'rejected',
        'reason': TvAssistRejectReason.invalidParams.wire,
        'retryable': false,
        'message': '请求格式无效',
      });
      return null;
    }
  }

  Future<void> _json(
    HttpResponse res,
    int status,
    Map<String, dynamic> body,
  ) async {
    final bytes = utf8.encode(jsonEncode(body));
    res.statusCode = status;
    res.headers.contentType = ContentType(
      'application',
      'json',
      charset: 'utf-8',
    );
    res.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    res.headers.set('X-Content-Type-Options', 'nosniff');
    res.headers.set('Referrer-Policy', 'no-referrer');
    res.contentLength = bytes.length;
    res.add(bytes);
    await res.close();
  }

  Future<void> _bytes(
    HttpResponse res,
    int status,
    List<int> bytes,
    String contentType, {
    bool html = false,
  }) async {
    res.statusCode = status;
    res.headers.set(HttpHeaders.contentTypeHeader, contentType);
    res.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    res.headers.set('X-Content-Type-Options', 'nosniff');
    res.headers.set('Referrer-Policy', 'no-referrer');
    res.headers.set('X-Frame-Options', 'DENY');
    if (html) {
      res.headers.set(
        'Content-Security-Policy',
        "default-src 'self'; style-src 'self' 'unsafe-inline'; "
            "script-src 'self' 'unsafe-inline'; img-src 'self' data:; "
            "connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; "
            "form-action 'none'",
      );
    }
    res.contentLength = bytes.length;
    res.add(bytes);
    await res.close();
  }

  Future<void> _plainError(
    HttpResponse res,
    int status,
    String code, {
    String? allow,
  }) async {
    final bytes = utf8.encode(code);
    res.statusCode = status;
    res.headers.set(HttpHeaders.contentTypeHeader, 'text/plain; charset=utf-8');
    res.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    res.headers.set('X-Content-Type-Options', 'nosniff');
    if (allow != null) res.headers.set(HttpHeaders.allowHeader, allow);
    res.contentLength = bytes.length;
    res.add(bytes);
    await res.close();
  }

  // ---------------------------------------------------------------------------
  // 来源、Host、限流与令牌
  // ---------------------------------------------------------------------------

  bool _isAllowedRemote(InternetAddress remote) {
    final bound = _boundAddress;
    if (bound != null && bound.isLoopback) return remote.isLoopback;
    return _isPrivateOrLoopback(remote);
  }

  bool _isPrivateOrLoopback(InternetAddress address) {
    if (address.isLoopback || address.isLinkLocal) return true;
    final raw = address.rawAddress;
    if (address.type == InternetAddressType.IPv4 && raw.length == 4) {
      final b0 = raw[0];
      final b1 = raw[1];
      if (b0 == 10) return true;
      if (b0 == 172 && b1 >= 16 && b1 <= 31) return true;
      if (b0 == 192 && b1 == 168) return true;
      if (b0 == 169 && b1 == 254) return true;
      return false;
    }
    if (address.type == InternetAddressType.IPv6 && raw.length == 16) {
      if ((raw[0] & 0xfe) == 0xfc) return true;
      if (raw[0] == 0xfe && (raw[1] & 0xc0) == 0x80) return true;
      var mapped = true;
      for (var i = 0; i < 10; i++) {
        if (raw[i] != 0) {
          mapped = false;
          break;
        }
      }
      if (mapped && raw[10] == 0xff && raw[11] == 0xff) {
        final b0 = raw[12];
        final b1 = raw[13];
        if (b0 == 10) return true;
        if (b0 == 172 && b1 >= 16 && b1 <= 31) return true;
        if (b0 == 192 && b1 == 168) return true;
        if (b0 == 169 && b1 == 254) return true;
        if (b0 == 127) return true;
      }
    }
    return false;
  }

  bool _isAllowedHost(HttpRequest request) {
    final raw = request.headers.value(HttpHeaders.hostHeader);
    if (raw == null || raw.trim().isEmpty) return false;
    final hostHeader = raw.trim().toLowerCase();
    String host;
    String? portPart;
    if (hostHeader.startsWith('[')) {
      final end = hostHeader.indexOf(']');
      if (end < 0) return false;
      host = hostHeader.substring(0, end + 1);
      final rest = hostHeader.substring(end + 1);
      if (rest.startsWith(':')) portPart = rest.substring(1);
    } else {
      final idx = hostHeader.lastIndexOf(':');
      if (idx >= 0) {
        host = hostHeader.substring(0, idx);
        portPart = hostHeader.substring(idx + 1);
      } else {
        host = hostHeader;
      }
    }
    if (portPart != null && portPart.isNotEmpty) {
      final port = int.tryParse(portPart);
      if (port == null || port != _port) return false;
    }
    final candidates = <String>{
      host,
      if (host.startsWith('[') && host.endsWith(']'))
        host.substring(1, host.length - 1),
    };
    return candidates.any(_allowedHosts.contains);
  }

  bool _originAllowed(HttpRequest request) {
    final origin = request.headers.value('origin');
    if (origin == null || origin.trim().isEmpty) return true;
    final uri = Uri.tryParse(origin.trim());
    if (uri == null || uri.scheme != 'http' || uri.host.isEmpty) return false;
    if (uri.hasPort && uri.port != _port) return false;
    if (!uri.hasPort && _port != 80) return false;
    final host = uri.host.toLowerCase();
    return _allowedHosts.contains(host) || _allowedHosts.contains('[$host]');
  }

  bool _recordIpRequest(String key) {
    final now = _now();
    final list = _ipRequests.putIfAbsent(key, () => <DateTime>[]);
    list.removeWhere((t) => now.difference(t) > const Duration(seconds: 10));
    if (list.length >= limits.ipRequestsPerTenSeconds) return false;
    list.add(now);
    return true;
  }

  String _sessionTokenOf(HttpRequest request) {
    final direct = (request.headers.value('x-misa-session') ?? '').trim();
    if (direct.isNotEmpty) return direct;
    final auth = (request.headers.value(HttpHeaders.authorizationHeader) ?? '')
        .trim();
    if (auth.toLowerCase().startsWith('bearer ')) {
      return auth.substring(7).trim();
    }
    return '';
  }

  _Session? _sessionByToken(String token) {
    final s = _session;
    if (s == null) return null;
    if (!_constantTimeEquals(token, s.token)) return null;
    return s;
  }

  bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  String _sanitizeLabel(String raw, {required String fallback}) {
    final cleaned = raw
        .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return fallback;
    return cleaned.length > 40 ? cleaned.substring(0, 40) : cleaned;
  }

  String _maskAddress(InternetAddress address) {
    final raw = address.rawAddress;
    if (address.type == InternetAddressType.IPv4 && raw.length == 4) {
      return '${raw[0]}.${raw[1]}.${raw[2]}.*';
    }
    final text = address.address;
    if (text.contains(':')) {
      final parts = text.split(':').where((p) => p.isNotEmpty).toList();
      if (parts.length >= 2) return '${parts[0]}:${parts[1]}:*';
    }
    return '局域网设备';
  }

  Future<String> _resolveHost(
    InternetAddress bindAddress,
    String? hostAddress,
  ) async {
    final explicit = (hostAddress ?? '').trim();
    if (explicit.isNotEmpty) return explicit;
    if (bindAddress.isLoopback) return '127.0.0.1';
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final candidates = <(String, String)>[];
      for (final item in interfaces) {
        if (RegExp(
          r'vEthernet|VMware|VirtualBox|Hyper-V|WSL|Docker|Tailscale|ZeroTier',
          caseSensitive: false,
        ).hasMatch(item.name)) {
          continue;
        }
        for (final address in item.addresses) {
          if (address.isLoopback) continue;
          if (!_isPrivateOrLoopback(address)) continue;
          candidates.add((item.name, address.address));
        }
      }
      int score(String ip) {
        if (ip.startsWith('192.168.')) return 0;
        if (ip.startsWith('10.')) return 1;
        if (RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(ip)) return 2;
        return 3;
      }

      candidates.sort((a, b) {
        final byScore = score(a.$2).compareTo(score(b.$2));
        if (byScore != 0) return byScore;
        return a.$2.compareTo(b.$2);
      });
      if (candidates.isNotEmpty) return candidates.first.$2;
    } catch (_) {}
    return '127.0.0.1';
  }

  Future<Set<String>> _resolveAllowedHosts(String host) async {
    final hosts = <String>{'127.0.0.1', 'localhost', '::1', host.toLowerCase()};
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.any,
        includeLoopback: true,
      );
      for (final item in interfaces) {
        for (final address in item.addresses) {
          hosts.add(address.address.toLowerCase());
        }
      }
    } catch (_) {}
    return hosts;
  }

  String _randomToken(int bytes) {
    final data = List<int>.generate(bytes, (_) => _random.nextInt(256));
    return base64Url.encode(data).replaceAll('=', '');
  }

  String _randomHex(int bytes) {
    final buffer = StringBuffer();
    for (var i = 0; i < bytes; i++) {
      buffer.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  String _randomDigits(int length) {
    final buffer = StringBuffer();
    for (var i = 0; i < length; i++) {
      buffer.write(_random.nextInt(10));
    }
    return buffer.toString();
  }

  void _event(Map<String, dynamic> event) {
    metrics.addEvent(<String, dynamic>{
      'atMs': _now().millisecondsSinceEpoch,
      ...event,
    });
  }
}

class _PendingRequest {
  _PendingRequest({
    required this.requestId,
    required this.pendingToken,
    required this.phoneLabel,
    required this.verifyCode,
    required this.addressHint,
    required this.requestedAt,
    required this.expiresAt,
    required this.switchRequest,
  });

  final String requestId;
  final String pendingToken;
  final String phoneLabel;
  final String verifyCode;
  final String addressHint;
  final DateTime requestedAt;
  final DateTime expiresAt;
  final bool switchRequest;
  bool approved = false;
  String sessionToken = '';
  DateTime? approvedAt;
}

class _Session {
  _Session({
    required this.sessionId,
    required this.memberId,
    required this.phoneLabel,
    required this.token,
    required this.createdAt,
    required this.lastActivityAt,
    required this.maxExpiresAt,
  });

  final String sessionId;
  final String memberId;
  final String phoneLabel;
  final String token;
  final DateTime createdAt;
  DateTime lastActivityAt;
  final DateTime maxExpiresAt;
}

class _DedupeEntry {
  _DedupeEntry({
    required this.fingerprint,
    required this.future,
    required this.generation,
  });

  final String fingerprint;
  final Future<TvAssistResponse> future;
  final int generation;
}

class _HoldState {
  _HoldState({
    required this.count,
    required this.lastAt,
    required this.direction,
  });

  int count;
  DateTime lastAt;
  final String direction;
}
