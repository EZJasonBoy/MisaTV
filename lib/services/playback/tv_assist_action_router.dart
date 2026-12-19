// MISA-06-01 A1：手机遥控动作 -> 当前电视页面/播放器。
//
// 手机只能提交候选；真正执行仍走电视本机导航、搜索、焦点与播放器动作。
// 页面按注册顺序从后往前接收（播放器在顶层时优先），未命中则返回不可用。
import '../../models/tv_assist_contract.dart';

abstract interface class TvAssistActionTarget {
  bool canHandle(TvAssistAction action);

  Future<TvAssistActionOutcome> handle(TvAssistActionCommand command);
}

abstract final class TvAssistActionRouter {
  static final List<TvAssistActionTarget> _targets = <TvAssistActionTarget>[];

  static void register(TvAssistActionTarget target) {
    _targets.remove(target);
    _targets.add(target);
  }

  static void unregister(TvAssistActionTarget target) {
    _targets.remove(target);
  }

  static bool get hasTarget => _targets.isNotEmpty;

  static Future<TvAssistActionOutcome> dispatch(
    TvAssistActionCommand command,
  ) async {
    for (final target in _targets.reversed) {
      if (!target.canHandle(command.action)) continue;
      return target.handle(command);
    }
    return TvAssistActionOutcome.reject(
      reason: TvAssistRejectReason.targetUnavailable,
      message: '电视当前页面不支持该操作',
    );
  }

  static void clearForTest() => _targets.clear();
}
