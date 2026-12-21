import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

import '../../../core/logging/app_log.dart';

const _device = MethodChannel('com.kniephos.kniephos/sleep_inhibitor');

/// 必须先把旧 VideoPlayer 从树中移除（切换时触发重建，退出时随路由卸载）。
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

/// 点播和直播共用屏幕方向。旧页异步释放结束时不能覆盖新页的方向。
class AndroidVideoDisplay {
  static int _owner = 0;
  int _id = -1;

  void claim() => _id = ++_owner;
  bool get isCurrent => _id == _owner;

  Future<void> close(
    VideoPlayerController? controller, {
    required bool restoreBars,
    required bool keepLandscape,
    required bool restoreOrientation,
    Future<void>? pending,
  }) async {
    try {
      final released = Future.wait<void>([
        if (controller != null) releaseAndroidVideo(controller),
        ?pending,
      ]);
      // 已出画面时，即使主线程繁忙也不能在 Surface 解绑期间转屏。
      // 尚未完成初始化的内核可能阻塞在 prepare，且没有挂载视频视图。
      if (controller?.value.isInitialized == true) {
        await released;
      } else {
        await released.timeout(const Duration(seconds: 2));
      }
      AppLog.i('player', 'Android 播放控制器释放完成');
    } catch (error, stack) {
      AppLog.w('player', 'Android 播放控制器释放未正常完成', error, stack);
    }
    if (!isCurrent) return;
    try {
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
    }
    await AppLog.flush();
  }
}
