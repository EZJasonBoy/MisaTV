import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/models/viewer_identity.dart';
import 'package:kniephos/services/content_filter.dart';
import 'package:kniephos/services/download/download_identity.dart';
import 'package:kniephos/services/media/local_media_scan_source.dart';
import 'package:kniephos/services/media/media_library_index.dart';
import 'package:kniephos/services/media/media_library_service.dart';
import 'package:kniephos/services/player/player_assistant_prefs.dart';
import 'package:kniephos/ui/pages/media_library_index_page.dart';
import 'package:kniephos/ui/pages/player_page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import '../misa_06_02/support.dart' show buildTestApp;

class _Video extends VideoPlayerPlatform {
  DataSource? source;
  // 在测试时钟所在的 Zone 完成取消，让切集时的 dispose 可以正常结束。
  var events = StreamController<VideoEvent>(onCancel: () async {});
  @override
  Future<void> init() async {}
  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    if (events.isClosed) {
      events = StreamController<VideoEvent>(onCancel: () async {});
    }
    source = options.dataSource;
    return 1;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => events.stream;
  @override
  Future<void> dispose(int playerId) async => unawaited(events.close());
  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<void> play(int playerId) async {}
  @override
  Future<void> pause(int playerId) async {}
  @override
  Future<void> seekTo(int playerId, Duration position) async {}
  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;
  @override
  Widget buildViewWithOptions(VideoViewOptions options) => const SizedBox();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('本地单片、完整季集和信息不全的剧集不混淆', () {
    expect(buildEpisodeToken(0, 0), kMovieEpisodeToken);
    expect(buildEpisodeToken(1, 2), 'S01E02');
    expect(buildEpisodeToken(1, 0), isEmpty);
    expect(buildEpisodeToken(0, 2), isEmpty);
  });

  for (final mode in ['同目录连播', '首次播放', '旧索引续播', '文件移除', '儿童档案', '内容过滤']) {
    testWidgets('本地目录扫描 → 私人媒体库 → $mode', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);
      const window = MethodChannel('window_manager');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(window, (call) async => false);
      addTearDown(() => messenger.setMockMethodCallHandler(window, null));
      final previous = VideoPlayerPlatform.instance;
      final video = _Video();
      VideoPlayerPlatform.instance = video;
      addTearDown(() => VideoPlayerPlatform.instance = previous);
      final app = await buildTestApp();
      final dir = Directory.systemTemp.createTempSync('misatv-movie-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/测试电影.2024.mp4')
        ..writeAsBytesSync([1, 2, 3]);
      if (mode == '同目录连播') {
        for (final name in ['片段10.mp4', '片段2.mp4', '其他/片段5.mp4']) {
          File('${dir.path}/$name')
            ..createSync(recursive: true)
            ..writeAsBytesSync([1, 2, 3]);
        }
      }
      final repo = MediaLibraryRepository(app.store);
      final controller = MediaLibraryController(
        repository: repo,
        libraryId: 'local',
        memberProvider: () => app.activeViewerMember,
        directoriesProvider: () => app.localMedia.dirs,
        sourceFactory: (path, {authorized}) =>
            LocalDirectoryScanSource(path, authorized: authorized),
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await app.localMedia.addDir(dir.path);
        await controller.load();
        await controller.scan();
      });
      final entry = controller.entries.singleWhere(
        (e) => e.path.endsWith('测试电影.2024.mp4'),
      );
      if (mode == '同目录连播') {
        expect(controller.folders.length, 2);
        final files = controller.playlistFor(entry);
        expect(files.map(MediaLibraryController.fileName), [
          '测试电影.2024.mp4',
          '片段2.mp4',
          '片段10.mp4',
        ]);
        await controller.togglePlaylist(files[1]);
        await controller.load();
        expect(controller.playlistFor(entry).map((e) => e.resourceRef), [
          files.first.resourceRef,
          files.last.resourceRef,
        ]);
        expect(controller.playlistFor(files[1]), hasLength(1));
        await controller.togglePlaylist(files[1]);
      }
      expect(entry.episodeToken, kMovieEpisodeToken);
      expect(controller.playBlockedReason(entry), isEmpty);
      expect(
        controller.playBlockedReason(entry.copyWith(rootKey: 'other')),
        isNotEmpty,
      );
      if (mode == '旧索引续播') {
        final old = controller.index!.toJson();
        (old['entries'] as List).single['episodeToken'] = '';
        await app.store.writeRawMeta(
          MediaLibraryRepository.indexKey,
          jsonEncode(old),
        );
        await EpisodeWatchStateStore(
          app.store,
          viewerId: app.activeViewerId,
        ).recordProgress(
          key: '${entry.workId}|$kMovieEpisodeToken|v${entry.versionId}',
          positionMs: 125000,
          durationMs: 600000,
          incognito: false,
        );
      }
      if (mode == '内容过滤') {
        app.contentFilter = const ContentFilterSettings(
          enabled: true,
          keywords: ['测试电影'],
        );
      }
      if (mode == '儿童档案') {
        await app.createViewerMember(
          id: 'child',
          displayName: '儿童',
          kind: ViewerKind.child,
          maxRating: 10,
        );
        await app.switchViewerMember(const ViewerId('child'));
      }
      await tester.pumpWidget(
        AppScope(
          state: app,
          child: const MaterialApp(home: MediaLibraryIndexPage()),
        ),
      );
      await tester.pumpAndSettle();
      final button = find.byKey(Key('media-play-${entry.resourceRef}'));
      if (mode == '儿童档案') {
        expect(button, findsNothing);
        expect(video.source, isNull);
        return;
      }
      if (mode == '文件移除') file.deleteSync();
      await tester.ensureVisible(button);
      await tester.tap(button);
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      if (mode == '文件移除' || mode == '内容过滤') {
        expect(find.byType(SnackBar), findsOneWidget);
        expect(find.byType(PlayerPage), findsNothing);
        expect(video.source, isNull);
      } else {
        final page = tester.widget<PlayerPage>(find.byType(PlayerPage));
        if (mode == '同目录连播') {
          final list = page.session.localPlaylist;
          expect(list, hasLength(3));
          expect(list.last.workKey, isNot(list.first.workKey));
          expect(list.last.canPlay(), isTrue);
          expect(controller.index!.roots, isNotEmpty);
          await controller.renameWork(entry.workId, '改名');
          await controller.resetIndex();
          await controller.load();
          expect(controller.index!.roots, isEmpty);
          expect(controller.index!.entries, isEmpty);
          expect(controller.index!.corrections, isEmpty);
          expect(file.existsSync(), isTrue);
          expect(app.localMedia.dirs, contains(dir.path));
        }
        expect(page.session.progressEpisodeToken, kMovieEpisodeToken);
        expect(page.session.progressWorkKey, entry.workId);
        expect(page.session.startPositionMs, mode == '旧索引续播' ? 125000 : 0);
        expect(video.source?.sourceType, DataSourceType.file);
        expect(
          Uri.parse(video.source!.uri!).pathSegments.last,
          '测试电影.2024.mp4',
        );
        video.events.add(
          VideoEvent(
            eventType: VideoEventType.initialized,
            duration: const Duration(minutes: 10),
            size: const Size(640, 360),
          ),
        );
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        if (mode == '同目录连播') {
          await tester.tap(find.byTooltip('下一集').first);
          for (var i = 0; i < 22; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          expect(Uri.parse(video.source!.uri!).pathSegments.last, '片段2.mp4');
          video.events.add(
            VideoEvent(
              eventType: VideoEventType.initialized,
              duration: const Duration(minutes: 5),
              size: const Size(640, 360),
            ),
          );
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          video.events.add(VideoEvent(eventType: VideoEventType.completed));
          for (var i = 0; i < 72; i++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(Uri.parse(video.source!.uri!).pathSegments.last, '片段10.mp4');
          final last = page.session.localPlaylist.last;
          File(last.episode.url).deleteSync();
          expect(last.canPlay(), isFalse);
          video.events.add(
            VideoEvent(
              eventType: VideoEventType.initialized,
              duration: const Duration(minutes: 5),
              size: const Size(640, 360),
            ),
          );
          await tester.pump(const Duration(milliseconds: 300));
        }
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 26));
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }
}
