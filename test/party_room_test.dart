import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/party/party_room.dart';

/// 「一起看」房间的可加入性回归。
///
/// 旧实现 PartyRoom.open 要求 state != null，而 state 只能由播放器发布，
/// 于是「先在功能页建房、再打开播放器」这条路径永远加入不了：
/// 房主建房后房间里没有片子，对端 /party 一律 403。
void main() {
  test('建房后即使还没有播放状态，房间也可被加入', () {
    final room = PartyRoom()
      ..code = 'ABC234'
      ..hostName = '客厅电视';
    expect(room.open, isTrue, reason: '有房间码就应当能加入');
    expect(room.state, isNull);

    final json = room.toJson();
    expect(json['ok'], isTrue);
    expect(json['host'], '客厅电视');
    expect(json.containsKey('state'), isFalse);
  });

  test('发布播放状态后房间仍可加入并带上状态', () {
    final room = PartyRoom()
      ..code = 'XYZ789'
      ..hostName = '书房';
    room.publish(
      const PartyState(title: '沙丘', episodeIndex: 2, positionMs: 12000),
    );
    expect(room.open, isTrue);
    expect(room.revision, 1);
    final json = room.toJson();
    expect(json['ok'], isTrue);
    expect((json['state'] as Map)['title'], '沙丘');
  });

  test('清空后房间不可加入', () {
    final room = PartyRoom()
      ..code = 'QWE123'
      ..hostName = '卧室';
    expect(room.open, isTrue);
    room.clear();
    expect(room.open, isFalse);
    expect(room.toJson()['ok'], isFalse);
  });
}
