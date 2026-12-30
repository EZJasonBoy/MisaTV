import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/relay/range_concurrency.dart';

void main() {
  late RangeHistory history;
  int us = 0;
  double? buffer;
  setUp(() {
    us = 0;
    buffer = 0.05;
    history = RangeHistory(nowMicros: () => us);
  });

  RangeConcurrency session({
    String origin = 'https://media.example',
    String provider = 'drive',
    String owner = 'a',
    int? network = 1,
    String? peer,
    bool guest = false,
  }) => RangeConcurrency(history, () => buffer)
    ..attach((
      origin: origin,
      provider: provider,
      owner: owner,
      network: network,
      peer: peer,
      guest: guest,
    ));

  // 一次提交整个观察窗口的字节数，不依赖真实网络或系统调度。
  Future<void> sample(RangeConcurrency c, int blocks, {int ms = 600}) async {
    expect(await c.acquire(), isTrue);
    us += ms * 1000;
    c.received(blocks * RangeConcurrency.blockBytes);
    c.release();
  }

  test('连续两次缓冲不足才升档，下一集只复用验证过的增益', () async {
    final c = session();
    expect(c.width, 2);
    await sample(c, 1);
    expect(c.width, 3);
    await sample(c, 6);
    expect(c.width, 3);
    buffer = 1;
    await sample(c, 6);
    buffer = 0.05;
    await sample(c, 6);
    expect(c.width, 3);
    await sample(c, 6);
    expect(c.width, 4);
    expect(session().width, 3);
    await sample(c, 8);
    expect(session().width, 4);
    await sample(c, 8);
    expect(c.width, 6);
    await sample(c, 12);
    expect(session().width, 6);
    await sample(c, 12);
    expect(c.width, 6);
  });

  test('提升不足 20% 时回退，换集仍有一分钟冷却', () async {
    final c = session();
    await sample(c, 1);
    await sample(c, 6);
    await sample(c, 6);
    expect(c.width, 4);
    await sample(c, 8, ms: 750);
    expect(c.width, 3);
    final next = session();
    await sample(next, 6);
    await sample(next, 6);
    expect(next.width, 3);
    us += const Duration(minutes: 1).inMicroseconds;
    await sample(next, 6);
    await sample(next, 6);
    expect(next.width, 4);
  });

  test('主动降到两路后可恢复，429 限制则跨集保留', () async {
    final c = session();
    await sample(c, 1);
    buffer = 6;
    await sample(c, 6);
    expect(c.width, 2);
    buffer = 0;
    final next = session();
    await sample(next, 2);
    expect(next.width, 3);
    next.limited('1');
    next.limited('1');
    expect(next.width, 2);
    us += const Duration(seconds: 1).inMicroseconds;
    final limited = session();
    for (var i = 0; i < 4; i++) {
      await sample(limited, 4);
      expect(limited.width, 2);
    }
  });

  test('未知缓冲不升档，长时间暂停后不沿用未确认的试升结果', () async {
    final c = session();
    await sample(c, 1);
    buffer = null;
    await sample(c, 6);
    await sample(c, 6);
    expect(c.width, 3);
    buffer = 0;
    await sample(c, 6);
    await sample(c, 6);
    expect(c.width, 4);
    us += 1000000;
    await sample(c, 8);
    expect(c.width, 3);
    expect(session().width, 3);
  });

  test('来源、网络、账号、游客互相隔离，清理后旧会话不能写回', () async {
    final c = session();
    await sample(c, 1);
    await sample(c, 6);
    expect(session().width, 3);
    expect(session(network: 2).width, 2);
    expect(session(owner: 'b').width, 2);
    expect(session(provider: 'other').width, 2);
    expect(session(guest: true).width, 2);
    expect(session(origin: 'https://media.example:8443').width, 2);
    history.clear('other');
    expect(session().width, 3);
    history.clear('drive');
    await sample(c, 6);
    expect(session().width, 2);
  });

  test('网卡不可用时按对端地址隔离，空闲 5 分钟失效，通常为 30 分钟', () async {
    final c = session();
    final fallback = session(network: null, peer: '192.0.2.1');
    for (final s in [c, fallback]) {
      await sample(s, 1);
      await sample(s, 6);
    }
    expect(session(network: null, peer: '192.0.2.1').width, 3);
    expect(session(network: null, peer: '192.0.2.2').width, 2);
    us += const Duration(minutes: 5).inMicroseconds;
    expect(session(network: null, peer: '192.0.2.1').width, 2);
    expect(session().width, 3);
    us += const Duration(minutes: 25).inMicroseconds;
    expect(session().width, 2);
  });

  test('最多保留 64 个来源，超出后淘汰最久未使用的记录', () async {
    final c = session();
    await sample(c, 1);
    await sample(c, 6);
    for (var i = 2; i <= 65; i++) {
      session(network: i);
    }
    expect(session().width, 2);
  });

  test('等待较长的 Retry-After 时放弃重试，释放能唤醒等待中的请求', () async {
    final c = session()..limited('60');
    expect(await c.acquire(), isFalse);
    final next = session()..limited('2');
    final waiting = next.acquire();
    next.close();
    expect(await waiting, isFalse);
  });
}
