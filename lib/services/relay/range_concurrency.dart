import 'dart:async';
import 'dart:io';
import 'dart:math';

// 只保留最终服务器的 origin，不保存路径、签名、Cookie 或请求头。
typedef RangeRoute = ({
  String origin,
  int? network,
  String? peer,
  String owner,
  String provider,
  bool guest,
});

class _RangeHint {
  _RangeHint(this.ttlUs, this.lastUs);
  final int ttlUs;
  int lastUs;
  int? stable;
  int ceiling = 6;
  int coolUntil = 0;
}

class RangeHistory {
  RangeHistory({int Function()? nowMicros}) : _now = nowMicros ?? _elapsed;
  static final _clock = Stopwatch()..start();
  static int _elapsed() => _clock.elapsedMicroseconds;
  final int Function() _now;

  // 与首段 64 KiB 探测同时读取本地网卡，不向服务器额外测速。
  static Future<int?> network() async {
    try {
      final interfaces = await NetworkInterface.list().timeout(
        const Duration(milliseconds: 100),
      );
      final ids = [
        for (final i in interfaces)
          for (final a in i.addresses) Object.hash(i.name, a.address),
      ]..sort();
      return Object.hashAll(ids);
    } catch (_) {
      return null;
    }
  }

  static const lifetime = Duration(minutes: 30);
  final _hints = <RangeRoute, _RangeHint>{};
  _RangeHint _lookup(RangeRoute route) {
    final now = _now();
    _hints.removeWhere((_, h) => now - h.lastUs >= h.ttlUs);
    final old = _hints.remove(route);
    if (_hints.length >= 64) _hints.remove(_hints.keys.first);
    // 无法枚举网卡时按对端地址隔离，缩短有效期。
    return _hints[route] =
        old ??
        _RangeHint(
          (route.network == null ? const Duration(minutes: 5) : lifetime)
              .inMicroseconds,
          now,
        );
  }

  void clear([String? provider]) {
    _hints.removeWhere(
      (k, _) => provider == null || provider.isEmpty || k.provider == provider,
    );
  }
}

/// 每次点播独立调度。仅对完整回源分块测速，不计探测段和缓存命中。
class RangeConcurrency {
  RangeConcurrency(this._history, this.ahead);
  static const blockBytes = 1024 * 1024;
  static const probeBytes = 64 * 1024;
  final RangeHistory _history;
  final double? Function() ahead;

  final _closed = Completer<void>();
  Completer<void>? _changed;
  int? remembered;
  String adjustment = '初始预读';
  int get width => _width;
  int _width = 2, _ceiling = 6, _busy = 0, _pauseUntil = 0;
  int _from = -1, _bytes = 0, _holdUntil = 0;
  double? _before, _lastAhead;
  int _lastCompletion = -1;

  bool _startup = true, _blocked = false;
  static int _lower(int n) => n == 6 ? 4 : n - 1;

  _RangeHint? _hint;
  int _pressure = 0;
  void attach(RangeRoute route) {
    final h = _history._lookup(route);
    _hint = h;
    _ceiling = h.ceiling;
    final stable = h.stable;
    if (stable == null) return;
    _startup = false;
    remembered = min(stable, _ceiling);
    _set(remembered!, '沿用上集并发');
  }

  void _remember(int n) {
    final hint = _hint;
    if (hint != null && !_closed.isCompleted) {
      hint.lastUs = _history._now();
      hint.stable = min(n, hint.ceiling);
    }
  }

  void close() {
    if (!_closed.isCompleted) _closed.complete();
  }

  // 收到 429 后旧请求可能仍在排队。所有回源和重试都要重新检查并发上限。
  Future<bool> acquire() async {
    while (!_closed.isCompleted && !_blocked) {
      final left = _pauseUntil - _history._now();
      if (left > 0) {
        await Future.any([
          _closed.future,
          Future<void>.delayed(Duration(microseconds: left)),
        ]);
      } else if (_busy >= width) {
        final changed = _changed ??= Completer<void>();
        await Future.any([_closed.future, changed.future]);
      } else {
        _busy++;
        final now = _history._now();
        if (_busy == 1 &&
            _lastCompletion >= 0 &&
            now - _lastCompletion > 500000) {
          // 拖动或背压导致的空闲不计入测速，放弃尚未确认的试升档。
          _from = -1;
          _bytes = 0;
          if (_before != null) _set(_lower(width), '暂停后恢复已验证并发');
          _before = _lastAhead = null;
          _pressure = 0;
        }
        if (_from < 0) _from = now;
        return true;
      }
    }
    return false;
  }

  void release() {
    _busy--;
    _changed?.complete();
    _changed = null;
  }

  void _set(int n, String reason) {
    adjustment = reason;
    _from = -1;
    _bytes = 0;
    _pressure = 0;
    _width = n;
  }

  void limited(String? header) {
    final now = _history._now();
    var delay = const Duration(seconds: 1);
    if (header != null) {
      final seconds = int.tryParse(header);
      if (seconds != null && seconds >= 0) {
        delay = Duration(seconds: min(seconds, 9));
      } else {
        try {
          delay = HttpDate.parse(header).difference(DateTime.now().toUtc());
        } catch (_) {}
      }
    }
    // 上游要求等待过久时停止本次重试，避免提前重试或让播放器无限等待。
    if (delay > const Duration(seconds: 8)) _blocked = true;
    if (now >= _pauseUntil) {
      _startup = false;
      _before = null;
      _ceiling = max(1, _lower(width));
      final hint = _hint;
      if (hint != null && !_closed.isCompleted) {
        hint.ceiling = min(hint.ceiling, _ceiling);
        _ceiling = hint.ceiling;
        _remember(_ceiling);
      }
      _set(_ceiling, 'HTTP 429 限流退避');
    }
    _pauseUntil = max(_pauseUntil, now + max(250000, delay.inMicroseconds));
  }

  void received(int bytes) {
    final now = _history._now();
    if (_closed.isCompleted || _from < 0 || now < _pauseUntil || _blocked) {
      return;
    }
    _lastCompletion = now;
    if (_startup) {
      // 初始两路，首个非探测块完成后恢复三路，第一批不作为测速基准。
      _startup = false;
      _set(3, '常规预读');
      return;
    }
    _bytes += bytes;
    final elapsed = now - _from;
    // 上一集缓冲充足时主动降到两路，新一集允许提前检查。限流上限始终优先。
    final softPair = width == 2 && _ceiling >= 3 && _holdUntil == 0;
    final minSample = softPair
        ? 2 * blockBytes - probeBytes
        : 2 * width * blockBytes;
    if (_bytes < minSample || elapsed < 300000) {
      return;
    }
    final speed = _bytes / elapsed;
    _bytes = 0;
    _from = now;
    final buffer = ahead();
    final last = _lastAhead;
    _lastAhead = buffer;
    final previous = _before;
    _before = null;
    if (previous != null && speed < previous * 1.20) {
      _holdUntil = now + 5000000;
      _set(_lower(width), '增速不足 20%，回退');
      _remember(width);
      final h = _hint;
      if (h != null) {
        h.coolUntil = now + const Duration(minutes: 1).inMicroseconds;
      }
      return;
    }
    // 试升档确认有效后才能让下一集复用。
    _remember(width);
    if (now < _holdUntil || buffer == null || !buffer.isFinite || buffer < 0) {
      _pressure = 0;
      return;
    }
    if (buffer >= 5 && width > 2) {
      _holdUntil = now + 1500000;
      _set(_lower(width), '缓冲充足，降低并发');
      _remember(width);
      return;
    }
    final draining = last != null && buffer + 0.10 < last;
    final hint = _hint;
    final cooling = hint != null && now < hint.coolUntil;
    // 忽略短暂波动，跨集保留服务端给出的并发限制。
    if (width >= _ceiling ||
        cooling ||
        buffer >= 0.6 ||
        (buffer > 0.12 && !draining)) {
      _pressure = 0;
      return;
    }
    // 上集主动降档时可先恢复三路，必须再观察一次才继续上调。
    if (width == 2 && _ceiling >= 3) {
      _set(3, '缓冲不足，恢复常规预读');
      _pressure = 1;
      return;
    }
    if (++_pressure < 2) return;
    _before = speed;
    _set(min(_ceiling, width == 4 ? 6 : width + 1), '缓冲持续不足，试升并发');
  }
}
