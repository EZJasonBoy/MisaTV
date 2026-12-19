// MISA-06-01 手机协助电视：B 服务层共享的统计与审计类型。
//
// 只记录脱敏后的计数与动作名，不保存配对 secret、短码、会话令牌、
// 订阅原文、私人地址或完整 IP。

/// 服务运行统计（供证据与脱敏审计）。
class TvAssistServiceMetrics {
  int httpRequests = 0;
  int httpRejected = 0;

  int pairAttempts = 0;
  int pairAccepted = 0;
  int pairRejected = 0;
  int pairWrongCode = 0;
  int pairRateLimited = 0;
  int switchRequests = 0;

  int approvals = 0;
  int rejections = 0;
  int revokes = 0;
  int expiries = 0;
  int memberChanges = 0;
  int permissionRevokes = 0;
  int contextInvalidations = 0;

  int actionsReceived = 0;
  int actionsExecuted = 0;
  int actionsAccepted = 0;
  int actionsRejected = 0;
  int actionsDeduplicated = 0;
  int actionsBusy = 0;
  int actionsUnauthorized = 0;
  int actionsInvalid = 0;
  int actionsUnknown = 0;
  int actionsTargetUnavailable = 0;
  int actionsLocalConfirmBlocked = 0;
  int actionsRepeatLimited = 0;
  int actionsSessionLostAfterAwait = 0;

  final List<Map<String, dynamic>> events = <Map<String, dynamic>>[];

  void addEvent(Map<String, dynamic> event) {
    if (events.length >= 200) events.removeAt(0);
    events.add(event);
  }

  Map<String, dynamic> toJson() => {
    'httpRequests': httpRequests,
    'httpRejected': httpRejected,
    'pairAttempts': pairAttempts,
    'pairAccepted': pairAccepted,
    'pairRejected': pairRejected,
    'pairWrongCode': pairWrongCode,
    'pairRateLimited': pairRateLimited,
    'switchRequests': switchRequests,
    'approvals': approvals,
    'rejections': rejections,
    'revokes': revokes,
    'expiries': expiries,
    'memberChanges': memberChanges,
    'permissionRevokes': permissionRevokes,
    'contextInvalidations': contextInvalidations,
    'actionsReceived': actionsReceived,
    'actionsExecuted': actionsExecuted,
    'actionsAccepted': actionsAccepted,
    'actionsRejected': actionsRejected,
    'actionsDeduplicated': actionsDeduplicated,
    'actionsBusy': actionsBusy,
    'actionsUnauthorized': actionsUnauthorized,
    'actionsInvalid': actionsInvalid,
    'actionsUnknown': actionsUnknown,
    'actionsTargetUnavailable': actionsTargetUnavailable,
    'actionsLocalConfirmBlocked': actionsLocalConfirmBlocked,
    'actionsRepeatLimited': actionsRepeatLimited,
    'actionsSessionLostAfterAwait': actionsSessionLostAfterAwait,
    'events': List<Map<String, dynamic>>.from(events),
  };
}

/// 默认限制（可由构造参数覆盖，便于测试与后续调整）。
class TvAssistLimits {
  const TvAssistLimits({
    this.maxPairAttempts = 5,
    this.maxPendingRequests = 1,
    this.maxActionsPerSecond = 20,
    this.maxQueueDepth = 8,
    this.maxDirectionRepeats = 15,
    this.minDirectionRepeatInterval = const Duration(milliseconds: 45),
    this.maxActionTimeout = const Duration(seconds: 8),
    this.maxBodyBytes = 16 * 1024,
    this.maxDedupeEntries = 200,
    this.approvedTokenGrace = const Duration(seconds: 30),
    this.ipRequestsPerTenSeconds = 60,
    this.ipFailedPairAttempts = 10,
    this.maxHoldAge = const Duration(seconds: 6),
  });

  final int maxPairAttempts;
  final int maxPendingRequests;
  final int maxActionsPerSecond;
  final int maxQueueDepth;
  final int maxDirectionRepeats;
  final Duration minDirectionRepeatInterval;
  final Duration maxActionTimeout;
  final int maxBodyBytes;
  final int maxDedupeEntries;
  final Duration approvedTokenGrace;
  final int ipRequestsPerTenSeconds;
  final int ipFailedPairAttempts;
  final Duration maxHoldAge;
}
