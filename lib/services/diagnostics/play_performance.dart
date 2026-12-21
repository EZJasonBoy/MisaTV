import 'dart:math' as math;

/// 一段播放中的观测值。Flutter 的界面帧不等于视频内核呈现的帧。
class PlayPerformanceSample {
  PlayPerformanceSample._(this._startMs);

  final int _startMs;
  int _endMs = 0;
  int _callbacks = 0;
  int _maxCallbackGapMs = 0;
  int _maxUnchangedMs = 0;
  int _maxBufferingMs = 0;
  int _flutterFrames = 0;
  int _slowBuilds = 0;
  int _slowRasters = 0;
  int _maxBuildUs = 0;
  int _maxRasterUs = 0;

  bool get _empty =>
      _callbacks == 0 &&
      _flutterFrames == 0 &&
      _maxCallbackGapMs == 0 &&
      _maxBufferingMs == 0;

  // 仅用于触发日志，不作为播放失败、线路降权或自动切换的依据。
  bool get notable =>
      _maxCallbackGapMs >= 500 ||
      _maxUnchangedMs >= 800 ||
      _maxBufferingMs >= 500 ||
      _slowBuilds >= 3 ||
      _slowRasters >= 3 ||
      _maxBuildUs >= 50000 ||
      _maxRasterUs >= 50000;

  Map<String, int> toJson() => {
    'fromMs': _startMs,
    'toMs': _endMs,
    'playerCallbacks': _callbacks,
    'maxCallbackGapMs': _maxCallbackGapMs,
    'maxUnchangedPositionMs': _maxUnchangedMs,
    'maxBufferingMs': _maxBufferingMs,
    'flutterFrames': _flutterFrames,
    'flutterSlowBuilds': _slowBuilds,
    'flutterSlowRasters': _slowRasters,
    'maxBuildUs': _maxBuildUs,
    'maxRasterUs': _maxRasterUs,
  };
}

/// 每次打开独立计时。只维护当前窗口的计数和峰值，不保存逐帧记录。
class PlayPerformance {
  PlayPerformanceSample _window = PlayPerformanceSample._(0);
  int? _lastCallbackMs;
  int? _lastPositionMs;
  int? _lastChangeMs;
  int? _bufferingSinceMs;
  int? _lastAlertMs;
  int _ignoreUntilMs = 0;

  bool get trackingFrames => _lastCallbackMs != null;

  void interrupt({int ignoreUntilMs = 0}) {
    _lastCallbackMs = null;
    _lastPositionMs = null;
    _lastChangeMs = null;
    _bufferingSinceMs = null;
    _ignoreUntilMs = math.max(_ignoreUntilMs, ignoreUntilMs);
  }

  void update(int nowMs, {required int positionMs, required bool buffering}) {
    if (nowMs < _ignoreUntilMs) return;
    _window._callbacks++;
    if (_bufferingSinceMs != null) {
      _observeWait(nowMs);
      if (!buffering) _bufferingSinceMs = null;
    }
    if (buffering) {
      _lastCallbackMs = _lastPositionMs = _lastChangeMs = null;
      _bufferingSinceMs ??= nowMs;
      return;
    }
    // 不把没有收到播放器回调的时间推断成视频时间轴停滞。
    _observeWait(nowMs);
    final gap = nowMs - (_lastCallbackMs ?? nowMs);
    if (gap >= 500 || positionMs != _lastPositionMs) {
      _lastChangeMs = nowMs;
    } else {
      _window._maxUnchangedMs = math.max(
        _window._maxUnchangedMs,
        nowMs - (_lastChangeMs ?? nowMs),
      );
    }
    _lastCallbackMs = nowMs;
    _lastPositionMs = positionMs;
  }

  void _observeWait(int nowMs) {
    final buffering = _bufferingSinceMs;
    final callback = _lastCallbackMs;
    if (buffering != null) {
      _window._maxBufferingMs = math.max(
        _window._maxBufferingMs,
        nowMs - buffering,
      );
    } else if (callback != null) {
      _window._maxCallbackGapMs = math.max(
        _window._maxCallbackGapMs,
        nowMs - callback,
      );
    }
  }

  void frame({
    required int buildUs,
    required int rasterUs,
    required double refreshHz,
  }) {
    if (!trackingFrames || !refreshHz.isFinite || refreshHz <= 0) return;
    final budgetUs = 1000000 / refreshHz;
    _window._flutterFrames++;
    if (buildUs > budgetUs) _window._slowBuilds++;
    if (rasterUs > budgetUs) _window._slowRasters++;
    _window._maxBuildUs = math.max(_window._maxBuildUs, buildUs);
    _window._maxRasterUs = math.max(_window._maxRasterUs, rasterUs);
  }

  /// 正常每 30 秒汇总，异常提前输出且间隔至少 10 秒。退出或手动查看时结算。
  PlayPerformanceSample? take(int nowMs, {bool force = false}) {
    _observeWait(nowMs);
    if (_window._empty) return null;
    final alert =
        _window.notable &&
        (_lastAlertMs == null || nowMs - _lastAlertMs! >= 10000);
    if (!force && !alert && nowMs - _window._startMs < 30000) return null;
    final result = _window.._endMs = nowMs;
    if (result.notable) _lastAlertMs = nowMs;
    _window = PlayPerformanceSample._(nowMs);
    return result;
  }
}
