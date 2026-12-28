import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../../core/logging/app_log.dart';

typedef _WindowProc = Int32 Function(IntPtr, IntPtr);

// 以启动的进程为准，不能按标题查找，其他播放会话也会用同一标题。
final _user32 = DynamicLibrary.open('user32.dll');
final _enumWindows = _user32
    .lookupFunction<
      Int32 Function(Pointer<NativeFunction<_WindowProc>>, IntPtr),
      int Function(Pointer<NativeFunction<_WindowProc>>, int)
    >('EnumWindows');
final _visible = _user32
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
      'IsWindowVisible',
    );
final _windowPid = _user32
    .lookupFunction<
      Uint32 Function(IntPtr, Pointer<Uint32>),
      int Function(int, Pointer<Uint32>)
    >('GetWindowThreadProcessId');
final _postMessage = _user32
    .lookupFunction<
      Int32 Function(IntPtr, Uint32, IntPtr, IntPtr),
      int Function(int, int, int, int)
    >('PostMessageW');

/// 探测可见的顶层窗口，排除 MPV 取流阶段创建的隐藏 SMTC 和输入法窗口。
bool mpvWindow(int pid, {bool close = false}) {
  if (!Platform.isWindows || pid <= 0) return false;
  final owner = calloc<Uint32>();
  var found = false;
  final callback = NativeCallable<_WindowProc>.isolateLocal((
    int window,
    int _,
  ) {
    if (_visible(window) == 0 ||
        _windowPid(window, owner) == 0 ||
        owner.value != pid) {
      return 1;
    }
    found = true;
    if (close) _postMessage(window, 0x0010, 0, 0); // WM_CLOSE
    return 0;
  }, exceptionalReturn: 1);
  try {
    _enumWindows(callback.nativeFunction, 0);
    return found;
  } finally {
    callback.close();
    calloc.free(owner);
  }
}

enum MpvStartup { visible, exited, timedOut, cancelled }

/// 自建片单后续条目依赖 /ext；蜘蛛还可能直出 JVM 的本地代理或分块地址。
bool needsMpvRelay(
  String url, {
  required bool playlist,
  required int relayPort,
}) {
  if (playlist) return true;
  final uri = Uri.tryParse(url);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      !const {'localhost', '127.0.0.1', '::1'}.contains(uri.host)) {
    return false;
  }
  return uri.port == relayPort ||
      uri.path == '/chunk' ||
      uri.path == '/proxy' ||
      uri.path.startsWith('/proxy/play/');
}

/// 只管理本实例启动的 Yaozhi。直连或本地文件在显示窗口后可以独立运行。
class MpvSessions {
  MpvSessions({
    this.window = mpvWindow,
    this.timeout = const Duration(seconds: 15),
    this.interval = const Duration(milliseconds: 150),
  });

  final bool Function(int, {bool close}) window;
  final Duration timeout;
  final Duration interval;
  final _owned = <Process>{};
  final _playingViaRelay = <Process>{};
  bool _closing = false;

  /// 独立窗口移交后可以销毁播放页，取流服务须留到外部播放结束。
  Future<void>? get relayPlayback => _playingViaRelay.isEmpty
      ? null
      : Future.wait(_playingViaRelay.map((p) => p.exitCode)).then<void>((_) {});

  Future<MpvStartup> waitForWindow(
    Process process, {
    required bool needsRelay,
    bool Function()? isCurrent,
  }) async {
    _owned.add(process);
    unawaited(
      process.exitCode.then((_) {
        _owned.remove(process);
        _playingViaRelay.remove(process);
      }),
    );
    final elapsed = Stopwatch()..start();
    var opened = false;
    try {
      while (true) {
        if (_closing || !(isCurrent?.call() ?? true)) {
          return MpvStartup.cancelled;
        }
        if (!_owned.contains(process)) return MpvStartup.exited;
        if (window(process.pid, close: false)) {
          opened = true;
          if (needsRelay) {
            _playingViaRelay.add(process);
          } else {
            _owned.remove(process);
          }
          return MpvStartup.visible;
        }
        if (elapsed.elapsed >= timeout) return MpvStartup.timedOut;
        await Future<void>.delayed(interval);
      }
    } finally {
      // 超时后不能再冒出第二个窗口，先回收本次启动的进程，再交给内置播放器。
      if (!opened) await _stop(process);
    }
  }

  Future<void> _stop(Process process) async {
    if (!_owned.remove(process)) return;
    try {
      process.kill();
      await process.exitCode.timeout(const Duration(milliseconds: 500));
    } catch (e) {
      AppLog.w('mpv', '停止 Yaozhi 进程失败 pid=${process.pid} $e');
    }
  }

  Future<void> shutdown() async {
    _closing = true;
    await Future.wait(
      _owned.toList().map((process) async {
        try {
          if (window(process.pid, close: true)) {
            await process.exitCode.timeout(const Duration(milliseconds: 500));
            return;
          }
        } catch (_) {
          // 无响应时走本次启动的进程句柄，不能按进程名批量关闭。
        }
        await _stop(process);
      }),
    );
  }
}
