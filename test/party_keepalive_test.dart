import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/party/syncplay_client.dart';
import 'package:kniephos/services/party/watch_party.dart';

/// 假传输层：记录客户端发出的包，并允许手动注入服务器事件。
///
/// 不用真实 socket：`flutter test` 里 RawSocket 与本地假服务器配合不稳定
/// （表现为 `SocketException: Read failed`），与产品行为无关。
class _FakeTransport implements SyncplayTransport {
  final _room = StreamController<SyncplayRoomEvent>.broadcast();
  final _state = StreamController<SyncplayRemoteState>.broadcast();
  final _errors = StreamController<String>.broadcast();
  final _chat = StreamController<SyncplayChatMessage>.broadcast();
  final _roster = StreamController<List<String>>.broadcast();

  final List<Map<String, Object?>> published = [];
  final List<String> chats = [];
  final List<String> files = [];
  int listRequests = 0;
  bool disconnected = false;

  @override
  Stream<SyncplayRoomEvent> get roomEvents => _room.stream;
  @override
  Stream<SyncplayRemoteState> get stateEvents => _state.stream;
  @override
  Stream<String> get errors => _errors.stream;
  @override
  Stream<SyncplayChatMessage> get chatEvents => _chat.stream;
  @override
  Stream<List<String>> get rosterEvents => _roster.stream;

  @override
  Future<void> connect({required bool enableTls}) async {}

  @override
  Future<void> joinRoom({
    required String room,
    required String username,
  }) async {}

  @override
  Future<void> setFile({
    required String name,
    double duration = 0,
    int size = 0,
    bool force = false,
  }) async {
    files.add(name);
  }

  @override
  Future<void> sendChat(String message) async => chats.add(message);

  @override
  Future<void> requestList() async => listRequests++;

  @override
  Future<void> publish({
    required double position,
    required bool paused,
    bool force = false,
  }) async {
    published.add({'position': position, 'paused': paused, 'force': force});
  }

  @override
  Future<void> disconnect() async {
    disconnected = true;
    await _room.close();
    await _state.close();
    await _errors.close();
    await _chat.close();
    await _roster.close();
  }

  void emitRoom(SyncplayRoomEvent event) => _room.add(event);

  void emitChat(String username, String message) =>
      _chat.add(SyncplayChatMessage(username: username, message: message));
}

WatchPartyService _party(_FakeTransport transport) => WatchPartyService(
  deviceName: () => '测试机',
  transportFactory: (host, port) => transport,
);

void main() {
  test('没有播放器在播时，服务层自己也会上报 State（保活）', () async {
    final transport = _FakeTransport();
    final party = _party(transport);
    await party.join(endPoint: '127.0.0.1:8996', room: 'R', nickname: 'me');
    expect(party.active, isTrue);
    expect(transport.listRequests, greaterThan(0));

    // 实测官方服务器约 13 秒收不到 State 就把客户端移出房间，
    // 表现就是「进房后很快自动退出」；保活必须不依赖播放器。
    await Future<void>.delayed(const Duration(milliseconds: 2600));
    expect(transport.published, isNotEmpty);
    // 保活包不能带 doSeek，否则会把房主 / 其他观众拽走。
    expect(transport.published.every((p) => p['force'] == false), isTrue);

    await party.leave();
    expect(transport.disconnected, isTrue);
  });

  test('房主建房后没播放也要保活，并广播房主身份', () async {
    final transport = _FakeTransport();
    final party = _party(transport);
    await party.startHost(endPoint: '127.0.0.1:8996', nickname: 'host');
    expect(party.hosting, isTrue);

    await Future<void>.delayed(const Duration(milliseconds: 2600));
    expect(transport.published, isNotEmpty);
    expect(transport.chats, contains('@misa:host'));
    await party.leave();
  });

  test('服务器把我们自己移出房间时，明确退出并给出原因', () async {
    final transport = _FakeTransport();
    final party = _party(transport);
    await party.join(endPoint: '127.0.0.1:8996', room: 'R', nickname: 'me');

    transport.emitRoom(
      const SyncplayRoomEvent(
        kind: SyncplayRoomEventKind.userLeft,
        username: 'me',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(party.active, isFalse, reason: '被服务器移出后不能留一个死房间');
    expect(party.kickedReason, contains('服务器'));
  });

  test('只有房主发来的移出指令才会退出房间', () async {
    final transport = _FakeTransport();
    final party = _party(transport);
    await party.join(endPoint: '127.0.0.1:8996', room: 'R', nickname: 'me');

    // 房间是公开的：路人发一句控制消息不能把人踢出去。
    transport.emitChat('路人', '@misa:kick:me');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(party.active, isTrue);

    transport.emitChat('房主A', '@misa:host');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(party.hostName, '房主A');

    transport.emitChat('房主A', '@misa:kick:me');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(party.active, isFalse);
    expect(party.kickedReason, contains('移出'));
  });
}
