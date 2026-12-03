part of '../player_page.dart';

/// 「一起看」在播放器里的部分：**只做跟随与广播**。
///
/// 建房 / 加入房间在「功能 → 一起看」，与播放无关。这里保留两件事：
///   · 把自己这一集的进度上报给 Syncplay 房间（1.5 秒节流）；
///   · 收到别人的状态时校正本地进度与播放 / 暂停。
///
/// 与旧局域网实现的差别：Syncplay 的状态带**前向延迟补偿**（发送方的时间戳
/// 到本地收到已经过去了一段时间），位置已经由服务层外推到「当下」，
/// 所以这里的容差可以比旧的 4 秒小得多。
extension _PlayerPartyExt on _PlayerPageState {
  /// 收到房间里其他人的状态：校正进度 / 跟随播放暂停。
  void _onPartyUpdate() {
    if (!mounted) return;
    final party = _app.watchParty;
    if (!party.active) {
      _partyMismatchNotified = false;
      return;
    }
    final remote = party.remote;
    if (remote == null) return;
    // 房间在放的不是这一集：只提示一次，不强行切集 ——
    // 观众本地有没有同一部片、第几集，房主无从得知，硬切会让人莫名其妙。
    final file = party.currentFileName;
    if (file.isNotEmpty && !_partyFileMatches(file)) {
      if (!_partyMismatchNotified) {
        _partyMismatchNotified = true;
        _toast('房间里正在放《${_shortFile(file)}》，和当前这不是同一集');
      }
      return;
    }
    _partyMismatchNotified = false;
    final controller = _controller;
    if (controller == null) return;
    final target = remote.positionDuration;
    final drift = (controller.value.position - target).inMilliseconds.abs();
    // 显式操作（拖动 / 播放 / 暂停）直接对齐；日常漂移只在超过 1.5 秒时修，
    // 避免每一帧都 seek 造成抖动。
    final threshold = remote.doSeek ? 400 : 1500;
    if (drift > threshold) {
      unawaited(controller.seekTo(target));
    }
    if (!remote.paused && !controller.value.isPlaying) {
      unawaited(controller.play());
    } else if (remote.paused && controller.value.isPlaying) {
      unawaited(controller.pause());
    }
  }

  /// 把本地状态上报给房间。[force] 表示这是用户自己的显式操作。
  Future<void> _publishPartyState({bool force = false}) async {
    final party = _app.watchParty;
    if (!party.active) return;
    final controller = _controller;
    final position = controller?.value.position ?? _position;
    await party.publish(
      title: _detail.name,
      episodeName: _episodeName,
      positionSeconds: position.inMilliseconds / 1000.0,
      paused: !(controller?.value.isPlaying ?? _playing),
      force: force,
    );
  }

  /// 房间里的文件名与当前这一集是否匹配。
  ///
  /// Syncplay 的 file 字段只有一个名字，我们往里塞的是「剧名 · 集名」。
  /// 只做包含匹配：名字格式各端可能略有差异，严格相等会一直误判。
  bool _partyFileMatches(String file) {
    final me = _episodeName.isEmpty
        ? _detail.name
        : '$_detail.name · $_episodeName';
    return _samePartyShow(file, me);
  }

  /// 房间文件名去掉剧名前缀，用于提示文案。
  String _shortFile(String file) {
    final parts = file.split(' · ');
    return parts.length > 1 ? parts.last : file;
  }

  /// 片名宽松匹配（两边有一边包含另一边即视为同一部）。
  bool _samePartyShow(String a, String b) {
    final x = a.trim().toLowerCase();
    final y = b.trim().toLowerCase();
    if (x.isEmpty || y.isEmpty) return true;
    return x.contains(y) || y.contains(x);
  }
}
