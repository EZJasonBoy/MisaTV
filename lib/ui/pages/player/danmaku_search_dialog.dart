import 'package:material_ui/material_ui.dart';

import '../../../services/danmaku/danmaku.dart';

typedef DanmakuSelection = ({
  DanmakuCandidate candidate,
  List<DanmakuItem> items,
});

/// 手动选择不受自动匹配展开数量和集号限制。仅在取到弹幕后返回选择。
class DanmakuSearchDialog extends StatefulWidget {
  const DanmakuSearchDialog({
    super.key,
    required this.service,
    required this.keyword,
    required this.episode,
    this.season,
    this.current,
  });

  final DanmakuService service;
  final String keyword;
  final String episode;
  final int? season;
  final DanmakuCandidate? current;

  @override
  State<DanmakuSearchDialog> createState() => _DanmakuSearchDialogState();
}

class _DanmakuSearchDialogState extends State<DanmakuSearchDialog> {
  late final _query = TextEditingController(text: widget.keyword);
  List<DanmakuAnime> _titles = const [];
  DanmakuAnime? _title;
  List<DanmakuCandidate> _episodes = const [];
  String _filter = '';
  String? _message;
  bool _loading = false;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    if (widget.keyword.trim().isNotEmpty) _search();
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final query = _query.text.trim();
    final request = ++_request;
    setState(() {
      _titles = const [];
      _loading = query.isNotEmpty;
      _message = _loading ? null : '请输入片名';
    });
    if (query.isEmpty) return;
    final titles = await widget.service.searchTitles(
      query,
      season: seasonOf(query) ?? widget.season,
    );
    if (!mounted || request != _request) return;
    setState(() {
      _loading = false;
      _titles = titles;
      if (titles.isEmpty) _message = '未找到作品，请换个片名或检查设置中的弹幕接口';
    });
  }

  void _editQuery(String _) {
    // 输入新片名后，不让上一轮结果出现在新关键词下。
    ++_request;
    setState(() {
      _titles = const [];
      _message = null;
      _loading = false;
    });
  }

  Future<void> _open(DanmakuAnime title) async {
    final request = ++_request;
    setState(() {
      _title = title;
      _filter = '';
      _loading = true;
      _message = null;
    });
    final episodes = await widget.service.episodesFor(title);
    if (!mounted || request != _request) return;
    setState(() {
      _loading = false;
      _episodes = episodes;
      if (episodes.isEmpty) _message = '没有可选剧集，请返回选择其他版本或来源';
    });
  }

  void _back() {
    ++_request;
    setState(() {
      _title = null;
      _episodes = const [];
      _message = null;
      _loading = false;
    });
  }

  Future<void> _select(DanmakuCandidate episode) async {
    final request = ++_request;
    setState(() {
      _loading = true;
      _message = null;
    });
    final items = await widget.service.fetch(
      episode,
      timeout: const Duration(seconds: 20),
    );
    if (!mounted ||
        request != _request ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    if (items.isEmpty) {
      setState(() {
        _loading = false;
        _message = '未获取到弹幕，请选择其他剧集或来源';
      });
      return;
    }
    Navigator.of(context)
        .pop<DanmakuSelection>((candidate: episode, items: items));
  }

  @override
  Widget build(BuildContext context) {
    final title = _title;
    final number = int.tryParse(_filter);
    final episodes = _filter.isEmpty
        ? _episodes
        : _episodes
              .where(
                (e) => number != null
                    ? epNumberOf(e) == number
                    : e.episodeTitle.toLowerCase().contains(
                        _filter.toLowerCase(),
                      ),
              )
              .toList();
    final theme = Theme.of(context);
    final message =
        _message ??
        (title != null && episodes.isEmpty && !_loading ? '没有符合条件的剧集' : null);
    final header = Column(
      children: [
        Row(
          children: [
            if (title != null)
              IconButton(
                tooltip: '返回作品列表',
                onPressed: _back,
                icon: const Icon(Icons.arrow_back_rounded),
              ),
            Expanded(
              child: Text(
                title == null ? '搜索弹幕' : '${title.title} · ${title.sourceName}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium,
              ),
            ),
            IconButton(
              tooltip: '关闭',
              onPressed: () => Navigator.of(context).pop(),
              icon: const Icon(Icons.close_rounded),
            ),
          ],
        ),
        if (title == null)
          TextField(
            key: const ValueKey('danmaku-query'),
            controller: _query,
            textInputAction: TextInputAction.search,
            onChanged: _editQuery,
            onSubmitted: (_) => _search(),
            decoration: InputDecoration(
              hintText: '输入片名或别名',
              suffixIcon: IconButton(
                tooltip: '搜索',
                onPressed: _search,
                icon: const Icon(Icons.search_rounded),
              ),
            ),
          )
        else if (_episodes.isNotEmpty)
          TextField(
            key: const ValueKey('danmaku-episode-filter'),
            onChanged: (v) => setState(() {
              _filter = v.trim();
              _message = null;
            }),
            decoration: InputDecoration(
              hintText: '按集数或标题筛选（正在播放第${widget.episode}集）',
              prefixIcon: const Icon(Icons.filter_list_rounded),
            ),
          ),
        if (_loading) const LinearProgressIndicator(),
        if (message != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              message,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ),
      ],
    );
    final results = ListView.builder(
      key: PageStorageKey(
        title == null
            ? 'titles'
            : 'episodes-${title.bangumiId}-${title.sourceName}',
      ),
      itemCount: title == null ? _titles.length : episodes.length,
      itemBuilder: (context, index) {
        if (title == null) {
          final a = _titles[index];
          final duplicate = _titles.any(
            (other) =>
                other != a &&
                other.title == a.title &&
                other.sourceName == a.sourceName,
          );
          return ListTile(
            title: Text(a.title),
            subtitle: Text(
              [
                a.sourceName,
                if (a.kind.isNotEmpty) a.kind,
                if (a.episodeCount > 0) '共${a.episodeCount}集',
                if (duplicate) '条目 #${a.bangumiId}',
              ].join(' · '),
            ),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => _open(a),
          );
        }
        final e = episodes[index];
        final current = widget.current;
        final selected =
            current?.source == e.source && current?.episodeId == e.episodeId;
        return ListTile(
          title: Text(danmakuEpisodeLabel(e)),
          selected: selected,
          trailing: selected
              ? const Icon(Icons.check_circle_rounded)
              : candidateMatchesEp(e, widget.episode)
              ? const Text('同集')
              : null,
          onTap: _loading ? null : () => _select(e),
        );
      },
    );
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: SizedBox(
        width: 520,
        height: 520,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: LayoutBuilder(
            builder: (context, constraints) => Column(
              children: [
                // 横屏键盘升起时允许滚动到输入框，正常高度固定搜索栏。
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: constraints.maxHeight),
                  child: SingleChildScrollView(primary: false, child: header),
                ),
                Expanded(child: results),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
