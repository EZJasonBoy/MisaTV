/// 只在播放器初始化期间，观察这次本地 /play 请求的 HTTP 状态。
/// 请求开始时捕获观察者，旧请求迟到不能污染下一次重试。状态不包含响应内容。
class PlayResponseWatch {
  PlayResponseWatch._(this._query);

  static final _active = <PlayResponseWatch>{};
  final String _query;
  int? _status;
  int? get status => _status;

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
