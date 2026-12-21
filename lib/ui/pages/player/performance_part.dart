part of '../player_page.dart';

extension _PerformancePart on _PlayerPageState {
  void _startPerformanceLog(
    _DiagHandle? diag,
    VideoPlayerController controller,
  ) {
    _stopPerformanceLog();
    if (kIsWeb ||
        defaultTargetPlatform != TargetPlatform.windows ||
        !_app.playerSettings.windowsRender.statistics ||
        _live ||
        _ephemeral ||
        _app.playerSettings.incognito ||
        diag == null ||
        !identical(_diag, diag) ||
        _exiting) {
      return;
    }
    final id = PlayDiagnosisRecorder.instance.report(diag.requestId)?.requestId;
    if (id == null) return;
    _performanceLog = _PerformanceLog(
      this,
      controller,
      View.of(context),
      diag.requestId,
      id,
      _readMediaStats(),
    );
  }

  void _stopPerformanceLog() {
    _performanceLog?.dispose();
    _performanceLog = null;
  }
}

/// 仅观察 Windows 点播，不请求额外视频帧，不读取媒体地址。
class _PerformanceLog {
  _PerformanceLog(
    this.page,
    this.controller,
    this.view,
    this.requestId,
    this.id,
    _MediaStats? stats,
  ) {
    final fps = stats?.fps;
    final size = controller.value.size;
    final codec = stats?.videoCodec.toLowerCase();
    const known = {
      'h264',
      'avc',
      'hevc',
      'h265',
      'av1',
      'vp9',
      'vp8',
      'mpeg2video',
      'mpeg4',
      'vc1',
    };
    PlayDiagnosisRecorder.instance.setPlaybackRates(
      requestId,
      sourceFps: fps,
      displayRefreshHz: view.display.refreshRate,
    );
    AppLog.i(
      'play-perf',
      '$id start kernel=${page._diagKernel().name} '
          'size=${size.width.round()}x${size.height.round()} '
          'codec=${known.contains(codec) ? codec : "unknown"} '
          'sourceFps=${fps != null && fps.isFinite && fps > 0 ? fps.toStringAsFixed(3) : "unknown"} '
          'displayHz=${view.display.refreshRate}',
    );
    final binding = WidgetsBinding.instance;
    lifecycle(binding.lifecycleState ?? AppLifecycleState.resumed);
    update(controller.value);
    binding.addTimingsCallback(_frames);
    unawaited(sampleTexture());
    timer = Timer.periodic(const Duration(seconds: 1), (t) {
      flush();
      if (t.tick % 5 == 0 && visible && controller.value.isPlaying) {
        unawaited(sampleTexture());
      }
    });
  }

  final _PlayerPageState page;
  final VideoPlayerController controller;
  final FlutterView view;
  final int requestId;
  final String id;
  final clock = Stopwatch()..start();
  final monitor = PlayPerformance();
  late final Timer timer;
  bool visible = true;

  WindowsRenderStats? previous;
  bool reading = false;
  bool unavailable = false;

  Future<void> sampleTexture() async {
    if (unavailable ||
        reading ||
        !clock.isRunning ||
        page._app.playerSettings.incognito ||
        !page._app.playerSettings.windowsRender.statistics ||
        !controller.value.isInitialized) {
      return;
    }
    reading = true;
    try {
      // FVP 0.39.1 在 Windows 使用 playerId 作为 Flutter 纹理 ID。
      // ignore: invalid_use_of_visible_for_testing_member
      final texture = controller.playerId;
      final data = await const MethodChannel('fvp')
          .invokeMapMethod<Object?, Object?>('MisaTextureStats', texture)
          .timeout(const Duration(milliseconds: 250));
      if (!clock.isRunning ||
          !identical(page._controller, controller) ||
          !identical(page._performanceLog, this) ||
          page._app.playerSettings.incognito ||
          !page._app.playerSettings.windowsRender.statistics) {
        return;
      }
      final stats = WindowsRenderStats.read(
        data,
        policy: activeWindowsRender.decoder.name,
        limit: activeWindowsRender.limit.name,
        reuse: activeWindowsRender.reuse,
        previous: previous,
      );
      if (stats == null) return;
      previous =
          visible && controller.value.isPlaying && !controller.value.isBuffering
          ? stats
          : null;
      PlayDiagnosisRecorder.instance.recordWindowsRender(requestId, stats);
      AppLog.i(
        'play-perf',
        '$id texture ${stats.toJson().entries.map((e) => "${e.key}=${e.value}").join(" ")}',
      );
    } on MissingPluginException {
      unavailable = true;
    } on PlatformException {
      unavailable = true;
    } on TimeoutException {
      // 锁竞争或窗口关闭时放弃本次采样。
    } finally {
      reading = false;
    }
  }

  void lifecycle(AppLifecycleState state) {
    // Windows 失去输入焦点时窗口仍可能在另一个屏幕上播放。
    visible =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    if (!visible) {
      previous = null;
      monitor.interrupt();
    }
  }

  void seek() {
    previous = null;
    monitor.interrupt(ignoreUntilMs: clock.elapsedMilliseconds + 1000);
  }

  void update(VideoPlayerValue value) {
    if (!visible ||
        !value.isPlaying ||
        value.hasError ||
        value.isCompleted ||
        page._resolving ||
        page._seekDragTarget != null ||
        page._progressDragPreview != null) {
      previous = null;
      monitor.interrupt();
      return;
    }
    monitor.update(
      clock.elapsedMilliseconds,
      positionMs: value.position.inMilliseconds,
      buffering: value.isBuffering,
    );
  }

  void _frames(List<FrameTiming> timings) {
    if (!monitor.trackingFrames || !clock.isRunning) return;
    final hz = view.display.refreshRate;
    for (final t in timings) {
      monitor.frame(
        buildUs: t.buildDuration.inMicroseconds,
        rasterUs: t.rasterDuration.inMicroseconds,
        refreshHz: hz,
      );
    }
  }

  int? _bufferAheadMs(VideoPlayerValue value) {
    for (final range in value.buffered) {
      if (range.start <= value.position && range.end >= value.position) {
        return (range.end - value.position).inMilliseconds;
      }
    }
    return null;
  }

  void flush({bool force = false}) {
    if (page._ephemeral ||
        page._app.playerSettings.incognito ||
        !page._app.playerSettings.windowsRender.statistics) {
      return;
    }
    final sample = monitor.take(clock.elapsedMilliseconds, force: force);
    if (sample == null) return;
    PlayDiagnosisRecorder.instance.recordPerformance(requestId, sample);
    final value = controller.value;
    final mode = page._mini
        ? 'mini'
        : page._fullscreen
        ? 'fullscreen'
        : 'window';
    final metrics = sample
        .toJson()
        .entries
        .map((e) => '${e.key}=${e.value}')
        .join(' ');
    AppLog.i(
      'play-perf',
      '$id ${sample.notable ? "notice" : "summary"} $metrics '
          'bufferAheadMs=${_bufferAheadMs(value) ?? "unknown"} '
          'displayHz=${view.display.refreshRate} speed=${value.playbackSpeed} '
          'mode=$mode controls=${page._controls} '
          'danmaku=${page._danmakuEnabled && page._danmaku.isNotEmpty && !page._mini}',
    );
  }

  void dispose() {
    timer.cancel();
    WidgetsBinding.instance.removeTimingsCallback(_frames);
    clock.stop();
    flush(force: true);
    unawaited(AppLog.flush());
  }
}
