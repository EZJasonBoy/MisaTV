// Linux CI only. Exercise the real GTK plugin with a local synthetic file.
import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:kniephos/core/platform/player_engine.dart';
import 'package:kniephos/services/player/external_players.dart';
import 'package:video_player/video_player.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  setupPlayerEngine();
  final file = File(args.single);
  final player = VideoPlayerController.file(file);
  runApp(Center(child: VideoPlayer(player)));
  try {
    await player.initialize().timeout(const Duration(seconds: 12));
    attachPlayerMetadata(player);
    if (player.value.size != const Size(320, 180)) {
      throw StateError('Unexpected video size: ${player.value.size}');
    }
    await player.play();
    await Future<void>.delayed(const Duration(milliseconds: 900));
    if ((await player.position ?? Duration.zero) <= Duration.zero) {
      throw StateError('Playback did not start');
    }
    final second = VideoPlayerController.file(file);
    await second.initialize().timeout(const Duration(seconds: 12));
    await player.dispose();
    await second.seekTo(const Duration(seconds: 1));
    await second.play();
    await Future<void>.delayed(const Duration(milliseconds: 800));
    if ((await second.position ?? Duration.zero) < const Duration(seconds: 1)) {
      throw StateError('Second player lost its position');
    }
    await second.dispose();
    final missing = VideoPlayerController.file(File('${file.path}.missing'));
    try {
      await missing.initialize().timeout(const Duration(seconds: 8));
      throw StateError('Missing file reported as initialized');
    } catch (_) {
      if (!missing.value.hasError) rethrow;
    } finally {
      await missing.dispose();
    }
    stdout.writeln('Linux libmpv playback checks passed');
    await checkExternalPlayer(file);
    exit(0);
  } catch (error, stack) {
    stderr.writeln('$error\n$stack');
    exit(1);
  }
}

Future<void> checkExternalPlayer(File file) async {
  final mpv = systemMpvPath();
  if (mpv == null) throw StateError('System mpv not found');
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final bytes = await file.readAsBytes();
  final requested = Completer<void>();
  server.listen((req) async {
    req.response.headers.contentType = ContentType('video', 'mp4');
    req.response.contentLength = bytes.length;
    req.response.add(bytes);
    await req.response.close();
    if (!requested.isCompleted) requested.complete();
  });
  try {
    final url = 'http://127.0.0.1:${server.port}/sample.mp4';
    await startExternalPlayerProcess(mpv, [
      '--no-config',
      '--vo=null',
      '--ao=null',
      '--frames=8',
      url,
    ]);
    await requested.future.timeout(const Duration(seconds: 8));
    try {
      await startExternalPlayerProcess(mpv, ['--misa-invalid-option', url]);
    } on StateError {
      stdout.writeln(
        'System mpv opened the sample and reported launch failure correctly',
      );
      return;
    }
    throw StateError('mpv startup failure was missed');
  } finally {
    await server.close(force: true);
  }
}
