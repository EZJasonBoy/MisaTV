import '../../models/tv_assist_contract.dart';
import '../danmaku/danmaku.dart';

/// 每个播放器仅保留最近一轮选择。手机只能回传批次和序号，不能指定请求地址。
class TvAssistDanmaku {
  static int _nextBatch = 0;
  Object? _context;
  int _titlesBatch = 0;
  int _episodesBatch = 0;
  List<DanmakuAnime> _titles = const [];
  List<DanmakuCandidate> _episodes = const [];

  void clear() {
    _context = null;
    _titles = const [];
    _episodes = const [];
    _titlesBatch = _episodesBatch = 0;
  }

  static String _label(String value) {
    final label = value.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (label.contains('://') ||
        label.contains('\\') ||
        label.startsWith('/')) {
      return '未命名';
    }
    return label.length <= 120 ? label : '${label.substring(0, 119)}…';
  }

  Future<TvAssistActionOutcome> handle(
    TvAssistActionCommand command, {
    required DanmakuService service,
    required Object playback,
    required bool Function() stillPlaying,
    required void Function(DanmakuCandidate, List<DanmakuItem>) apply,
  }) async {
    final session = command.danmakuSession;
    final params = command.params;
    bool valid() => session != null && session.valid() && stillPlaying();
    TvAssistActionOutcome reject(String message) =>
        TvAssistActionOutcome.reject(
          reason: TvAssistRejectReason.targetUnavailable,
          message: message,
        );
    const stale = '播放内容或连接已变化，请重新搜索弹幕';
    if (session == null || !valid()) return reject(stale);
    final context = (session.scope, playback);
    if (params['step'] == 'search') {
      clear();
      final query = command.query ?? '';
      final titles = await service.searchTitles(query, season: seasonOf(query));
      if (!valid()) return reject(stale);
      if (titles.isEmpty) return reject('未找到作品，请换个片名或检查电视上的弹幕接口');
      _context = context;
      _titles = titles;
      _titlesBatch = ++_nextBatch;
      return TvAssistActionOutcome(
        executed: true,
        danmakuChoices: (
          batch: _titlesBatch,
          labels: [
            for (final a in titles)
              [
                _label(a.title),
                _label(a.sourceName),
                if (a.kind.isNotEmpty) _label(a.kind),
                if (a.episodeCount > 0) '共${a.episodeCount}集',
              ].join(' · '),
          ],
        ),
      );
    }
    final index = params['index'];
    final batch = params['batch'];
    if (context != _context || index is! int || index < 0) return reject(stale);
    if (params['step'] == 'episodes') {
      if (batch != _titlesBatch || index >= _titles.length) {
        return reject(stale);
      }
      _episodes = const [];
      _episodesBatch = 0;
      final episodes = await service.episodesFor(_titles[index]);
      if (!valid() || context != _context) return reject(stale);
      if (episodes.isEmpty) return reject('未找到剧集，请换一个作品或来源');
      _episodes = episodes;
      _episodesBatch = ++_nextBatch;
      return TvAssistActionOutcome(
        executed: true,
        danmakuChoices: (
          batch: _episodesBatch,
          labels: [for (final e in episodes) _label(danmakuEpisodeLabel(e))],
        ),
      );
    }
    if (params['step'] != 'apply' ||
        batch != _episodesBatch ||
        index >= _episodes.length) {
      return reject(stale);
    }
    final episode = _episodes[index];
    final items = await service.fetch(
      episode,
      timeout: const Duration(seconds: 20),
    );
    if (!valid() || context != _context) return reject(stale);
    if (items.isEmpty) return reject('未获取到弹幕，请选择其他剧集或来源');
    apply(episode, items);
    clear();
    return TvAssistActionOutcome.done(message: '电视已为本集加载 ${items.length} 条弹幕');
  }
}
