import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Syncplay 客户端：连公共服务器、进房间、收发播放状态。
///
/// 协议：https://syncplay.pl/about/protocol/
///
/// 消息都是单行 JSON（CRLF 结尾），服务端会回 `Hello`（欢迎 / 房间信息）、
/// `State`（播放位置 + 时间戳，用于算延迟补偿）、`Set`（房间成员 / 文件）、
/// `Chat`。这里只实现一起看需要的子集：
///   · 进房间（Hello）与就绪（Set.ready）；
///   · 播放状态双向同步（State），带 SendRTT / 前向延迟补偿；
///   · 文件变更（Set.user[].file）用于提示「房主换了片子」。
///
/// 不实现：聊天、共享播放列表、就绪点播（ready-check）——一起看用不到，
/// 多实现一块就多一块要维护的协议面。
class SyncplayException implements Exception {
  const SyncplayException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 连接按单次使用设计：断开后要重新 new 一个。
class SyncplayClient {
  SyncplayClient({required this.host, required this.port});

  final String host;
  final int port;

  /// RTT 滑动平均权重：0.85 让它对抖动不敏感，又能跟上真实变化。
  /// 与参考实现一致，改动前先想清楚「为什么是这个数」。
  static const double _rttWeight = 0.85;

  static const Duration _tlsTimeout = Duration(seconds: 10);
  static const Duration _writeTimeout = Duration(seconds: 10);

  RawSocket? _socket;
  RawSocket? _transport;
  StreamSubscription<RawSocketEvent>? _sub;
  bool _closed = false;
  bool _isTls = false;
  Completer<void>? _tlsCompleter;
  String _buffer = '';

  String? _username;
  String? _room;
  String? _fileName;
  double _position = 0;
  bool _paused = true;

  /// 本地发送时刻基线（秒），用于让服务端算往返延迟。
  double _lastLatencySent = 0;
  double _clientRtt = 0;
  double _serverRtt = 0;
  double _avgRtt = 0;

  /// 前向延迟：服务端回包到达时的「已经过去多久」，用来把位置外推到当下。
  double _forwardDelay = 0;

  final _roomEvents = StreamController<SyncplayRoomEvent>.broadcast();
  final _stateEvents = StreamController<SyncplayRemoteState>.broadcast();
  final _errors = StreamController<String>.broadcast();

  Stream<SyncplayRoomEvent> get roomEvents => _roomEvents.stream;
  Stream<SyncplayRemoteState> get stateEvents => _stateEvents.stream;
  Stream<String> get errors => _errors.stream;

  String? get username => _username;
  String? get room => _room;
  String? get fileName => _fileName;
  bool get connected => !_closed && _socket != null;
  double get averageRtt => _avgRtt;

  /// 连接并完成 STARTTLS（官方端点强制）。失败抛 [SyncplayException]。
  Future<void> connect({required bool enableTls}) async {
    if (_closed) throw const SyncplayException('连接已关闭，请重新创建客户端');
    final socket = await RawSocket.connect(host, port);
    if (_closed) {
      _forceClose(socket);
      throw const SyncplayException('连接已被取消');
    }
    _socket = socket;
    _transport = socket;
    _listen(socket);

    if (!enableTls) return;
    final completer = Completer<void>();
    _tlsCompleter = completer;
    try {
      await _send({
        'TLS': {'startTLS': 'send'},
      });
      await completer.future.timeout(_tlsTimeout);
      if (_socket == null || !_isTls) {
        throw const SyncplayException('STARTTLS 期间连接被关闭');
      }
    } on TimeoutException {
      throw const SyncplayException('STARTTLS 超时，服务器可能不支持加密连接');
    } finally {
      _tlsCompleter = null;
    }
  }

  /// 进房间。房间名是唯一凭证 —— 起一个别人猜不到的名字。
  Future<void> joinRoom({
    required String room,
    required String username,
  }) async {
    _username = username;
    await _send({
      'Hello': {
        'username': username,
        'room': {'name': room},
        'version': '1.7.0',
        'features': {
          'sharedPlaylists': false,
          'chat': false,
          'featureList': true,
          'readiness': true,
          'managedRooms': false,
        },
      },
    });
  }

  /// 告诉房间「现在放的是哪个文件」，用于别人判断是不是同一集。
  ///
  /// [name] 也可以承载 [PartyMedia] 编码后的载荷：Syncplay 协议没有 URL
  /// 字段，而 Set.file.name 是唯一会被原样转发给全房间的自由字符串。
  /// 客户端侧不解读它，只负责转发；解码在 service 层做。
  Future<void> setFile({
    required String name,
    double duration = 0,
    int size = 0,
  }) async {
    if (_room == null) return;
    _fileName = name;
    await _send({
      'Set': {
        'file': {'name': name, 'duration': duration, 'size': size},
      },
    });
  }

  /// 上报本地播放状态。[force] 为 true 时表示这是一次显式的用户操作
  /// （播放 / 暂停 / 拖动），需要让服务端把其他人拉过来。
  Future<void> publish({
    required double position,
    required bool paused,
    bool force = false,
  }) async {
    _position = position;
    _paused = paused;
    if (!connected) return;
    _lastLatencySent = DateTime.now().millisecondsSinceEpoch / 1000.0;
    await _send({
      'State': {
        'ping': {
          'clientLatencyCalculation': _lastLatencySent,
          'clientRtt': _clientRtt,
        },
        'playstate': {
          'position': position,
          'paused': paused,
          if (force) 'doSeek': true,
        },
      },
    });
  }

  Future<void> disconnect() async {
    if (_closed) return;
    _closed = true;
    final socket = _socket;
    _socket = null;
    final transport = _transport;
    _transport = null;
    await _sub?.cancel();
    _sub = null;
    if (transport != null) {
      _forceClose(transport);
    } else if (socket != null) {
      _forceClose(socket);
    }
    await _roomEvents.close();
    await _stateEvents.close();
    await _errors.close();
  }

  void _forceClose(RawSocket socket) {
    try {
      socket.shutdown(SocketDirection.both);
    } catch (_) {}
    try {
      socket.close();
    } catch (_) {}
  }

  void _listen(RawSocket socket) {
    _sub = socket.listen(
      (event) {
        if (!identical(socket, _socket)) return;
        if (event == RawSocketEvent.readClosed ||
            event == RawSocketEvent.closed) {
          _fail('服务器断开了连接');
          return;
        }
        if (event == RawSocketEvent.write) {
          if (_flush(socket)) {
            final waiter = _writeWaiter;
            _writeWaiter = null;
            if (waiter != null && !waiter.isCompleted) waiter.complete();
          }
          return;
        }
        if (event != RawSocketEvent.read) return;
        while (true) {
          final data = socket.read();
          if (data == null || data.isEmpty) break;
          _buffer += utf8.decode(data, allowMalformed: true);
          _drainMessages(socket);
        }
      },
      onError: (Object e, StackTrace _) => _fail('连接出错：$e'),
      onDone: () => _fail('服务器断开了连接'),
    );
    socket.readEventsEnabled = true;
  }

  /// 按大括号配对切分消息：Syncplay 的 JSON 之间可能没有可靠的分隔假定。
  void _drainMessages(RawSocket socket) {
    while (true) {
      final start = _buffer.indexOf('{');
      if (start == -1) {
        _buffer = '';
        return;
      }
      var depth = 0;
      int? end;
      var inString = false;
      var escaped = false;
      for (var i = start; i < _buffer.length; i++) {
        final ch = _buffer[i];
        if (inString) {
          if (escaped) {
            escaped = false;
          } else if (ch == r'\') {
            escaped = true;
          } else if (ch == '"') {
            inString = false;
          }
          continue;
        }
        if (ch == '"') {
          inString = true;
        } else if (ch == '{') {
          depth++;
        } else if (ch == '}') {
          depth--;
          if (depth == 0) {
            end = i;
            break;
          }
        }
      }
      if (end == null) return;
      final raw = _buffer.substring(start, end + 1);
      _buffer = _buffer.substring(end + 1);
      if (!identical(socket, _socket)) return;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) _handle(decoded);
      } catch (e) {
        _errors.add('收到无法解析的消息：$e');
      }
    }
  }

  void _handle(Map<String, dynamic> json) {
    if (json.containsKey('TLS')) {
      final ok = json['TLS'] is Map && json['TLS']['startTLS'] == 'ok';
      if (!ok) {
        _tlsCompleter?.completeError(
          const SyncplayException('服务器拒绝了 STARTTLS'),
        );
        return;
      }
      _upgradeTls();
      return;
    }

    if (json.containsKey('Hello')) {
      final hello = json['Hello'];
      if (hello is Map) {
        final roomMap = hello['room'];
        if (roomMap is Map && roomMap['name'] != null) {
          _room = roomMap['name'].toString();
        }
        _roomEvents.add(
          SyncplayRoomEvent(
            kind: SyncplayRoomEventKind.joined,
            room: _room ?? '',
          ),
        );
      }
      unawaited(_setReady());
      return;
    }

    if (json.containsKey('State')) {
      final state = json['State'];
      if (state is! Map) return;
      _updateRtt(state['ping']);
      final playstate = state['playstate'];
      if (playstate is Map) {
        final rawPosition = (playstate['position'] as num?)?.toDouble() ?? 0;
        final paused = playstate['paused'] == true;
        // 未暂停时把位置外推到「现在」：服务端的时间戳到本地收到已经过去了
        // 一个前向延迟，不补的话观众会一直比房主慢半拍。
        final position = paused ? rawPosition : rawPosition + _forwardDelay;
        _stateEvents.add(
          SyncplayRemoteState(
            position: position,
            paused: paused,
            doSeek: playstate['doSeek'] == true,
            setBy: (playstate['setBy'] ?? '').toString(),
            forwardDelay: _forwardDelay,
            rtt: _avgRtt,
          ),
        );
      }
      // 回应一次，让服务端继续算延迟。
      unawaited(
        _send({
          'State': {
            'ping': {
              'clientLatencyCalculation': _lastLatencySent,
              'clientRtt': _clientRtt,
            },
            'playstate': {'position': _position, 'paused': _paused},
          },
        }),
      );
      return;
    }

    if (json.containsKey('Set')) {
      final set = json['Set'];
      if (set is! Map) return;
      final users = set['user'];
      if (users is Map) {
        for (final entry in users.entries) {
          final detail = entry.value;
          if (detail is! Map) continue;
          final event = detail['event'];
          if (event is Map && event.isNotEmpty) {
            _roomEvents.add(
              SyncplayRoomEvent(
                kind: event.keys.first == 'joined'
                    ? SyncplayRoomEventKind.userJoined
                    : SyncplayRoomEventKind.userLeft,
                username: entry.key.toString(),
              ),
            );
          }
          final file = detail['file'];
          if (file is Map) {
            final name = (file['name'] ?? '').toString();
            if (name.isNotEmpty && name != _fileName) {
              _fileName = name;
              _roomEvents.add(
                SyncplayRoomEvent(
                  kind: SyncplayRoomEventKind.fileChanged,
                  fileName: name,
                  username: entry.key.toString(),
                ),
              );
            }
          }
        }
      }
      return;
    }

    if (json.containsKey('Error')) {
      final err = json['Error'];
      final message = err is Map
          ? (err['message'] ?? '服务器返回错误').toString()
          : '服务器返回错误';
      _errors.add(message);
      return;
    }
  }

  void _updateRtt(dynamic ping) {
    if (ping is! Map) return;
    final serverRtt = (ping['serverRtt'] as num?)?.toDouble() ?? 0;
    if (serverRtt >= 0) _serverRtt = serverRtt;
    final stamp = (ping['latencyCalculation'] as num?)?.toDouble();
    if (stamp == null) return;
    final now = DateTime.now().millisecondsSinceEpoch / 1000.0;
    final rtt = now - stamp;
    if (rtt < 0) return;
    _clientRtt = rtt;
    if (_avgRtt == 0) _avgRtt = rtt;
    _avgRtt = _avgRtt * _rttWeight + rtt * (1 - _rttWeight);
    // 前向延迟 = 上半程延迟；对端比自己慢时再补差值。
    _forwardDelay = _serverRtt < _clientRtt
        ? _avgRtt / 2 + (_clientRtt - _serverRtt)
        : _avgRtt / 2;
  }

  Future<void> _setReady() async {
    if (_room == null || _username == null) return;
    await _send({
      'Set': {
        'ready': {'isReady': true, 'manuallyInitiated': false},
      },
    });
  }

  Future<void> _upgradeTls() async {
    final plain = _socket;
    final sub = _sub;
    if (plain == null || sub == null) return;
    _sub = null;
    _socket = null;
    try {
      final secure = await RawSecureSocket.secure(
        plain,
        subscription: sub,
        host: host,
      );
      if (!identical(plain, _transport)) {
        _forceClose(secure);
        return;
      }
      _socket = secure;
      _isTls = true;
      _listen(secure);
      final completer = _tlsCompleter;
      if (completer != null && !completer.isCompleted) completer.complete();
    } catch (e) {
      _forceClose(plain);
      final completer = _tlsCompleter;
      if (completer != null && !completer.isCompleted) {
        completer.completeError(SyncplayException('TLS 握手失败：$e'));
      }
    }
  }

  Future<void> _send(Map<String, dynamic> message) async {
    final socket = _socket;
    if (socket == null || _closed) {
      throw const SyncplayException('尚未连接到服务器');
    }
    final bytes = utf8.encode('${jsonEncode(message)}\r\n');
    // RawSocket 没有 flush：write 返回已写字节数，0 表示缓冲区满，
    // 需要等 write 事件再续。一起看的消息只有几百字节，正常一次写完。
    try {
      _pending.addAll(bytes);
      if (!_flush(socket)) {
        socket.writeEventsEnabled = true;
        await _drainWrites(socket).timeout(_writeTimeout);
      }
    } on TimeoutException {
      throw const SyncplayException('发送超时，网络可能已断开');
    }
  }

  final List<int> _pending = [];
  Completer<void>? _writeWaiter;

  /// 把待写数据尽量写进 socket；全部写完返回 true。
  bool _flush(RawSocket socket) {
    while (_pending.isNotEmpty) {
      if (!identical(socket, _socket)) return true;
      final written = socket.write(_pending);
      if (written <= 0) return false;
      _pending.removeRange(0, written);
    }
    socket.writeEventsEnabled = false;
    return true;
  }

  Future<void> _drainWrites(RawSocket socket) {
    _writeWaiter ??= Completer<void>();
    return _writeWaiter!.future;
  }

  void _fail(String reason) {
    if (_closed) return;
    _closed = true;
    _errors.add(reason);
    final socket = _socket;
    _socket = null;
    if (socket != null) _forceClose(socket);
    unawaited(_roomEvents.close());
    unawaited(_stateEvents.close());
    unawaited(_errors.close());
  }
}

/// 房间里发生的事件。
enum SyncplayRoomEventKind { joined, userJoined, userLeft, fileChanged }

class SyncplayRoomEvent {
  const SyncplayRoomEvent({
    required this.kind,
    this.room = '',
    this.username = '',
    this.fileName = '',
  });

  final SyncplayRoomEventKind kind;
  final String room;
  final String username;
  final String fileName;
}

/// 从服务端收到的播放状态（位置已按前向延迟外推）。
class SyncplayRemoteState {
  const SyncplayRemoteState({
    required this.position,
    required this.paused,
    this.doSeek = false,
    this.setBy = '',
    this.forwardDelay = 0,
    this.rtt = 0,
  });

  final double position;
  final bool paused;

  /// 这是一个显式操作（拖动 / 播放 / 暂停），观众应当直接对齐而不是慢慢追。
  final bool doSeek;
  final String setBy;
  final double forwardDelay;
  final double rtt;

  Duration get positionDuration =>
      Duration(milliseconds: (position * 1000).round());
}
