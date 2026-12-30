import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/core/platform/libmpv_player_io.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('misa/libmpv');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  test('libmpv 每个实例仅初始化一次，原始尺寸变化和旧事件不会干扰其他实例', () async {
    final previous = VideoPlayerPlatform.instance;
    final platform = LibMpvVideoPlayerPlatform();
    VideoPlayerPlatform.instance = platform;
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      channel.setMethodCallHandler(null);
      VideoPlayerPlatform.instance = previous;
    });
    final ids = <int>[];
    Future<void> send(int id, String type, int width) async {
      final message = channel.codec.encodeMethodCall(
        MethodCall('event', {
          'playerId': id,
          'type': type,
          'width': width,
          'height': width * 9 ~/ 16,
          'duration': 60000,
          'code': -13,
        }),
      );
      await messenger.handlePlatformMessage(channel.name, message, (_) {});
      await Future<void>.delayed(Duration.zero);
    }

    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'create') {
        final id = call.arguments['playerId'] as int;
        ids.add(id);
        // Native events can arrive before the create response.
        await send(id, 'initialized', 3840);
        return 111 + ids.length;
      }
      return null;
    });
    Future<VideoPlayerController> open() async {
      final c = VideoPlayerController.networkUrl(
        Uri.parse('https://example.invalid/fixture.mp4'),
      );
      await c.initialize().timeout(const Duration(seconds: 3));
      platform.attach(c);
      return c;
    }

    final first = await open();
    expect(first.value.size, const Size(3840, 2160));
    await send(ids.first, 'initialized', 3840);
    await send(ids.first, 'metadata', 1280);
    expect(first.value.size, const Size(1280, 720));
    final second = await open();
    await first.dispose();
    await send(ids.first, 'error', 0);
    expect(second.value.hasError, isFalse);
    expect(second.value.size, const Size(3840, 2160));
    await send(ids.last, 'error', 0);
    expect(second.value.hasError, isTrue);
    expect(second.value.isCompleted, isFalse);
    await second.dispose();
  });
}
