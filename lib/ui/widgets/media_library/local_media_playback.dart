// 媒体库本机条目播放：统一走 A 的持久化播放入口，并在异步解析后复核权限。
import 'package:flutter/widgets.dart';

import '../../../models/vod.dart';
import '../../../services/playback/playback_progress.dart';
import '../../pages/player_page.dart';
import '../../../services/media/media_library_index.dart';
import '../../../services/media/media_library_service.dart';
import '../../../services/playback/persistent_playback.dart';
import '../../../state/app_state.dart';
import '../../persistent_playback.dart';

/// 返回空串表示已打开播放器；否则是给用户看的原因。
Future<String> playLocalMediaEntry(
  BuildContext context,
  AppState app,
  MediaLibraryController controller,
  LocalMediaEntry entry,
) async {
  final blocked = controller.playBlockedReason(entry);
  if (blocked.isNotEmpty) return blocked;
  if (controller.memberId != app.activeViewerId.value) return '档案已切换，请重新选择';
  if (entry.episodeToken.isEmpty) return '无法确认季集编号，请先修正条目信息';
  // 旧历史不含版本标识。新支持的单片及多版本资源仅按成员和版本读取持久化进度。
  final resume =
      controller.incognito ||
          entry.isMovie ||
          controller.entries.any(
            (other) =>
                other.workId == entry.workId &&
                other.episodeToken == entry.episodeToken &&
                other.versionId != entry.versionId,
          )
      ? null
      : resolveMediaLibraryResume(
          app.history,
          workId: entry.workId,
          episodeToken: entry.episodeToken,
        );
  final started = DateTime.now().millisecondsSinceEpoch;
  final intent = buildMediaPlaybackIntent(
    entry: entry,
    libraryId: controller.libraryId,
    memberId: app.activeViewerId.value,
    requestId: 'media-$started-${entry.resourceRef}',
    launchedAtMs: started,
    allowRecord: !controller.incognito,
    startPositionMs: resume?.positionMs ?? 0,
    expectedDurationMs: resume?.durationMs,
  );
  final request = PersistentPlaybackRequest(
    requestId: intent.requestId,
    memberId: intent.memberId,
    scopeKind: intent.scopeKind,
    mediaScopeId: intent.mediaScopeId,
    workId: intent.workId,
    episodeToken: intent.episodeToken,
    versionId: intent.versionId,
    sourceKind: PersistentPlaybackSource.mediaLibrary,
    resourceRef: intent.resourceRef,
    startPositionMs: intent.startPositionMs,
    allowRecord: intent.allowRecord,
    allowReport: false,
    launchedAtMs: intent.launchedAtMs,
    expectedDurationMs: intent.expectedDurationMs,
  );
  bool allowed(LocalMediaEntry item) =>
      request.memberId == app.activeViewerId.value &&
      controller.memberId == request.memberId &&
      app.allowsPersistentScope(
        scopeKind: request.scopeKind,
        mediaScopeId: request.mediaScopeId,
        workId: item.workId,
        resourceRef: item.resourceRef,
      ) &&
      ((!app.familyRestrictedActive && !app.contentFilter.enabled) ||
          item.title.trim().isNotEmpty) &&
      app.familyAllowsVod(
        VodItem(id: item.workId, name: item.title, sourceKey: 'media'),
        surface: 'history',
      );
  final playlist = <LocalPlaylistItem>[];
  for (final item in controller.playlistFor(entry).where(allowed)) {
    final key = playbackProgressKey(
      query: PlaybackProgressQuery(
        memberId: request.memberId,
        scopeKind: request.scopeKind,
        mediaScopeId: request.mediaScopeId,
        workId: item.workId,
        episodeToken: item.episodeToken,
        versionId: item.versionId,
      ),
    );
    playlist.add((
      title: item.title,
      workId: item.workId,
      workKey: key.workKey,
      token: key.token,
      versionId: item.versionId,
      episode: Episode(
        name: MediaLibraryController.fileName(item),
        url: item.path,
      ),
      canPlay: () =>
          allowed(item) && controller.playBlockedReason(item).isEmpty,
    ));
  }
  final result = await openPersistentPlayback(
    context,
    app,
    request,
    localPlaylist: playlist,
    resolveResource: (req) async {
      // 异步解析后再复核：成员切换、目录撤权或文件被移动都拒绝。
      final check = controller.playBlockedReason(entry);
      if (check.isNotEmpty) return null;
      return PersistentPlaybackResource(
        localPath: entry.path,
        workTitle: entry.title,
        episodeLabel: entry.isMovie ? '正片' : entry.episodeToken,
        sourceKey: 'media',
        vodId: entry.workId,
        versionId: entry.versionId,
      );
    },
  );
  if (result.opened) return '';
  return result.message.isEmpty ? '无法播放该条目' : result.message;
}
