import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Texture, Widget;
import 'package:video_player/video_player.dart' show VideoPlayerController;
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

/// Player IDs are independent of texture handles. A late message after a
/// dispose must never be delivered to a new user of the same texture address.
class _Session {
  final events = StreamController<VideoEvent>();
  int? texture;
  bool initialized = false;
  Size size = Size.zero;
  Duration duration = Duration.zero;
  VideoPlayerController? controller;

  // video_player 2.14 only accepts one initialized event. Publish later
  // dimension/duration changes on the current controller without reopening it.
  void syncMetadata() {
    final active = controller;
    if (active == null || !active.value.isInitialized) return;
    if (active.value.size != size || active.value.duration != duration) {
      active.value = active.value.copyWith(size: size, duration: duration);
    }
  }
}

class LibMpvVideoPlayerPlatform extends VideoPlayerPlatform {
  static const _channel = MethodChannel('misa/libmpv');
  final _sessions = <int, _Session>{};
  int _nextId = DateTime.now().microsecondsSinceEpoch;
  bool _ready = false;

  @override
  Future<void> init() async {
    if (_ready) return;
    _ready = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'event') throw MissingPluginException();
      _onNativeEvent(call.arguments);
    });
  }

  void attach(VideoPlayerController controller) {
    // video_player 2.14 has no resize event or public controller-to-session
    // lookup. Isolate the ID read here, and check ownership before updating.
    // ignore: invalid_use_of_visible_for_testing_member
    final session = _sessions[controller.playerId];
    if (session == null) return;
    session.controller = controller;
    session.syncMetadata();
  }

  void _onNativeEvent(dynamic raw) {
    if (raw is! Map) return;
    final session = _sessions[raw['playerId']];
    if (session == null) return;
    final events = session.events;
    switch (raw['type']) {
      case 'initialized':
      case 'metadata':
        session.size = Size(
          (raw['width'] as int).toDouble(),
          (raw['height'] as int).toDouble(),
        );
        session.duration = Duration(milliseconds: raw['duration'] as int);
        if (session.initialized) {
          session.syncMetadata();
          return;
        }
        if (raw['type'] != 'initialized') return;
        session.initialized = true;
        events.add(
          VideoEvent(
            eventType: VideoEventType.initialized,
            size: session.size,
            duration: session.duration,
          ),
        );
      case 'paused':
      case 'playing':
        events.add(
          VideoEvent(
            eventType: VideoEventType.isPlayingStateUpdate,
            isPlaying: raw['type'] == 'playing',
          ),
        );
      case 'bufferingStart':
      case 'bufferingEnd':
        events.add(
          VideoEvent(
            eventType: raw['type'] == 'bufferingStart'
                ? VideoEventType.bufferingStart
                : VideoEventType.bufferingEnd,
          ),
        );
      case 'completed':
        events.add(VideoEvent(eventType: VideoEventType.completed));
      case 'error':
        events.addError(
          PlatformException(
            code: 'VideoError',
            message: 'libmpv 播放失败（错误码 ${raw['code']}）',
          ),
        );
    }
  }

  @override
  Future<int> create(DataSource dataSource) async {
    await init();
    var uri = dataSource.uri ?? '';
    if (dataSource.sourceType == DataSourceType.asset) {
      final key = dataSource.package == null
          ? dataSource.asset!
          : 'packages/${dataSource.package}/${dataSource.asset}';
      uri = File(Platform.resolvedExecutable).parent.uri
          .resolve('data/flutter_assets/$key')
          .toFilePath();
    } else if (dataSource.sourceType == DataSourceType.file &&
        uri.startsWith('file:')) {
      uri = Uri.parse(uri).toFilePath();
    }
    if (uri.isEmpty) throw ArgumentError('libmpv: empty data source URI');
    final id = ++_nextId;
    final session = _sessions[id] = _Session();
    try {
      session.texture = await _channel.invokeMethod<int>('create', {
        'playerId': id,
        'uri': uri,
        'headers': dataSource.httpHeaders,
      });
      if (session.texture == null) throw PlatformException(code: 'VideoError');
      return id;
    } catch (_) {
      _sessions.remove(id);
      unawaited(session.events.close());
      rethrow;
    }
  }

  @override
  Future<void> dispose(int playerId) async {
    final session = _sessions.remove(playerId);
    if (session == null) return;
    session.controller = null;
    unawaited(session.events.close());
    await _channel.invokeMethod<void>('dispose', {'playerId': playerId});
  }

  @override
  Widget buildView(int playerId) =>
      Texture(textureId: _sessions[playerId]!.texture!);

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) =>
      _sessions[playerId]!.events.stream;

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
}
