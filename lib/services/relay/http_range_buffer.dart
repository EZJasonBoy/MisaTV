part of 'local_relay_io.dart';

/// 每次点播独立使用一个窗口。首块 GET 同时校验分段能力，不依赖线路名或扩展名。
class _HttpRangeBuffer {
  _HttpRangeBuffer(
    this.relay,
    this.query,
    this.owner,
    this.current,
    this.control,
  );
  final RangeConcurrency? control;
  final stats = VodTransfer();
  // 首次交付预读块不算内存命中。只跟踪仍在窗口内的块。
  final _delivered = <int>{};
  final LocalRelay relay;
  final Map<String, String> query;
  final String owner;
  final bool Function() current;
  String get provider => query['ng'] == '1' ? '' : query['ck'] ?? '';
  StreamDiskCache? get cache => relay._streamCache;
  static const unit = RangeConcurrency.blockBytes;
  static const probeBytes = RangeConcurrency.probeBytes;
  int get maxParallel => control?.width ?? 3;
  static const maxBlocks = 12;
  // 首个 MiB 拆成探测段和余段。其余分块仍按 MiB 对齐，保留原 seek 和缓存偏移。
  static int _index(int offset) => offset < probeBytes ? 0 : 1 + offset ~/ unit;
  static int _offset(int index) => switch (index) {
    0 => 0,
    1 => probeBytes,
    _ => (index - 1) * unit,
  };

  final _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    ..autoUncompress = false
    ..findProxy = LocalRelay._findProxyDirectLoopback;
  final memory = <int, Uint8List>{};
  final pending = <int, Future<Uint8List?>>{};
  Future<void>? _probe;
  ({HttpClientResponse response, String finalUrl})? _full;
  late String _url;
  late Map<String, String> _headers;
  String? _tag;
  String? _modified;
  String resource = '', type = '';
  int total = 0;
  bool closed = false, persist = true, ready = false;
  bool get valid => !closed && current();
  void close() {
    if (closed) return;
    closed = true;
    control?.close();
    _client.close(force: true);
    memory.clear();
    _full = null;
  }

  void _policy(HttpClientResponse response) {
    final directives = (response.headers['cache-control'] ?? [])
        .join(',')
        .toLowerCase();
    if (directives.contains('no-store') ||
        directives.contains('no-cache') ||
        (response.headers['vary'] ?? []).join(',').contains('*')) {
      persist = false;
      memory.clear();
    }
  }

  ({HttpClientResponse response, String finalUrl})? takeFullResponse() {
    final result = _full;
    _full = null;
    return result;
  }

  Future<void> probe(String url, Map<String, String> headers) =>
      _probe ??= _start(url, headers);

  Future<int?>? _network;
  Future<void> _start(String url, Map<String, String> headers) async {
    _url = url;
    if (control != null) _network = RangeHistory.network();
    _headers = Map.of(headers);
    final first = await block(0);
    ready = first != null && valid && total > 0;
    if (ready) {
      stats.mode = 'HTTP Range 并发预读';
      if (!(cache?.enabled() ?? false)) stats.disk = '未启用';
    }
  }

  Future<Uint8List?> block(int index) async {
    while (valid && persist) {
      final hit = memory.remove(index);
      if (hit != null) {
        if (_delivered.contains(index)) stats.memoryHits++;
        return memory[index] = hit;
      }
      final job = pending[index];
      if (job != null) return job;
      if (pending.length < maxParallel) {
        return pending[index] = _load(index).whenComplete(() {
          pending.remove(index);
        });
      }
      await Future.any(pending.values);
    }
    return null;
  }

  Future<Uint8List?> _load(int index) async {
    final start = _offset(index);
    final end = (total == 0 ? probeBytes : min(total, _offset(index + 1))) - 1;
    final disk = cache;
    Uint8List? bytes;
    if (total > 0 && persist && disk != null && disk.enabled()) {
      try {
        final hit = await disk.lookupBlock(resource, start, end);
        if (hit != null &&
            hit.offset == start &&
            hit.total == total &&
            hit.entry.length == end - start + 1) {
          final b = await hit.entry.file.readAsBytes();
          if (b.length == end - start + 1 && persist && disk.enabled()) {
            stats.diskHits++;
            bytes = b;
          }
        }
      } catch (_) {
        // 读取期间缓存可能被清理，回源即可。
      }
    }
    if (bytes == null) {
      // 网络中断重试一次。协议不匹配时直接交还原中继。
      var throttles = 0, failures = 0;
      final gate = start > 0 ? control : null;
      while (failures < 2 && throttles < 3 && valid && persist) {
        if (gate != null && !await gate.acquire()) break;
        stats.active++;
        stats.peak = max(stats.peak, stats.active);
        try {
          if (!valid || !persist) break;
          if (throttles + failures > 0) stats.retries++;
          bytes = await _fetch(start, end);
          if (bytes != null) gate?.received(bytes.length);
          break;
        } on _RangeLimited {
          throttles++;
        } on IOException {
          failures++;
        } on TimeoutException {
          failures++;
        } catch (_) {
          break;
        } finally {
          stats.active--;
          gate?.release();
        }
      }
      if (bytes == null || !valid || !persist) {
        if (ready) {
          // 禁止在已经开始的响应中拼接另一版本。下一次请求走原中继。
          ready = persist = false;
          memory.clear();
        }
        return null;
      }
      stats.downloads++;
      if (disk != null && disk.enabled()) {
        final data = bytes;
        relay._queueVodWrite(() async {
          final saved = await disk.storeBlock(
            resource,
            data,
            offset: start,
            total: total,
            type: type,
            owner: owner,
          );
          if (saved) {
            stats.storedBytes += data.length;
            stats.disk = '已写入';
          }
          return saved;
        });
      }
    }
    if (!valid || !persist) return null;
    if (memory.length >= maxBlocks) {
      _delivered.remove(memory.keys.first);
      memory.remove(memory.keys.first);
    }
    memory[index] = bytes;
    return bytes;
  }

  Future<Uint8List?> _fetch(int start, int end) async {
    final headers = Map.of(_headers);
    headers.removeWhere(
      (k, _) =>
          ['range', 'if-range', 'accept-encoding'].contains(k.toLowerCase()),
    );
    headers['Accept-Encoding'] = 'identity';
    if (_tag != null && !_tag!.startsWith('W/')) {
      headers['If-Range'] = _tag!;
    } else if (_modified != null) {
      headers['If-Range'] = _modified!;
    }
    if (provider.isNotEmpty) {
      final cookie = relay._applyPlayCookieJar(
        provider,
        relay._headerValue(headers, 'cookie'),
      );
      if (cookie.isNotEmpty) relay._setHeader(headers, 'cookie', cookie);
    }
    final opened = await relay._openPlayWithSession(
      _url,
      headers: headers,
      provider: provider,
      method: 'GET',
      range: 'bytes=$start-$end',
      client: _client,
    );
    final res = opened.response;
    final peer = total == 0 ? res.connectionInfo?.remoteAddress.address : null;

    if (res.statusCode == 429 && control != null && start > 0) {
      control!.limited(res.headers['retry-after']?.first);
      await res.listen(null, onError: (_) {}).cancel();
      throw _RangeLimited();
    }
    if (res.statusCode == 200 || res.statusCode == 206) _policy(res);
    if (res.statusCode == 200 && total == 0) {
      stats.reason = 'HTTP 200，服务器未按区间返回';
      _full = opened;
      return null;
    }
    if (res.statusCode != 206 || !persist) {
      await res.listen(null, onError: (_) {}).cancel();
      return null;
    }
    final mime = relay
        ._responseContentType(res)
        .toLowerCase()
        .split(';')
        .first
        .trim();
    final encoding = relay
        ._responseHeader(res, 'content-encoding')
        .toLowerCase();
    final m = LocalRelay._byteRange.firstMatch(
      relay._responseHeader(res, 'content-range').trim(),
    );
    final size = int.tryParse(m?[3] ?? '') ?? 0;
    final count = min(size, end + 1) - start;
    final tag = res.headers.value('etag');
    final modified = res.headers.value('last-modified');
    final video =
        (mime.startsWith('video/') ||
            mime == 'application/octet-stream' ||
            mime == 'application/x-matroska') &&
        mime != 'video/mp2t' &&
        !mime.contains('mpegurl') &&
        !mime.contains('dash');
    final matches =
        count > 0 &&
        m?[1] == '$start' &&
        m?[2] == '${start + count - 1}' &&
        (res.contentLength < 0 || res.contentLength == count);
    final changed =
        total != 0 &&
        (total != size || tag != _tag || modified != _modified || type != mime);
    if (!video ||
        (encoding.isNotEmpty && encoding != 'identity') ||
        !matches ||
        changed) {
      await res.listen(null, onError: (_) {}).cancel();
      return null;
    }
    final bytes = Uint8List(count);
    var n = 0;
    await for (final chunk in res.timeout(const Duration(seconds: 10))) {
      if (!valid || chunk.length > count - n) return null;
      bytes.setRange(n, n + chunk.length, chunk);
      n += chunk.length;
      stats.received(chunk.length);
      PlaySpeedMeter.instance.add(chunk.length);
    }
    if (n != count) return null;
    if (total == 0) {
      final prefix = utf8
          .decode(bytes.take(512).toList(), allowMalformed: true)
          .trimLeft();
      if (prefix.startsWith('#EXTM3U') ||
          prefix.contains('<MPD') ||
          prefix.toLowerCase().contains('<html')) {
        return null;
      }
      final network = await _network;
      if (control != null && valid && (network != null || peer != null)) {
        final origin = Uri.tryParse(opened.finalUrl);
        if (origin != null &&
            (origin.scheme == 'http' || origin.scheme == 'https') &&
            origin.host.isNotEmpty) {
          control!.attach((
            origin: origin.origin,
            network: network,
            peer: network == null ? peer : null,
            owner: owner,
            provider: provider,
            guest: query['ng'] == '1',
          ));
        }
      }
      _tag = tag;
      _modified = modified;
      type = mime;
      total = size;
      // 无强 ETag 时仅在本次播放复用，避免跨会话读取过期分块。
      final validator = tag != null && !tag.startsWith('W/')
          ? tag
          : LocalRelay._newAccessToken();
      resource = StreamDiskCache.keyOf(
        jsonEncode([owner, _url, provider, _headers, validator, total]),
      );
    }
    return bytes;
  }

  // 首个需要交付的块校验失败时还没发送响应头，可用同一请求回退。
  Future<bool> tryServe(
    HttpRequest request,
    void Function(int)? reportStatus,
  ) async {
    final res = request.response;
    final raw = request.headers.value('range');
    int start = 0, end = total - 1;
    if (raw != null) {
      final parsed = relay._parseByteRange(raw.trim(), total);
      if (parsed == null) {
        reportStatus?.call(416);
        res.statusCode = 416;
        res.headers.set('Content-Range', 'bytes */$total');
        await res.close();
        return true;
      }
      (start, end) = parsed;
    }
    Uint8List? first;
    if (request.method == 'GET') {
      first = await block(_index(start));
      if (first == null) return false;
    }
    if (!ready || !valid) return false;
    res.headers.set('Accept-Ranges', 'bytes');
    res.headers.set('Cache-Control', 'private, no-store');
    if (raw != null) {
      res.statusCode = 206;
      res.headers.set('Content-Range', 'bytes $start-$end/$total');
    }
    reportStatus?.call(res.statusCode);
    res.headers.set('Content-Type', type);
    res.contentLength = end - start + 1;
    if (first == null) {
      await res.close();
      return true;
    }
    PlaySeekProbe.instance.noteRange(start: start, total: total);
    // 与顺序中继共用切集取消机制，同时跟随下游背压，拖动断开后停止取新块。
    final id = relay._registerPlaySession(_url, close);
    var cancelled = false;
    void cancel() => cancelled = true;
    unawaited(res.done.then<void>((_) => cancel(), onError: (_) => cancel()));
    // 下载完成即补位，即使较早的块还在等待。窗口跟随消费位置，避免暂停或
    // 单块卡住时继续预读整个文件。多个请求共用 pending，不突破会话并发上限。
    var next = _index(start) + 1;
    final last = _index(end);
    void refill() {
      final limit = min(last, _index(start) + 2 * maxParallel);
      while (!cancelled &&
          valid &&
          ready &&
          persist &&
          next <= limit &&
          pending.length < maxParallel) {
        final i = next++;
        if (memory.containsKey(i)) continue;
        unawaited(block(i).then<void>((_) => refill()));
      }
    }

    Stream<List<int>> body() async* {
      while (!cancelled && start <= end && valid && ready) {
        final i = _index(start);
        final bytes = first ?? await block(i);
        first = null;
        if (cancelled || bytes == null || !valid || !ready) break;
        if (memory.containsKey(i)) _delivered.add(i);
        next = max(next, i + 1);
        refill();
        final offset = start - _offset(i);
        final n = min(bytes.length - offset, end - start + 1);
        yield Uint8List.sublistView(bytes, offset, offset + n);
        start += n;
      }
    }

    try {
      await res.addStream(body());
    } on IOException {
      // 播放器拖动或切集可能主动断开。
    } finally {
      cancel();
      relay._unregisterPlaySession(id);
      try {
        await res.close();
      } on IOException {
        // 上游内容变更时故意截断本次传输，不补入不同版本的块。
      }
    }
    return true;
  }
}

class _RangeLimited implements Exception {}
