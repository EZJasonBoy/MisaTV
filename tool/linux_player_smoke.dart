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
  final diagnostic = File('${file.path}.mpv.log');
  server.listen((req) async {
    // A player can probe the tail for the MP4 index before reading media.
    // Honor byte requests rather than always returning the entire file.
    final range = req.headers.value(HttpHeaders.rangeHeader);
    final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range ?? '');
    final start = match == null ? 0 : int.parse(match[1]!);
    final end = match == null
        ? bytes.length - 1
        : (int.tryParse(match[2]!) ?? bytes.length - 1).clamp(
            0,
            bytes.length - 1,
          );
    final response = req.response;
    response.headers.contentType = ContentType('video', 'mp4');
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (start > end) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes */${bytes.length}',
      );
    } else {
      if (match != null) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${bytes.length}',
        );
      }
      response.contentLength = end - start + 1;
      if (req.method == 'GET') {
        response.add(bytes.sublist(start, end + 1));
        if (!requested.isCompleted) requested.complete();
      }
    }
    try {
      await response.close();
    } on SocketException {
      // A probe can be abandoned once mpv has read enough.
    }
  });
  try {
    final url = 'http://127.0.0.1:${server.port}/sample.mp4';
    await startExternalPlayerProcess(mpv, [
      '--no-config',
      '--log-file=${diagnostic.path}',
      '--vo=x11',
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
  } catch (_) {
    // This tool only plays the generated loopback fixture. Do not print
    // general mpv logs, command arguments or request headers.
    stderr.writeln('Synthetic media requested: ${requested.isCompleted}');
    if (await diagnostic.exists()) {
      for (final line in await diagnostic.readAsLines()) {
        if ((line.contains('[e]') || line.contains('[f]')) &&
            !line.contains('://') &&
            !line.toLowerCase().contains('header')) {
          stderr.writeln(line);
        }
      }
    }
    rethrow;
  } finally {
    await server.close(force: true);
  }
}
