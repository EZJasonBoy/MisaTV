import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Texture, Widget;
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import '../../services/player/external_players.dart';
import '../logging/app_log.dart';

/// Linux 内置 libmpv 播放器：`video_player` 的平台实现。
///
/// 由 `linux/runner/libmpv_player.cc` 提供 FlTextureGL 纹理与 mpv 控制；
/// 走回 `PlayerPage` 后，画面比例、历史记录、续播、弹幕、字幕全部复用原逻辑。
class LibMpvVideoPlayerPlatform extends VideoPlayerPlatform {
  LibMpvVideoPlayerPlatform();

  static const MethodChannel _channel = MethodChannel('misa/libmpv');
  static const EventChannel _events = EventChannel('misa/libmpv/events');

  final Map<int, StreamController<VideoEvent>> _eventsByPlayer = {};
  bool _initialized = false;

  @override
  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    _events.receiveBroadcastStream().listen(_onNativeEvent);
    AppLog.i('libmpv', '平台初始化完成');
  }

  void _onNativeEvent(dynamic raw) {
    if (raw is! Map) return;
    final id = raw['playerId'];
    if (id is! int) return;
    final controller = _eventsByPlayer[id];
    if (controller == null || controller.isClosed) return;
    final type = raw['type']?.toString();
    switch (type) {
      case 'initialized':
        final w = (raw['width'] as int?) ?? 1280;
        final h = (raw['height'] as int?) ?? 720;
        final durationMs = (raw['duration'] as int?) ?? 0;
        controller.add(
          VideoEvent(
            eventType: VideoEventType.initialized,
            size: Size(w.toDouble(), h.toDouble()),
            duration: Duration(milliseconds: durationMs),
          ),
        );
        break;
      case 'playing':
        controller.add(
          VideoEvent(
            eventType: VideoEventType.isPlayingStateUpdate,
            isPlaying: true,
          ),
        );
        break;
      case 'pause':
        controller.add(
          VideoEvent(
            eventType: VideoEventType.isPlayingStateUpdate,
            isPlaying: raw['paused'] != true,
          ),
        );
        break;
      case 'completed':
        controller.add(VideoEvent(eventType: VideoEventType.completed));
        break;
    }
  }

  Map<String, dynamic> _envArgs() {
    final env = linuxMpvEnvironment(Platform.environment);
    return {'gpuApi': env['gpuApi'], 'hwdec': env['hwdec']};
  }

  @override
  Future<int?> create(DataSource dataSource) async {
    await init();
    String uri;
    switch (dataSource.sourceType) {
      case DataSourceType.network:
      case DataSourceType.file:
      case DataSourceType.contentUri:
        uri = dataSource.uri?.toString() ?? '';
        break;
      case DataSourceType.asset:
        final assetKey = dataSource.package != null
            ? 'packages/${dataSource.package}/${dataSource.asset}'
            : dataSource.asset ?? '';
        uri = 'asset://$assetKey';
        break;
    }
    if (uri.isEmpty) {
      throw ArgumentError('libmpv: empty data source URI');
    }
    try {
      final id = await _channel.invokeMethod<int>('create', {
        'uri': uri,
        'headers': dataSource.httpHeaders,
        ..._envArgs(),
      });
      if (id == null) return null;
      _eventsByPlayer[id] = StreamController<VideoEvent>.broadcast();
      AppLog.i('libmpv', '创建播放器 id=$id gpuApi=${_envArgs()['gpuApi']}');
      return id;
    } on PlatformException catch (e) {
      AppLog.e('libmpv', '创建播放器失败', e);
      return null;
    }
  }

  @override
  Future<void> dispose(int playerId) async {
    _eventsByPlayer.remove(playerId)?.close();
    await _channel.invokeMethod<void>('dispose', {'playerId': playerId});
  }

  @override
  Widget buildView(int playerId) {
    AppLog.i('libmpv', 'buildView textureId=$playerId');
    return Texture(textureId: playerId);
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    return _eventsByPlayer[playerId]?.stream ??
        const Stream<VideoEvent>.empty();
  }

  @override
  Future<void> play(int playerId) async {
    await _channel.invokeMethod<void>('play', {'playerId': playerId});
  }

  @override
  Future<void> pause(int playerId) async {
    await _channel.invokeMethod<void>('pause', {'playerId': playerId});
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {
    await _channel.invokeMethod<void>('setLooping', {
      'playerId': playerId,
      'looping': looping,
    });
  }

  @override
  Future<void> setVolume(int playerId, double volume) async {
    await _channel.invokeMethod<void>('setVolume', {
      'playerId': playerId,
      'volume': volume,
    });
  }

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {
    await _channel.invokeMethod<void>('setPlaybackSpeed', {
      'playerId': playerId,
      'speed': speed,
    });
  }

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    await _channel.invokeMethod<void>('seekTo', {
      'playerId': playerId,
      'positionMs': position.inMilliseconds,
    });
  }

  @override
  Future<Duration> getPosition(int playerId) async {
    final ms = await _channel.invokeMethod<int>('getPosition', {
      'playerId': playerId,
    });
    return Duration(milliseconds: ms ?? 0);
  }

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Future<void> setAllowBackgroundPlayback(bool allowBackgroundPlayback) async {}

  @override
  Future<void> setPreventsDisplaySleepDuringVideoPlayback(
    int playerId,
    bool preventsDisplaySleepDuringVideoPlayback,
  ) async {}

  @override
  Future<List<VideoAudioTrack>> getAudioTracks(int playerId) async =>
      const <VideoAudioTrack>[];

  @override
  Future<void> selectAudioTrack(int playerId, String trackId) async {}

  @override
  Future<List<VideoTrack>> getVideoTracks(int playerId) async =>
      const <VideoTrack>[];

  @override
  Future<void> selectVideoTrack(int playerId, VideoTrack? track) async {}

  Future<void> setMpvProperty(int playerId, String name, String value) async {
    await _channel.invokeMethod<void>('setProperty', {
      'playerId': playerId,
      'name': name,
      'value': value,
    });
  }
}
