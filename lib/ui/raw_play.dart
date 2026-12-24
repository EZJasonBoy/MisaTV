import 'package:material_ui/material_ui.dart';

import '../app.dart';
import '../models/media_server.dart';
import '../models/site_config.dart';
import '../models/vod.dart';
import '../services/media/media_library_service.dart';
import '../services/player/media_server_item_identity.dart';
import 'open_player.dart';
import 'pages/player_page.dart';

/// 服务器历史只依赖当前成员的本地记录，不要求开启远端进度同步。
/// 独立播放窗口回传的记录可能没有 URL，旧记录也可能含过期的取流会话。
Future<void> openMediaServerHistory(
  BuildContext context, {
  required String sourceKey,
  required String itemId,
  bool fromStart = false,
}) async {
  final app = AppScope.of(context);
  void message(String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  final member = app.activeViewerMember;
  final settings = MediaLibraryRepository(app.store).loadSettings();
  if (!mediaLibraryAllowsMember(settings, member)) {
    message(mediaLibraryBlockedReason(settings, member));
    return;
  }
  final item = app.historyFor(sourceKey, itemId);
  if (item == null ||
      item.sourceKey != sourceKey ||
      item.vodId != itemId ||
      !app.familyAllowsHistory(item)) {
    message('当前档案找不到这条观看记录');
    return;
  }
  final server = sourceKey.startsWith('media:')
      ? app.mediaServers.byId(sourceKey.substring('media:'.length))
      : null;
  if (server == null) {
    message('原媒体服务器已移除，请到媒体库重新选择');
    return;
  }
  final url = app.mediaServers.streamUrl(
    server,
    MediaItem(id: itemId, name: item.name),
  );
  if (itemId.isEmpty || mediaServerItemIdFromUrl(url) != itemId) {
    message('媒体条目标识无效，请到媒体库重新选择');
    return;
  }
  await openRawPlayback(
    context,
    title: item.name,
    subtitle: '${server.kind.label} · ${server.name}',
    episodes: [
      Episode(
        name: item.episodeName.isEmpty ? '正片' : item.episodeName,
        url: url,
      ),
    ],
    sourceKey: sourceKey,
    flag: server.name,
    historyEpisodeIndex: item.episodeIndex,
    startPositionMs: fromStart || item.positionMs < 0 ? 0 : item.positionMs,
  );
}

/// 用内置播放器打开一组「外来直链」（WebDAV 目录里的文件 / 磁力流等）。
///
/// 这些地址不属于任何订阅源，所以造一个最小会话：剧名 = 列表标题，
/// 线路 = 目录（或磁力）名，每一集就是一条直链；播放/换集仍走既有播放器与历史记录。
Future<void> openRawPlayback(
  BuildContext context, {
  required String title,
  required String subtitle,
  required List<Episode> episodes,
  int initialIndex = 0,
  int? historyEpisodeIndex,
  String sourceKey = 'local',
  String flag = '本机',
  Map<String, String> headers = const {},
  int startPositionMs = 0,
  bool forceEmbedded = false,
  Future<PlayResult> Function(int index)? resolveEpisode,
  PlayerPlaybackSignalCallback? onPlaybackState,
}) async {
  if (episodes.isEmpty) return;
  final index = initialIndex.clamp(0, episodes.length - 1);
  // 需要可观察回执（手机推送）时必须内嵌，独立窗口跨隔离无法回调真实起播。
  final observable = onPlaybackState != null;
  if (observable) {
    onPlaybackState(PlayerPlaybackSignal.received, '已进入播放器');
  }
  // 媒体库服务器（sourceKey = `media:<serverId>`）：历史与进度必须落在
  // 服务器条目的真实 id 上，否则播放结束无法按条目写回进度。条目 id 取自
  // 播放地址 `/Videos/<itemId>/stream`；解析失败时退回旧的直链临时会话。
  final serverItemId = sourceKey.startsWith('media:')
      ? mediaServerItemIdFromUrl(episodes[index].url)
      : '';
  final persistent = serverItemId.isNotEmpty;
  final detail = VodDetail(
    id: persistent ? serverItemId : title,
    name: title,
    flags: [flag],
    episodes: {flag: episodes},
    sourceKey: sourceKey,
  );
  final site = SourceBean(key: sourceKey, name: subtitle, type: 0, api: '');
  final app = AppScope.of(context);
  await openVodPlayer(
    context,
    app,
    PlayerSession(
      detail: detail,
      site: site,
      flag: flag,
      episodeIndex: index,
      historyEpisodeIndex: historyEpisodeIndex,
      episodes: episodes,
      initialPlay: resolveEpisode == null
          ? PlayResult(url: episodes[index].url, headers: headers)
          : null,
      resolveEpisode: resolveEpisode,
      startPositionMs: startPositionMs,
      ephemeral: !persistent,
      onPlaybackState: onPlaybackState,
    ),
    forceEmbedded: forceEmbedded || observable || resolveEpisode != null,
  );
}
