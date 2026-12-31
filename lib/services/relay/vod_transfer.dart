/// Per-playback counters only. Contains no links, request headers or account ids.
class VodTransfer {
  String mode = '等待 HTTP 响应', reason = '', disk = '尚未写入';
  int width = 3;
  int? remembered;
  String adjustment = '';
  bool get parallel => mode == 'HTTP Range 并发预读';
  int active = 0, peak = 0, networkBytes = 0, storedBytes = 0;
  int memoryHits = 0,
      diskHits = 0,
      downloads = 0,
      sequentialHits = 0,
      retries = 0;
  bool sequentialWriter = false;
  final _clock = Stopwatch()..start();
  final _samples = <(int, int)>[];
  void received(int count) {
    networkBytes += count;
    final now = _clock.elapsedMilliseconds ~/ 250;
    if (_samples.isNotEmpty && _samples.last.$1 == now) {
      count += _samples.removeLast().$2;
    }
    _samples.add((now, count));
    if (_samples.length > 8) _samples.removeAt(0);
  }

  double get bytesPerSecond {
    final now = _clock.elapsedMilliseconds ~/ 250;
    var sum = 0;
    for (final entry in _samples) {
      if (now - entry.$1 < 8) sum += entry.$2;
    }
    return sum / 2;
  }

  String get hitRate {
    final hits = diskHits + memoryHits;
    final all = downloads + hits;
    return all == 0 ? '暂无采样' : '${(100 * hits / all).toStringAsFixed(1)}%';
  }
}
