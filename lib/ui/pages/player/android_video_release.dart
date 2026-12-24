import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

import '../../../core/logging/app_log.dart';

const _device = MethodChannel('com.kniephos.kniephos/sleep_inhibitor');

/// 必须先把旧 VideoPlayer 从树中移除（切换、退出时触发重建或随路由卸载）。
/// FVP 的 SurfaceView 持有播放器的非拥有型原生指针。Flutter 在卸载子树时
/// 发出 platform_views.dispose，但不会等 Android 执行完才结束这一帧。
Future<void> releaseAndroidVideo(VideoPlayerController controller) async {
  // 先取这一帧的 Future，避免 pause 返回时已经错过卸载帧。
  final unmounted = WidgetsBinding.instance.endOfFrame;
  if (controller.value.isInitialized) {
    try {
      await Future.wait([controller.pause(), controller.setVolume(0)])
          .timeout(const Duration(seconds: 1));
    } catch (_) {
      // 解码器报错也要继续解绑。
    }
  }
  await unmounted;
  AppLog.i('player', 'Android 等待原生视图释放');
  await AppLog.flush();
  try {
    // Android 主线程处理完前面排队的 SurfaceView.dispose 后才回复。
    // 调用方可停止等待，但不得因超时提前销毁仍被 Surface 引用的内核。
    await _device.invokeMethod<void>('awaitVideoSurfaceDisposal');
  } on MissingPluginException {
    // 不带 Android 宿主的 Flutter 测试环境。
  }
  AppLog.i('player', 'Android 开始释放播放控制器');
  await AppLog.flush();
  await controller.dispose();
}

typedef _ReturnLayout = ({
  MediaQueryData portrait,
  Future<int> entryRotation,
  int turns,
});

final _returnLayout = ValueNotifier<_ReturnLayout?>(null);

/// 系统窗口还在横屏时，让真正的上一页先按原来的竖屏尺寸布局并接收触摸。
/// 始终保留同一棵 Navigator 子树，避免转屏时重建页面或丢失滚动位置。
class AndroidVideoReturnFrame extends StatelessWidget {
  const AndroidVideoReturnFrame({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<_ReturnLayout?>(
    valueListenable: _returnLayout,
    child: child,
    builder: (context, layout, child) {
      final current = MediaQuery.of(context);
      final bridge = current.orientation == Orientation.landscape
          ? layout
          : null;
      return RotatedBox(
        quarterTurns: bridge?.turns ?? 0,
        child: MediaQuery(
          data: bridge == null
              ? current
              : bridge.portrait.copyWith(size: current.size.flipped),
          child: child!,
        ),
      );
    },
  );
}

/// 点播和直播共用屏幕方向。旧页异步释放结束时不能覆盖新页的方向。
class AndroidVideoDisplay {
  static int _owner = 0;
  int _id = -1;
  MediaQueryData? _portrait;
  Future<int>? _entryRotation;
  Future<void>? _closing;

  void claim(BuildContext context) {
    _id = ++_owner;
    final media = MediaQuery.of(context);
    if (media.orientation == Orientation.portrait) {
      _portrait = media;
      _entryRotation = _returnLayout.value?.entryRotation ?? _rotation(0);
    }
    // 用户可能在旧内核仍在释放时就打开了下一部影片。
    if (_returnLayout.value != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (isCurrent && !closing) _returnLayout.value = null;
      });
    }
  }

  bool get isCurrent => _id == _owner;
  bool get closing => _closing != null;

  static Future<int> _rotation(int fallback) async {
    try {
      return await _device.invokeMethod<int>('videoDisplayRotation') ??
          fallback;
    } on PlatformException {
      return fallback;
    } on MissingPluginException {
      return fallback;
    }
  }

  void popAndClose(
    BuildContext context,
    VideoPlayerController? controller, {
    Future<void>? pending,
  }) {
    final portrait = _portrait;
    if (portrait != null &&
        MediaQuery.orientationOf(context) == Orientation.landscape) {
      // 不等主线程或解码器。先按刘海方向估计，再用 Android 的实际旋转方向校正。
      final padding = MediaQuery.viewPaddingOf(context);
      final turns = padding.right > padding.left ? 1 : -1;
      _returnLayout.value = (
        portrait: portrait,
        entryRotation: _entryRotation!,
        turns: turns,
      );
      unawaited(_syncRotation(portrait, turns));
    }
    unawaited(
      close(
        controller,
        restoreBars: true,
        keepLandscape: false,
        restoreOrientation: true,
        pending: pending,
      ),
    );
    final route = ModalRoute.of(context);
    final navigator = Navigator.of(context);
    if (_returnLayout.value != null && route != null && !route.isFirst) {
      // 退出动画会保留旧横屏快照并拦截触摸，直接移除播放器即可在下一帧交互。
      navigator.removeRoute(route);
    } else {
      navigator.pop();
    }
  }

  Future<void> _syncRotation(MediaQueryData portrait, int turns) async {
    final rotation = await _rotation(-turns);
    final delta = (await _entryRotation! - rotation) % 4;
    if (isCurrent && _returnLayout.value != null && delta.isOdd) {
      _returnLayout.value = (
        portrait: portrait,
        entryRotation: _entryRotation!,
        turns: delta,
      );
    }
  }

  Future<void> close(
    VideoPlayerController? controller, {
    required bool restoreBars,
    required bool keepLandscape,
    required bool restoreOrientation,
    Future<void>? pending,
  }) => _closing ??= _releaseAndRestore(
    controller,
    restoreBars: restoreBars,
    keepLandscape: keepLandscape,
    restoreOrientation: restoreOrientation,
    pending: pending,
  );

  Future<void> _releaseAndRestore(
    VideoPlayerController? controller, {
    required bool restoreBars,
    required bool keepLandscape,
    required bool restoreOrientation,
    Future<void>? pending,
  }) async {
    try {
      // 已出画面时，即使主线程繁忙也不能在 Surface 解绑期间转屏。
      // 尚未完成初始化的内核可能阻塞在 prepare，且没有挂载视频视图。
      final released = controller == null
          ? null
          : releaseAndroidVideo(controller);
      await Future.wait<void>([
        if (released != null)
          controller!.value.isInitialized
              ? released
              : released.timeout(const Duration(seconds: 2)),
        ?pending,
      ]);
      AppLog.i('player', 'Android 播放控制器释放完成');
    } catch (error, stack) {
      AppLog.w('player', 'Android 播放控制器释放未正常完成', error, stack);
    }
    if (!isCurrent) return;
    try {
      if (_returnLayout.value != null) {
        try {
          await _device.invokeMethod<void>('prepareVideoRotation');
        } on MissingPluginException {
          // 较旧的 Android 宿主。
        } on PlatformException {
          // 不支持更换转屏动画时仍要恢复方向。
        }
        if (!isCurrent) return;
      }
      if (restoreBars) {
        await SystemChrome.setEnabledSystemUIMode(
          keepLandscape
              ? SystemUiMode.immersiveSticky
              : SystemUiMode.edgeToEdge,
        );
      }
      if (!isCurrent) return;
      if (restoreOrientation) {
        await SystemChrome.setPreferredOrientations(
          keepLandscape
              ? const [
                  DeviceOrientation.landscapeLeft,
                  DeviceOrientation.landscapeRight,
                ]
              : const [],
        );
      }
      AppLog.i('player', 'Android 播放页退出完成 keepLandscape=$keepLandscape');
    } catch (error, stack) {
      AppLog.w('player', 'Android 恢复系统界面失败', error, stack);
    } finally {
      if (isCurrent && _returnLayout.value != null) {
        // 正常转屏时布局随尺寸立即切回。系统保持横屏时也要撤销临时布局。
        Timer(const Duration(milliseconds: 700), () {
          if (isCurrent) _returnLayout.value = null;
        });
      }
    }
    await AppLog.flush();
  }
}
