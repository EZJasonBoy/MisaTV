import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/player/mpv_sessions.dart';

class _Player implements Process {
  _Player(this.pid);

  @override
  final int pid;
  final done = Completer<int>();
  int kills = 0;

  @override
  Future<int> get exitCode => done.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    kills++;
    done.complete(-1);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const tick = Duration(milliseconds: 1);

  test('外部片单、中继及 JVM 取流需要保活，独立文件和普通媒体服务器不受影响', () {
    bool bound(String url) =>
        needsMpvRelay(url, playlist: false, relayPort: 9981);
    expect(
      needsMpvRelay('episodes.m3u', playlist: true, relayPort: 9981),
      isTrue,
    );
    expect(bound('http://127.0.0.1:9981/play?p=example'), isTrue);
    expect(bound('http://127.0.0.1:6677/proxy/play/show/E17.mp4'), isTrue);
    expect(bound('http://localhost:9999/chunk?id=1'), isTrue);
    expect(bound('http://[::1]:19972/proxy?do=test'), isTrue);
    expect(bound('https://example.invalid/proxy/play/show/E17.mp4'), isFalse);
    expect(bound('http://localhost:8096/Videos/1/stream'), isFalse);
    expect(bound('file:///shows/E17.mp4'), isFalse);
  });

  test('进程启动后等待本次播放窗口出现，直连会话不随主程序退出', () async {
    var probes = 0;
    final sessions = MpvSessions(
      interval: tick,
      window: (pid, {close = false}) {
        expect(pid, 11);
        expect(close, isFalse);
        return ++probes == 3;
      },
    );
    final child = _Player(11);
    expect(
      await sessions.waitForWindow(child, needsRelay: false),
      MpvStartup.visible,
    );
    expect(probes, 3);
    expect(sessions.relayPlayback, isNull);
    await sessions.shutdown();
    expect(child.kills, 0);
    child.done.complete(0);
  });

  test('取流卡住未出现窗口时超时回收，不能判为成功', () async {
    final sessions = MpvSessions(
      timeout: Duration.zero,
      window: (_, {close = false}) => false,
    );
    final child = _Player(12);
    expect(
      await sessions.waitForWindow(child, needsRelay: true),
      MpvStartup.timedOut,
    );
    expect(child.kills, 1);
    await sessions.shutdown();
    expect(child.kills, 1);
  });

  test('进程提前退出不报成功，不再对旧 PID 发出关闭指令', () async {
    final sessions = MpvSessions(
      interval: tick,
      window: (_, {close = false}) => false,
    );
    final child = _Player(13);
    final result = sessions.waitForWindow(child, needsRelay: true);
    child.done.complete(1);
    expect(await result, MpvStartup.exited);
    await sessions.shutdown();
    expect(child.kills, 0);
  });

  test('切集取消等待中的旧启动，已显示的中继窗口退出时优先正常关闭', () async {
    final previous = _Player(14);
    final active = _Player(15);
    final closed = <int>[];
    final sessions = MpvSessions(
      interval: tick,
      window: (pid, {close = false}) {
        if (pid != active.pid) return false;
        if (close) {
          closed.add(pid);
          active.done.complete(0);
        }
        return true;
      },
    );
    var current = true;
    final result = sessions.waitForWindow(
      previous,
      needsRelay: true,
      isCurrent: () => current,
    );
    current = false;
    expect(await result, MpvStartup.cancelled);
    expect(previous.kills, 1);
    expect(
      await sessions.waitForWindow(active, needsRelay: true),
      MpvStartup.visible,
    );
    final playing = sessions.relayPlayback;
    expect(playing, isNotNull);
    await sessions.shutdown();
    await playing;
    expect(sessions.relayPlayback, isNull);
    expect(closed, [15]);
    expect(active.kills, 0);
  });

  test('退出应用会停止仍在等待窗口的进程', () async {
    final sessions = MpvSessions(
      interval: tick,
      window: (_, {close = false}) => false,
    );
    final child = _Player(16);
    final result = sessions.waitForWindow(child, needsRelay: true);
    await sessions.shutdown();
    expect(await result, MpvStartup.cancelled);
    expect(child.kills, 1);
  });

  test('Windows 可见窗口检测不会把无窗口子进程当作已打开', () async {
    // 用等待标准输入的系统工具模拟取流挂起，无需安装 MPV 或连接网络。
    final child = await Process.start(
      '${Platform.environment['SystemRoot']}/System32/sort.exe',
      const [],
    );
    try {
      final sessions = MpvSessions(
        timeout: const Duration(milliseconds: 200),
        interval: const Duration(milliseconds: 50),
      );
      expect(
        await sessions.waitForWindow(child, needsRelay: true),
        MpvStartup.timedOut,
      );
      await child.exitCode.timeout(const Duration(seconds: 2));
    } finally {
      await child.stdin.close();
    }
  }, skip: !Platform.isWindows);
}
