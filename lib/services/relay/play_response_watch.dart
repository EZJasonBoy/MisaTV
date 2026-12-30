import 'mp4_index_probe.dart';

enum PlayContainer { mp4, hls, dash, unknown }

/// 报告只收录白名单类型和数字，不收集地址、任意响应头或媒体内容。
class PlayMediaObservation {
  PlayContainer container = PlayContainer.unknown;
  String? _mime;
  int ranges = 0;
  int? lastStart;
  int? total;
  int? httpStatus;
  int? probeStatus;
  bool? validManifest;
  int retries = 0;
  final index = Mp4IndexProbe();

  void note(String mime, PlayContainer kind, {int? start, int? size}) {
    container = kind;
    _mime = switch (mime) {
      'application/dash+xml' ||
      'application/vnd.apple.mpegurl' ||
      'application/x-mpegurl' ||
      'audio/mpegurl' ||
      'video/mp4' ||
      'application/mp4' ||
      'application/octet-stream' ||
      'text/html' ||
      'application/json' ||
      'text/plain' => mime,
      _ => 'unknown',
    };
    if (start != null && size != null) {
      ranges++;
      lastStart = start;
      total = size;
    }
  }

  Map<String, Object> toJson() => {
    'container': container.name,
    'mime': _mime ?? 'unknown',
    'httpStatus': ?httpStatus,
    'rangeCount': ranges,
    'validManifest': ?validManifest,
    if (retries > 0) 'retries': retries,
    'lastStart': ?lastStart,
    'totalBytes': ?total,
    'indexProbeHttp': ?probeStatus,
    'moovOffset': ?index.moov,
    'videoCodec': ?index.codec?.name,
  };
}

/// 只在播放器初始化期间，观察这次本地 /play 请求的 HTTP 状态。
/// 请求开始时捕获观察者，旧请求迟到不能污染下一次重试。不会保留响应正文。
class PlayResponseWatch {
  PlayResponseWatch._(this._query);

  static final _active = <PlayResponseWatch>{};
  final String _query;
  int? _status;
  int? get status => _status;
  final media = PlayMediaObservation();
  bool _headObserved = false;
  bool get active => _active.contains(this);
  bool claimHead() {
    if (!active || _headObserved) return false;
    _headObserved = true;
    return true;
  }

  static PlayResponseWatch? forRequest(Uri uri) {
    if (uri.path != '/play') return null;
    return _active.where((w) => w._query == uri.query).lastOrNull;
  }

  static PlayResponseWatch? start(String relayUrl) {
    final uri = Uri.tryParse(relayUrl);
    if (uri == null || uri.path != '/play' || !uri.hasQuery) return null;
    final watch = PlayResponseWatch._(uri.query);
    _active.add(watch);
    return watch;
  }

  static void Function(int)? onRequest(Uri uri) {
    if (_active.isEmpty || uri.path != '/play') return null;
    final watches = _active.where((w) => w._query == uri.query).toList();
    if (watches.isEmpty) return null;
    return (status) {
      for (final watch in watches) {
        if (_active.contains(watch)) watch._status = status;
      }
    };
  }

  void close() => _active.remove(this);
}
