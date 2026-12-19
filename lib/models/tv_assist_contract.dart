// MISA-06-01 手机协助电视：共享协议类型（A 独占维护）。
//
// 本文件是 B（本机配对服务）与 C（手机网页 / 电视面板）共同的只读接口副本。
// B、C 复制到各自 work 后引用，不把本文件纳入自己的交付；A 只在主工程维护。
// 约束：不含任何凭据、地址或用户数据；二维码 secret、订阅原文与观看历史
// 只存在于内存/请求体，不写入日志、证据或本类型的 JSON 摘要。
library;

/// 协议版本；请求与响应都必须携带，版本不一致直接拒绝。
const String kTvAssistProtocolVersion = '1';

/// 配对入口有效期（扫码/手输后等待电视确认）。
const Duration kTvAssistScanTtl = Duration(minutes: 2);

/// 已连接后空闲失效时间。
const Duration kTvAssistIdleTtl = Duration(minutes: 10);

/// 单次连接最长寿命。
const Duration kTvAssistSessionTtl = Duration(minutes: 30);

/// 搜索词最大长度。
const int kTvAssistMaxSearchLength = 80;

/// 订阅候选地址最大长度。
const int kTvAssistMaxImportUrlLength = 2048;

/// 会话阶段。手机只允许在 [connected] 且 [TvAssistSessionState.canControl]
/// 为真时执行遥控动作；[waitingConfirm] 阶段只能查看状态。
enum TvAssistPhase {
  off('off'),
  waitingScan('waitingScan'),
  waitingConfirm('waitingConfirm'),
  connected('connected'),
  ended('ended'),
  expired('expired');

  const TvAssistPhase(this.wire);
  final String wire;

  static TvAssistPhase fromWire(Object? raw) {
    final value = (raw ?? '').toString();
    for (final phase in values) {
      if (phase.wire == value) return phase;
    }
    return TvAssistPhase.off;
  }
}

/// 手机可提交的动作；未知动作不执行。
enum TvAssistAction {
  submitImport('submitImport'),
  search('search'),
  direction('direction'),
  confirm('confirm'),
  back('back'),
  pause('pause'),
  resume('resume'),
  volumeUp('volumeUp'),
  volumeDown('volumeDown'),
  previousEpisode('previousEpisode'),
  nextEpisode('nextEpisode');

  const TvAssistAction(this.wire);
  final String wire;

  static TvAssistAction? tryFromWire(Object? raw) {
    final value = (raw ?? '').toString();
    for (final action in values) {
      if (action.wire == value) return action;
    }
    return null;
  }
}

/// 方向键参数。
enum TvAssistDirection {
  up('up'),
  down('down'),
  left('left'),
  right('right');

  const TvAssistDirection(this.wire);
  final String wire;

  static TvAssistDirection? tryFromWire(Object? raw) {
    final value = (raw ?? '').toString();
    for (final direction in values) {
      if (direction.wire == value) return direction;
    }
    return null;
  }
}

/// 拒绝原因；[none] 只用于成功响应。
enum TvAssistRejectReason {
  none('none'),
  unknownAction('unknownAction'),
  invalidParams('invalidParams'),
  noSession('noSession'),
  expired('expired'),
  unauthorized('unauthorized'),
  waitingConfirm('waitingConfirm'),
  busy('busy'),
  unsupported('unsupported'),
  targetUnavailable('targetUnavailable'),
  internal('internal');

  const TvAssistRejectReason(this.wire);
  final String wire;

  static TvAssistRejectReason fromWire(Object? raw) {
    final value = (raw ?? '').toString();
    for (final reason in values) {
      if (reason.wire == value) return reason;
    }
    return TvAssistRejectReason.internal;
  }
}

/// 电视展示的会话状态快照。手机只收到有限字段，不含订阅原文、历史或路径。
class TvAssistSessionState {
  const TvAssistSessionState({
    required this.phase,
    this.sessionId = '',
    this.memberId = '',
    this.tvName = '',
    this.phoneLabel = '',
    this.shortCode = '',
    this.pairingUrl = '',
    this.createdAtMs = 0,
    this.expiresAtMs = 0,
    this.remainingMs = 0,
    this.canControl = false,
    this.awaitingConfirm = false,
    this.message = '',
  });

  final TvAssistPhase phase;
  final String sessionId;
  final String memberId;
  final String tvName;

  /// 手机型号/浏览器摘要（脱敏，不含 UA 全文）。
  final String phoneLabel;

  /// 手输短码；二维码不可扫时使用。
  final String shortCode;

  /// 电视在本机局域网上的配对地址；手机页面只读展示，不写日志。
  final String pairingUrl;
  final int createdAtMs;
  final int expiresAtMs;
  final int remainingMs;
  final bool canControl;
  final bool awaitingConfirm;
  final String message;

  bool get isActive =>
      phase == TvAssistPhase.waitingScan ||
      phase == TvAssistPhase.waitingConfirm ||
      phase == TvAssistPhase.connected;

  /// 给手机页面的有限状态；不包含二维码 secret、订阅原文或本地路径。
  Map<String, dynamic> toPhoneJson() => {
    'protocolVersion': kTvAssistProtocolVersion,
    'phase': phase.wire,
    'sessionId': sessionId,
    'tvName': tvName,
    'phoneLabel': phoneLabel,
    'remainingMs': remainingMs,
    'canControl': canControl,
    'awaitingConfirm': awaitingConfirm,
    if (message.isNotEmpty) 'message': message,
  };

  /// 给电视面板的状态；二维码 secret 另行通过 [TvAssistPairingInfo] 传递。
  Map<String, dynamic> toTvJson() => {
    ...toPhoneJson(),
    'memberId': memberId,
    'shortCode': shortCode,
    'pairingUrl': pairingUrl,
    'createdAtMs': createdAtMs,
    'expiresAtMs': expiresAtMs,
  };

  static TvAssistSessionState fromJson(Object? raw) {
    if (raw is! Map) {
      return const TvAssistSessionState(phase: TvAssistPhase.off);
    }
    final map = Map<String, dynamic>.from(raw);
    return TvAssistSessionState(
      phase: TvAssistPhase.fromWire(map['phase']),
      sessionId: (map['sessionId'] ?? '').toString(),
      memberId: (map['memberId'] ?? '').toString(),
      tvName: (map['tvName'] ?? '').toString(),
      phoneLabel: (map['phoneLabel'] ?? '').toString(),
      shortCode: (map['shortCode'] ?? '').toString(),
      pairingUrl: (map['pairingUrl'] ?? '').toString(),
      createdAtMs: (map['createdAtMs'] as num?)?.toInt() ?? 0,
      expiresAtMs: (map['expiresAtMs'] as num?)?.toInt() ?? 0,
      remainingMs: (map['remainingMs'] as num?)?.toInt() ?? 0,
      canControl: map['canControl'] == true,
      awaitingConfirm: map['awaitingConfirm'] == true,
      message: (map['message'] ?? '').toString(),
    );
  }
}

/// 二维码/手输凭据。secret 只用于本次配对，不得写日志或证据。
class TvAssistPairingInfo {
  const TvAssistPairingInfo({
    required this.sessionId,
    required this.secret,
    required this.pairingUrl,
    required this.shortCode,
    required this.expiresAtMs,
    this.tvName = '',
  });

  final String sessionId;
  final String secret;
  final String pairingUrl;
  final String shortCode;
  final int expiresAtMs;
  final String tvName;

  /// 二维码内容：只含一次性 secret 与连接地址，不含订阅、账号或成员信息。
  String toQrPayload() => 'misatv://assist?session=$sessionId&secret=$secret';

  Map<String, dynamic> toTvJson() => {
    'protocolVersion': kTvAssistProtocolVersion,
    'sessionId': sessionId,
    'pairingUrl': pairingUrl,
    'shortCode': shortCode,
    'expiresAtMs': expiresAtMs,
    'tvName': tvName,
  };

  static TvAssistPairingInfo? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final sessionId = (map['sessionId'] ?? '').toString().trim();
    final secret = (map['secret'] ?? '').toString().trim();
    final pairingUrl = (map['pairingUrl'] ?? '').toString().trim();
    if (sessionId.isEmpty || secret.isEmpty || pairingUrl.isEmpty) return null;
    return TvAssistPairingInfo(
      sessionId: sessionId,
      secret: secret,
      pairingUrl: pairingUrl,
      shortCode: (map['shortCode'] ?? '').toString(),
      expiresAtMs: (map['expiresAtMs'] as num?)?.toInt() ?? 0,
      tvName: (map['tvName'] ?? '').toString(),
    );
  }
}

/// 手机提交的一次请求。请求 ID 由手机生成，重复 ID 必须返回原结果。
class TvAssistRequest {
  const TvAssistRequest({
    required this.requestId,
    required this.action,
    this.protocolVersion = kTvAssistProtocolVersion,
    this.sessionId = '',
    this.params = const <String, dynamic>{},
    this.clientTimeMs = 0,
  });

  final String protocolVersion;
  final String requestId;
  final String sessionId;
  final TvAssistAction action;
  final Map<String, dynamic> params;
  final int clientTimeMs;

  /// 解析手机 POST 的 JSON；未知动作返回 null，由服务端回 [unknownAction]。
  static TvAssistRequest? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final id = (map['requestId'] ?? '').toString().trim();
    final action = TvAssistAction.tryFromWire(map['action']);
    if (id.isEmpty || action == null) return null;
    final rawParams = map['params'];
    return TvAssistRequest(
      protocolVersion: (map['protocolVersion'] ?? '').toString(),
      requestId: id,
      sessionId: (map['sessionId'] ?? '').toString(),
      action: action,
      params: rawParams is Map
          ? Map<String, dynamic>.from(rawParams)
          : const <String, dynamic>{},
      clientTimeMs: (map['clientTimeMs'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
    'protocolVersion': protocolVersion,
    'requestId': requestId,
    'sessionId': sessionId,
    'action': action.wire,
    'params': params,
    'clientTimeMs': clientTimeMs,
  };

  /// 动作参数校验；返回 null 表示合法，否则为拒绝原因。
  TvAssistRejectReason validateParams() {
    switch (action) {
      case TvAssistAction.search:
        final query = (params['query'] ?? '').toString().trim();
        if (query.isEmpty || query.length > kTvAssistMaxSearchLength) {
          return TvAssistRejectReason.invalidParams;
        }
        break;
      case TvAssistAction.direction:
        if (TvAssistDirection.tryFromWire(params['direction']) == null) {
          return TvAssistRejectReason.invalidParams;
        }
        break;
      case TvAssistAction.submitImport:
        final url = (params['url'] ?? '').toString().trim();
        if (url.isEmpty || url.length > kTvAssistMaxImportUrlLength) {
          return TvAssistRejectReason.invalidParams;
        }
        break;
      case TvAssistAction.confirm:
      case TvAssistAction.back:
      case TvAssistAction.pause:
      case TvAssistAction.resume:
      case TvAssistAction.volumeUp:
      case TvAssistAction.volumeDown:
      case TvAssistAction.previousEpisode:
      case TvAssistAction.nextEpisode:
        break;
    }
    return TvAssistRejectReason.none;
  }
}

/// 服务端统一响应。手机只按 requestId 对应结果，不缓存未执行按键。
class TvAssistResponse {
  const TvAssistResponse({
    required this.requestId,
    required this.ok,
    required this.result,
    this.protocolVersion = kTvAssistProtocolVersion,
    this.reason = TvAssistRejectReason.none,
    this.retryable = false,
    this.message = '',
    this.state,
    this.payload = const <String, dynamic>{},
  });

  factory TvAssistResponse.accepted({
    required String requestId,
    String result = 'accepted',
    bool retryable = false,
    String message = '',
    TvAssistSessionState? state,
    Map<String, dynamic> payload = const <String, dynamic>{},
  }) => TvAssistResponse(
    requestId: requestId,
    ok: true,
    result: result,
    retryable: retryable,
    message: message,
    state: state,
    payload: payload,
  );

  factory TvAssistResponse.rejected({
    required String requestId,
    required TvAssistRejectReason reason,
    bool retryable = false,
    String message = '',
    TvAssistSessionState? state,
  }) => TvAssistResponse(
    requestId: requestId,
    ok: false,
    result: 'rejected',
    reason: reason,
    retryable: retryable,
    message: message,
    state: state,
  );

  final String protocolVersion;
  final String requestId;

  /// `accepted` / `executed` / `rejected`。
  final bool ok;
  final String result;
  final TvAssistRejectReason reason;
  final bool retryable;
  final String message;
  final TvAssistSessionState? state;
  final Map<String, dynamic> payload;

  Map<String, dynamic> toJson() => {
    'protocolVersion': protocolVersion,
    'requestId': requestId,
    'ok': ok,
    'result': result,
    'reason': reason.wire,
    'retryable': retryable,
    if (message.isNotEmpty) 'message': message,
    if (state != null) 'state': state!.toPhoneJson(),
    if (payload.isNotEmpty) 'payload': payload,
  };
}

/// 电视收到的手机申请（尚未批准）。
class TvAssistPairRequest {
  const TvAssistPairRequest({
    required this.requestId,
    required this.sessionId,
    required this.phoneLabel,
    required this.requestedAtMs,
    this.addressHint = '',
    this.protocolVersion = kTvAssistProtocolVersion,
  });

  final String protocolVersion;
  final String requestId;
  final String sessionId;
  final String phoneLabel;

  /// 脱敏来源（如 `192.168.1.*`），不保存完整地址。
  final String addressHint;
  final int requestedAtMs;

  Map<String, dynamic> toTvJson() => {
    'protocolVersion': protocolVersion,
    'requestId': requestId,
    'sessionId': sessionId,
    'phoneLabel': phoneLabel,
    'addressHint': addressHint,
    'requestedAtMs': requestedAtMs,
  };
}

/// 手机提交的订阅候选；原文只在本机内存与预览中使用。
class TvAssistImportCandidate {
  const TvAssistImportCandidate({
    required this.url,
    this.note = '',
    this.requestId = '',
  });

  final String url;
  final String note;
  final String requestId;

  /// 电视上展示的脱敏来源：只保留协议与主机。
  String get displaySource {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.host.isEmpty) return '未识别的订阅地址';
    return '${uri.scheme}://${uri.host}';
  }

  static TvAssistImportCandidate? tryFromParams(Map<String, dynamic> params) {
    final url = (params['url'] ?? '').toString().trim();
    if (url.isEmpty || url.length > kTvAssistMaxImportUrlLength) return null;
    return TvAssistImportCandidate(
      url: url,
      note: (params['note'] ?? '').toString(),
      requestId: (params['requestId'] ?? '').toString(),
    );
  }
}

/// A 向当前电视页面分发的动作；由宿主校验页面状态后执行。
class TvAssistActionCommand {
  const TvAssistActionCommand({
    required this.requestId,
    required this.action,
    this.params = const <String, dynamic>{},
  });

  final String requestId;
  final TvAssistAction action;
  final Map<String, dynamic> params;

  String? get query => (params['query'] ?? '').toString().trim();

  TvAssistDirection? get direction =>
      TvAssistDirection.tryFromWire(params['direction']);
}

/// A 返回给 B 的动作执行结果；`executed=false` 时理由必须可展示。
class TvAssistActionOutcome {
  const TvAssistActionOutcome({
    required this.executed,
    this.retryable = false,
    this.message = '',
    this.reason = TvAssistRejectReason.none,
  });

  factory TvAssistActionOutcome.done({String message = ''}) =>
      TvAssistActionOutcome(executed: true, message: message);

  factory TvAssistActionOutcome.reject({
    required TvAssistRejectReason reason,
    String message = '',
    bool retryable = false,
  }) => TvAssistActionOutcome(
    executed: false,
    reason: reason,
    retryable: retryable,
    message: message,
  );

  final bool executed;
  final bool retryable;
  final String message;
  final TvAssistRejectReason reason;
}
