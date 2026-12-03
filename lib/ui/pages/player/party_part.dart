part of '../player_page.dart';

/// 「一起看」在播放器里的部分：**只做跟随与广播**。
///
/// 建房 / 加入房间已经移到「功能 → 一起看」（与播放无关，不需要先开播）。
/// 这里保留两件事：
///   · 房主每 1.5 秒广播一次「第几集 + 进度 + 播放/暂停」；
///   · 观众每 2 秒拉取一次，进度差超过 4 秒才 seek，避免反复抖动。
extension _PlayerPartyExt on _PlayerPageState {
  /// 观众收到房主状态：切集 / 校正进度 / 跟随播放暂停。
  void _onPartyUpdate() {
    if (!mounted) return;
    final party = _app.watchParty;
    if (!party.joined) {
      _partyMismatchNotified = false;
      return;
    }
    final remote = party.remote;
    if (remote == null) return;
    if (!_samePartyShow(remote.title, _detail.name)) {
      if (!_partyMismatchNotified) {
        _partyMismatchNotified = true;
        _toast('房主正在看《${remote.title}》，请打开同一部片子再跟随');
      }
      return;
    }
    _partyMismatchNotified = false;
    if (remote.episodeIndex != _index &&
        remote.episodeIndex >= 0 &&
        remote.episodeIndex < _episodes.length &&
        !_resolving) {
      unawaited(
        _openEpisode(index: remote.episodeIndex, startMs: remote.positionMs),
      );
      _toast('房主切换到了第 ${remote.episodeIndex + 1} 集');
      return;
    }
    final controller = _controller;
    if (controller == null) return;
    final drift = (controller.value.position.inMilliseconds - remote.positionMs)
        .abs();
    if (drift > 4000 && !remote.playing) {
      unawaited(controller.seekTo(Duration(milliseconds: remote.positionMs)));
    } else if (drift > 8000) {
      unawaited(controller.seekTo(Duration(milliseconds: remote.positionMs)));
    }
    if (remote.playing && !controller.value.isPlaying) {
      unawaited(controller.play());
    } else if (!remote.playing && controller.value.isPlaying) {
      unawaited(controller.pause());
    }
  }

  /// 片名宽松匹配（两边有一边包含另一边即视为同一部）。
  bool _samePartyShow(String a, String b) {
    final x = a.trim().toLowerCase();
    final y = b.trim().toLowerCase();
    if (x.isEmpty || y.isEmpty) return true;
    return x.contains(y) || y.contains(x);
  }
}
