import '../../core/logging/app_log.dart';
import '../../core/logging/log_redact.dart';
import '../../models/site_config.dart';
import '../../models/user_data.dart';
import '../../models/vod.dart';
import '../../state/app_state.dart';
import '../services/mpv_extension.dart';
import '../services/play_page_unwrap.dart';
import '../services/player/external_players.dart';
import '../services/player/history_playlist.dart';
import '../services/relay/local_relay.dart';

PlayResult restoreHistoryPlaybackHeaders(PlayResult play, HistoryItem history) {
  final old = Uri.tryParse(history.url);
  final fresh = Uri.tryParse(play.url);
  if (old == null ||
      fresh == null ||
      !['http', 'https'].contains(old.scheme) ||
      fresh.scheme != old.scheme ||
      old.host.isEmpty ||
      fresh.host != old.host ||
      fresh.port != old.port ||
      play.guest ||
      LocalRelay.instance.isRelayUrl(play.url)) {
    return play;
  }
  final headers = Map.of(play.headers);
  final names = headers.keys.map((k) => k.toLowerCase()).toSet();
  for (final entry in history.headers.entries) {
    final name = entry.key.toLowerCase();
    if (!const {'origin', 'referer', 'user-agent'}.contains(name) ||
        entry.value.trim().isEmpty ||
        entry.value.contains(RegExp(r'[\r\n]')) ||
        !names.add(name)) {
      continue;
    }
    headers[entry.key] = entry.value;
  }
  if (headers.length == play.headers.length) return play;
  return PlayResult(
    url: play.url,
    headers: headers,
    flag: play.flag,
    parse: play.parse,
    playUrl: play.playUrl,
    message: play.message,
    webMediaKind: play.webMediaKind,
    externalLink: play.externalLink,
    qualityLabel: play.qualityLabel,
    alternatives: play.alternatives,
    sidecars: play.sidecars,
  );
}

/// 把播放地址交给「默认播放器」的统一入口。
///
/// 之前这段逻辑只写在详情页（`_tryDefaultExternalPlayer`），于是**从历史页、
/// 收藏页、raw_play 进入播放时完全绕过它** —— 无论设置里选了 PotPlayer 还是
/// MPV，那些入口一律开内置播放器。用户看到的就是「设置不生效」。
///
/// 现在抽出来放在 `openVodPlayer` 里统一调用，所有入口行为一致。
///
/// 约定：返回 true 表示已经交给外部播放器（调用方不要再开内置），
/// false 表示应该继续走内置播放器。
class DefaultExternalPlayer {
  const DefaultExternalPlayer._();

  /// 尝试用设置里的默认播放器打开 [play]。
  ///
  /// [onMessage] 用于向用户提示进度 / 失败原因（可空，例如无 UI 的批处理场景）。
  /// [isAlive] 让调用方能在异步等待后判断界面是否还在（避免 setState 到已销毁的页面）。
  static Future<bool> tryOpen({
    required AppState app,
    required SourceBean site,
    required VodDetail detail,
    required String flag,
    required int index,
    int? historyEpisodeIndex,
    Future<VodDetail?> Function()? loadFullDetail,
    required List<Episode> episodes,
    required PlayResult play,
    required int startMs,
    bool ephemeral = false,
    bool legacyDirectUrl = false,
    void Function()? onLaunched,
    MpvExtension? mpv,
    String? Function() findSystemMpv = systemMpvPath,
    Future<void> Function(String, List<String>) startProcess =
        startExternalPlayerProcess,
    void Function(String message)? onMessage,
    bool Function()? isAlive,
  }) async {
    final setting = app.playerSettings.defaultPlayer;
    // 外部播放器「点了没反应」时日志是唯一排查依据：把每一步决策都记下来，
    // 排查时直接搜 `[external]`。
    final normalized = normalizeDefaultPlayer(setting);
    AppLog.i(
      'external',
      '默认播放器设置=$setting 归一化=$normalized '
          '自定义路径=${app.playerSettings.defaultCustomPlayerPathValue}',
    );
    if (normalized == kDefaultPlayerBuiltin) {
      AppLog.i('external', '设置为内置播放器，跳过外部播放器');
      return false;
    }
    final serverMedia = detail.sourceKey.startsWith('media:');
    if (serverMedia) {
      if (index < 0 || index >= episodes.length) return false;
      try {
        play = await app.mediaServers.resolveEpisode(
          detail.sourceKey,
          episodes[index].url,
        );
      } catch (_) {
        onMessage?.call('媒体服务器取流失败，改用内置播放器');
        return false;
      }
    }
    // 未解析的播放页需要内置页面的嗅探/交互，不能直接当作视频交给 MPV。
    if (!play.playable ||
        play.parse != 0 ||
        looksLikeImageMediaUrl(play.url) ||
        !(isAlive?.call() ?? true)) {
      return false;
    }

    final viewer = app.activeViewerId;
    final private = ephemeral || app.playerSettings.incognito;
    final resource = '${detail.sourceKey}|${detail.id}';
    final isMpv = normalized == kDefaultPlayerYaozhiMpv;
    final systemMpv = normalized == kDefaultPlayerSystemMpv;
    final customPath = systemMpv
        ? (findSystemMpv() ?? '')
        : defaultCustomPlayerPath(normalized);
    final kind = isMpv ? 'mpv' : externalPlayerKind(customPath);
    final service = app.externalPlaylist;
    if (loadFullDetail != null &&
        !serverMedia &&
        index >= 0 &&
        index < episodes.length) {
      final old = episodes[index];
      // 旧直链的鉴权字段不带到新 CDN。只在同一集、同源且重新取链缺头时，
      // 继承历史记录中的普通播放头，取链返回的新值优先。
      final history = app.historyFor(detail.sourceKey, detail.id);
      if (!legacyDirectUrl &&
          !private &&
          !play.guest &&
          history != null &&
          history.flag == flag &&
          history.rawUrl == old.url) {
        play = restoreHistoryPlaybackHeaders(play, history);
      }
      if (service != null && useExternalPlaylist(kind, 2, startMs ~/ 1000)) {
        onMessage?.call('正在补全历史选集…');
        try {
          final full = await loadFullDetail().timeout(
            const Duration(seconds: 6),
          );
          if (!(isAlive?.call() ?? true)) return false;
          if (full != null &&
              (full.sourceKey.isEmpty || full.sourceKey == detail.sourceKey)) {
            final match = locateHistoryEpisode(
              full,
              flag: flag,
              name: old.name,
              rawUrl: legacyDirectUrl ? '' : old.url,
              historyIndex: null,
            );
            if (match != null) {
              flag = match.flag;
              index = match.index;
              episodes = full.episodeList(flag);
              historyEpisodeIndex = index;
              legacyDirectUrl = false;
              AppLog.i(
                'external',
                '历史续播已补全选集 ${episodes.length} 集 current=$index',
              );
            }
          }
        } catch (e) {
          AppLog.w('external', '历史选集补全失败，保留当前集 ${e.runtimeType}');
        }
        if (!(isAlive?.call() ?? true)) return false;
      }
    }
    final rawName = index >= 0 && index < episodes.length
        ? episodes[index].name.trim()
        : '';
    final episodeKey = rawName.isEmpty ? '第${index + 1}集' : rawName;
    // 全局无痕模式与内置播放器的临时会话一致：不套用跳过片头片尾。
    final skip = private ? null : app.skipFor(resource, episodeKey);
    final effectiveStart = startMs > 0 ? startMs : (skip?.intro ?? 0) * 1000;
    final seconds = effectiveStart ~/ 1000;
    final source = app.preparePlay(play, forceRelay: true, forYaozhi: isMpv);
    if (serverMedia && source.headers.isNotEmpty) return false;
    AppLog.i(
      'external',
      '准备交给外部播放器 playable=${play.playable} '
          'url=${redactUrl(play.url)} → 中继后=${redactUrl(source.url)} '
          '上游头数量=${play.headers.length} 中继=${LocalRelay.instance.isRelayUrl(source.url)}',
    );

    // PotPlayer 等外部播放器打开 `/chunk` 会并发多条探针，先做一次预热，
    // 避免壳内取流服务在会话登记前后互相覆盖，最终一直加载。
    if (play.url.contains('/chunk') && play.url.contains('127.0.0.1')) {
      onMessage?.call('正在准备取流地址…');
    }
    final warmed = await app.sourceService.jar.warmUpLocalPlayUrl(play.url);
    AppLog.i('external', '壳内取流预热=${warmed ? '成功/不需要' : '失败'}');
    if (!warmed) {
      onMessage?.call('取流地址准备失败，已改用内置播放器');
      return false;
    }

    if (systemMpv && customPath.isEmpty) {
      onMessage?.call('未找到系统 mpv，已改用内置播放器');
      return false;
    }
    final handoffUrl = isMpv ? source.url : externalMediaUrl(source);
    if (handoffUrl == null) return false;
    final seekArgs = externalSeekArgs(kind, seconds);
    var playerName = isMpv
        ? 'Yaozhi MPV'
        : externalPlayerDisplayName(customPath);

    final playlistUrl = isMpv ? externalMediaUrl(source) : handoffUrl;
    final playlist =
        service == null ||
            !useExternalPlaylist(kind, episodes.length, seconds) ||
            serverMedia ||
            playlistUrl == null
        ? null
        : await service.createPlaylist(
            site: site,
            flag: flag,
            episodes: episodes,
            currentIndex: index,
            currentUrl: playlistUrl,
            forYaozhi: isMpv,
          );
    final playlistLabel = playlist ?? '未生成（单集或中继未就绪）';
    AppLog.i(
      'external',
      '选集列表=$playlistLabel 集数=${episodes.length} 起播秒=$seconds',
    );

    if (!(isAlive?.call() ?? true)) return false;
    try {
      if (isMpv) {
        final player = mpv ?? MpvExtension.instance;
        final exe = await player.executablePath;
        AppLog.i('external', 'MPV 可执行文件=$exe');
        if (exe.isEmpty) {
          AppLog.w('external', 'MPV 未安装（executablePath 为空），回退内置播放器');
          onMessage?.call('Yaozhi MPV 未安装，已改用内置播放器');
          return false;
        }
        if (!(isAlive?.call() ?? true)) return false;
        // 主动重播同一集，解除上一次内置播放切换线路时留下的拦截。
        LocalRelay.instance.revivePlayTarget(play.url);
        onMessage?.call('正在等待 Yaozhi MPV 播放窗口…');
        await player.open(
          playlist ?? source.url,
          playlist: playlist != null,
          headers: playlist == null ? source.headers : const {},
          startSeconds: playlist == null ? seconds : 0,
          isCurrent: isAlive,
        );
        AppLog.i('external', 'MPV 窗口已显示');
      } else {
        if (customPath.isEmpty) {
          AppLog.w('external', '自定义播放器路径为空，回退内置播放器');
          return false;
        }
        if (!externalPlayerExists(customPath)) {
          AppLog.w('external', '自定义播放器文件不存在：$customPath，回退内置播放器');
          onMessage?.call('默认第三方播放器文件不存在，已改用内置播放器');
          return false;
        }
        for (final entry in app.playerSettings.externalPlayers) {
          if (entry.path.trim().toLowerCase() == customPath.toLowerCase()) {
            final name = entry.name.trim();
            playerName = name.isEmpty
                ? externalPlayerDisplayName(entry.path)
                : name;
            break;
          }
        }
        if (!(isAlive?.call() ?? true)) return false;
        LocalRelay.instance.revivePlayTarget(play.url);
        final destination =
            playlist ??
            (kind == 'wmp' || kind == 'potplayer'
                ? LocalRelay.instance.externalPlaybackUrl(handoffUrl)
                : handoffUrl);
        AppLog.i(
          'external',
          '启动 $kind 参数=${seekArgs.join(' ')} ${playlist == null ? '<媒体地址>' : '<本地M3U>'}',
        );
        await startProcess(customPath, [...seekArgs, destination]);
        AppLog.i('external', '$playerName 已拉起');
      }
    } on MpvException catch (e) {
      AppLog.w('external', e.message);
      if (isAlive?.call() ?? true) {
        onMessage?.call('${e.message}，已改用内置播放器');
      }
      return false;
    } catch (e) {
      AppLog.e('external', '启动 $playerName 失败 ${e.runtimeType}');
      onMessage?.call('启动 $playerName 失败，已改用内置播放器');
      return false;
    }

    // 播放器已经拉起，历史记录失败不能再回退内置（否则会同时出现两个播放器）。
    onLaunched?.call();
    app.sourceService.jar.holdPlaybackForExternal();
    AppLog.i('external', '外部播放器流程完成 player=$playerName，不再进入内置播放器');
    if (private || app.playerSettings.incognito) {
      // 全局无痕模式：外部播放器同样不写观看历史。
      onMessage?.call('已在 $playerName 中打开（无痕模式，未记录历史）');
      return true;
    }
    try {
      await app.recordHistory(
        detail: detail,
        site: site,
        flag: flag,
        episodeName: episodeKey,
        episodeIndex: historyEpisodeIndex ?? index,
        totalEpisodes: episodes.length > 1 ? episodes.length : 0,
        url: play.url,
        rawUrl: legacyDirectUrl
            ? ''
            : index >= 0 && index < episodes.length
            ? episodes[index].url
            : play.url,
        headers: play.headers,
        positionMs: effectiveStart,
        viewerId: viewer,
      );
    } catch (_) {
      // 历史写入失败不影响本次外部播放
    }
    onMessage?.call('已在 $playerName 中打开');
    return true;
  }
}
