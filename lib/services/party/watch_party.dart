import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../core/logging/app_log.dart';
import 'syncplay_client.dart';
import 'syncplay_endpoint.dart';

/// 一起看：通过 Syncplay 公共服务器跨网同步播放进度。
///
/// 与旧的局域网实现相比，这里没有「房主 / 观众」的协议差别 —— Syncplay 的
/// 每个人都在同一个房间里互相广播 State，任何人的显式操作（播放 / 暂停 /
/// 拖动）都会把其他人拉过来。hosting / joined 只表示「房间是谁建的」，
/// 不改变同步行为。
///
/// **资源不共享**：房间只同步「进度 + 片名」，观众必须自己也有能播的同一部片。
/// 网盘直链绑定房主的登录态，传过去放不了，UI 上会明确告知。
class WatchPartyService extends ChangeNotifier {
  WatchPartyService({required this.deviceName});

  final String Function() deviceName;

  SyncplayClient? _client;
  StreamSubscription<SyncplayRoomEvent>? _roomSub;
  StreamSubscription<SyncplayRemoteState>? _stateSub;
  StreamSubscription<String>? _errorSub;

  bool hosting = false;
  bool joined = false;

  String roomCode = '';
  String endPointText = defaultSyncPlayEndpoint;

  /// 最近一次从房间里收到的、来自别人的状态。
  SyncplayRemoteState? remote;

  String lastError = '';

  /// 房间当前在放的片名（由任何成员上报）。
  String currentFileName = '';

  String? _myName;

  bool get active => hosting || joined;
  String get myName => _myName ?? deviceName();

  String get roomSummary => '$endPointText · 房间 $roomCode';

  Future<void> startHost({
    String? endPoint,
    String? room,
    String? nickname,
  }) async {
    if (active) await leave();
    final target = _resolveEndPoint(endPoint);
    final name = _pickName(nickname);
    final roomName = (room ?? '').trim().isNotEmpty
        ? room!.trim()
        : generateRoomName();
    await _connect(target: target, room: roomName, nickname: name);
    hosting = true;
    joined = false;
    notifyListeners();
  }

  Future<void> join({
    String? endPoint,
    required String room,
    String? nickname,
  }) async {
    if (active) await leave();
    final roomName = room.trim();
    if (roomName.isEmpty) {
      throw const FormatException('请填写房间名');
    }
    final target = _resolveEndPoint(endPoint);
    final name = _pickName(nickname);
    await _connect(target: target, room: roomName, nickname: name);
    hosting = false;
    joined = true;
    notifyListeners();
  }

  String _pickName(String? nickname) {
    final trimmed = (nickname ?? '').trim();
    return trimmed.isEmpty ? deviceName() : trimmed;
  }

  SyncPlayEndpoint _resolveEndPoint(String? raw) {
    final text = (raw ?? '').trim().isEmpty
        ? defaultSyncPlayEndpoint
        : raw!.trim();
    final parsed = parseSyncPlayEndpoint(text);
    if (parsed == null) {
      throw const FormatException('服务器地址格式应为 host:port');
    }
    return parsed;
  }

  Future<void> _connect({
    required SyncPlayEndpoint target,
    required String room,
    required String nickname,
  }) async {
    final client = SyncplayClient(host: target.host, port: target.port);
    _myName = nickname;
    lastError = '';
    remote = null;
    currentFileName = '';
    try {
      await client.connect(enableTls: target.isOfficial);
      await client.joinRoom(room: room, username: nickname);
    } catch (e) {
      await client.disconnect();
      throw Exception('连接 Syncplay 服务器失败：$e');
    }
    _client = client;
    roomCode = room;
    endPointText = target.label;
    _roomSub = client.roomEvents.listen(_onRoomEvent);
    _stateSub = client.stateEvents.listen(_onState);
    _errorSub = client.errors.listen((message) {
      lastError = message;
      AppLog.w('party', 'Syncplay 错误：$message');
      notifyListeners();
    });
    AppLog.i('party', '已加入 Syncplay 房间 $room @ ${target.label}（$nickname）');
  }

  void _onRoomEvent(SyncplayRoomEvent event) {
    if (event.kind == SyncplayRoomEventKind.fileChanged) {
      currentFileName = event.fileName;
    } else if (event.kind == SyncplayRoomEventKind.joined) {
      if (event.room.isNotEmpty) roomCode = event.room;
    }
    notifyListeners();
  }

  void _onState(SyncplayRemoteState state) {
    // 自己的状态会被服务端广播回来，按 setBy 过滤掉，避免自己跟自己对齐。
    if (state.setBy.isNotEmpty && state.setBy == myName) return;
    remote = state;
    notifyListeners();
  }

  /// 上报本地播放状态。[force] 表示这是用户显式操作，其他端应直接对齐。
  Future<void> publish({
    required String title,
    required String episodeName,
    required double positionSeconds,
    required bool paused,
    bool force = false,
  }) async {
    final client = _client;
    if (client == null || !active) return;
    // 片名进房间：Syncplay 用文件名判断「大家看的是不是同一集」。
    final label = episodeName.isEmpty ? title : '$title · $episodeName';
    if (currentFileName != label) {
      currentFileName = label;
      unawaited(client.setFile(name: label));
    }
    try {
      await client.publish(
        position: positionSeconds,
        paused: paused,
        force: force,
      );
    } catch (e) {
      AppLog.w('party', '上报播放状态失败：$e');
    }
  }

  Future<void> leave() async {
    final client = _client;
    _client = null;
    await _cancelSubs();
    if (client != null) await client.disconnect();
    hosting = false;
    joined = false;
    roomCode = '';
    remote = null;
    currentFileName = '';
    lastError = '';
    AppLog.i('party', '已退出一起看');
    notifyListeners();
  }

  Future<void> _cancelSubs() async {
    await _roomSub?.cancel();
    await _stateSub?.cancel();
    await _errorSub?.cancel();
    _roomSub = null;
    _stateSub = null;
    _errorSub = null;
  }

  @override
  void dispose() {
    final client = _client;
    _client = null;
    unawaited(() async {
      await _cancelSubs();
      if (client != null) await client.disconnect();
    }());
    super.dispose();
  }
}

/// 生成一个不容易撞上的房间名。
///
/// Syncplay 的房间**没有密码**，知道名字就能进。用随机码而不是
/// movie / test 这类可猜的名字，避免陌生人误入。
String generateRoomName() {
  const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  final random = Random.secure();
  final code = List.generate(
    6,
    (_) => alphabet.codeUnitAt(random.nextInt(alphabet.length)),
  );
  return 'MisaTV-${String.fromCharCodes(code)}';
}
