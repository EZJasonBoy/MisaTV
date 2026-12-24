part of '../player_page.dart';

/// 以下逻辑由 [player_page.dart] 的 part 拆分而来，仍可访问 State 私有成员。
extension _PlayerDanmakuExt on _PlayerPageState {
  void _resetDanmaku() {
    _assistDanmaku.clear();
    _danmakuEnabled = _app.danmakuSettings.enabled;
    _danmakuSeq++;
    _allDanmaku = const [];
    _danmaku = const [];
    _danmakuMatch.value = null;
  }

  Future<TvAssistActionOutcome> _handleAssistDanmaku(
    TvAssistActionCommand command,
  ) {
    final playback = (assistMediaContextId, _danmakuSeq);
    return _assistDanmaku.handle(
      command,
      service: _app.danmakuService,
      playback: playback,
      stillPlaying: () =>
          mounted &&
          !_exiting &&
          !_resolving &&
          !_live &&
          !_viewerBlocked &&
          _controller?.value.isInitialized == true &&
          identical(TvAssistActionRouter.mediaTarget, this) &&
          playback == (assistMediaContextId, _danmakuSeq),
      apply: (candidate, items) {
        // 手机仅为当前集开启弹幕，不替电视改写全局开关。
        _danmakuSeq++;
        _danmakuEnabled = true;
        _applyDanmaku((candidate: candidate, items: items), manual: true);
      },
    );
  }

  ({String ep, int? season}) get _danmakuTarget {
    final parsed = parseEpisodeInput(_episodeName);
    return (
      ep: parsed.ep ?? '${_index + 1}',
      season: parsed.season ?? seasonOf(_detail.name),
    );
  }

  void _applyDanmaku(DanmakuSelection hit, {required bool manual}) {
    final all = [
      for (final item in hit.items)
        DanmakuLine(
          time: item.time,
          type: item.type,
          text: item.text,
          size: item.size,
          color: item.color,
        ),
    ];
    _setState(() {
      _allDanmaku = all;
      _danmaku = _filterDanmaku(all);
      _danmakuMatch.value = (candidate: hit.candidate, manual: manual);
    });
    _toast('弹幕已加载 ${all.length} 条（${hit.candidate.sourceName}）');
  }

  Future<void> _toggleDanmaku() async {
    if (_danmakuEnabled) {
      _danmakuSeq++;
      _setState(() => _danmakuEnabled = false);
      await _app.setDanmakuSettings(
        _app.danmakuSettings.copyWith(enabled: false),
      );
      return;
    }
    _setState(() => _danmakuEnabled = true);
    final settings = _app.danmakuSettings.copyWith(enabled: true);
    await _app.setDanmakuSettings(settings);
    if (mounted && _danmakuEnabled && _allDanmaku.isEmpty) await _loadDanmaku();
  }

  /// 按弹幕屏蔽词过滤（关键词包含或 `/正则/`）。
  List<DanmakuLine> _filterDanmaku(List<DanmakuLine> items) {
    final words = _app.danmakuSettings.blockWords;
    if (words.isEmpty) return items;
    return [
      for (final item in items)
        if (!isDanmakuBlocked(item.text, words)) item,
    ];
  }

  String _danmakuSummary() {
    final settings = _app.danmakuSettings;
    if (!_danmakuEnabled) return '弹幕已关闭';
    return [
      '${(settings.regionRatio * 100).round()}% 屏',
      '${settings.speed.round()}px/s',
      if (settings.density < 0.995) '密度 ${(settings.density * 100).round()}%',
      '字号 ${settings.fontSize.toStringAsFixed(0)}',
      if (settings.blockWords.isNotEmpty) '屏蔽 ${settings.blockWords.length} 词',
    ].join(' · ');
  }

  /// 播放器内的弹幕独立调节面板：速度、密度、屏占、字号、透明度、偏移、屏蔽词。
  Future<void> _showDanmakuPanel() async {
    final openSeq = _openSeq;
    final index = _index;
    final target = _danmakuTarget;
    final keyword = _detail.name.trim();
    DanmakuSelection? pending;
    var rematch = false;
    var settings = _app.danmakuSettings.copyWith(enabled: _danmakuEnabled);
    var words = settings.blockWords.join('\n');
    final result = await showModalBottomSheet<DanmakuSettings>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheet) {
            final theme = Theme.of(ctx);
            Widget slider(
              String label,
              String display,
              double value,
              double min,
              double max,
              int divisions,
              ValueChanged<double> onChanged,
            ) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(label, style: theme.textTheme.bodySmall),
                      const Spacer(),
                      Text(display, style: theme.textTheme.labelSmall),
                    ],
                  ),
                  Slider(
                    value: value.clamp(min, max).toDouble(),
                    min: min,
                    max: max,
                    divisions: divisions,
                    onChanged: (v) => setSheet(() => onChanged(v)),
                  ),
                ],
              );
            }

            return SafeArea(
              child: Padding(
                padding: EdgeInsets.only(
                  bottom: MediaQuery.viewInsetsOf(ctx).bottom,
                ),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 18),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text('弹幕设置', style: theme.textTheme.titleLarge),
                          const Spacer(),
                          TextButton(
                            onPressed: () => Navigator.of(ctx).pop(),
                            child: const Text('取消'),
                          ),
                          const SizedBox(width: 4),
                          FilledButton(
                            onPressed: () => Navigator.of(ctx).pop(
                              settings.copyWith(
                                blockWords: normalizeDanmakuBlockWords(words),
                              ),
                            ),
                            child: const Text('保存'),
                          ),
                        ],
                      ),
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        value: settings.enabled,
                        onChanged: (v) => setSheet(
                          () => settings = settings.copyWith(enabled: v),
                        ),
                        title: const Text('显示弹幕'),
                        subtitle: ValueListenableBuilder(
                          valueListenable: _danmakuMatch,
                          builder: (_, match, _) {
                            if (rematch) return const Text('保存后重新自动匹配');
                            final candidate =
                                pending?.candidate ?? match?.candidate;
                            if (candidate == null) {
                              return const Text('开启后自动匹配，也可手动搜索');
                            }
                            final manual =
                                pending != null || match?.manual == true;
                            return Text(
                              [
                                manual ? '手动选择' : '自动匹配',
                                candidate.title,
                                danmakuEpisodeLabel(candidate),
                                candidate.sourceName,
                                if (pending != null)
                                  '保存后应用到本集'
                                else ...[
                                  '可用 ${_danmaku.length} 条',
                                  if (_allDanmaku.length > _danmaku.length)
                                    '已屏蔽 ${_allDanmaku.length - _danmaku.length} 条',
                                ],
                              ].join(' · '),
                            );
                          },
                        ),
                      ),
                      if (!_live)
                        Wrap(
                          spacing: 8,
                          children: [
                            FilledButton.tonalIcon(
                              icon: const Icon(Icons.search_rounded),
                              label: const Text('搜索弹幕'),
                              onPressed: () async {
                                final selection =
                                    await showDialog<DanmakuSelection>(
                                      context: ctx,
                                      builder: (_) => DanmakuSearchDialog(
                                        service: _app.danmakuService,
                                        keyword: keyword,
                                        episode: target.ep,
                                        season: target.season,
                                        current:
                                            pending?.candidate ??
                                            _danmakuMatch.value?.candidate,
                                      ),
                                    );
                                if (!ctx.mounted || selection == null) return;
                                setSheet(() {
                                  pending = selection;
                                  rematch = false;
                                  settings = settings.copyWith(enabled: true);
                                });
                              },
                            ),
                            TextButton.icon(
                              icon: const Icon(Icons.refresh_rounded),
                              label: const Text('重新自动匹配'),
                              onPressed: () => setSheet(() {
                                pending = null;
                                rematch = true;
                                settings = settings.copyWith(enabled: true);
                              }),
                            ),
                          ],
                        ),
                      if (!_live && kMisaTv)
                        Text(
                          '也可在电视设置的「订阅配置 → 手机协助」配对后，在手机上打开「弹幕匹配」。',
                          style: theme.textTheme.bodySmall,
                        ),
                      slider(
                        '显示区域',
                        '${(settings.regionRatio * 100).round()}% 屏',
                        settings.regionRatio,
                        danmakuRegionMinRatio,
                        danmakuRegionMaxRatio,
                        18,
                        (v) => settings = settings.copyWith(regionRatio: v),
                      ),
                      const SizedBox(height: 8),
                      slider(
                        '滚动速度',
                        '${settings.speed.round()}px/s',
                        settings.speed,
                        40,
                        300,
                        26,
                        (v) => settings = settings.copyWith(speed: v),
                      ),
                      slider(
                        '弹幕密度',
                        '${(settings.density * 100).round()}%',
                        settings.density,
                        0.1,
                        1,
                        9,
                        (v) => settings = settings.copyWith(density: v),
                      ),
                      slider(
                        '字号',
                        '${settings.fontSize.toStringAsFixed(0)}px',
                        settings.fontSize,
                        12,
                        40,
                        28,
                        (v) => settings = settings.copyWith(fontSize: v),
                      ),
                      slider(
                        '透明度',
                        '${(settings.opacity * 100).round()}%',
                        settings.opacity,
                        0.2,
                        1,
                        8,
                        (v) => settings = settings.copyWith(opacity: v),
                      ),
                      slider(
                        '时间偏移',
                        '${settings.offset.toStringAsFixed(1)}s',
                        settings.offset,
                        -10,
                        10,
                        40,
                        (v) => settings = settings.copyWith(offset: v),
                      ),
                      const SizedBox(height: 6),
                      TextFormField(
                        initialValue: words,
                        onChanged: (value) => words = value,
                        minLines: 2,
                        maxLines: 4,
                        decoration: const InputDecoration(
                          labelText: '弹幕屏蔽词',
                          hintText: '每行一个关键词；/正则/ 写法也可',
                          alignLabelWithHint: true,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '关键词不区分大小写；屏蔽只影响当前弹幕层，不会改动拉取到的原始数据。',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.55,
                          ),
                          height: 1.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
    if (result == null || !mounted) return;
    if (openSeq != _openSeq || index != _index) {
      _toast('播放内容已切换，请重新设置弹幕');
      return;
    }
    // 保存时作废仍在途的自动匹配。取消、空结果或搜索失败不影响当前弹幕。
    _danmakuSeq++;
    final saved = _app.setDanmakuSettings(result);
    _setState(() {
      _danmakuEnabled = result.enabled;
      _danmaku = _filterDanmaku(_allDanmaku);
    });
    final selection = pending;
    if (result.enabled && !_live) {
      if (selection != null) {
        _applyDanmaku(selection, manual: true);
      } else if (rematch || _allDanmaku.isEmpty) {
        unawaited(_loadDanmaku());
      }
    }
    await saved;
  }

  Future<void> _loadDanmaku() async {
    if (!_danmakuEnabled || _live) return;
    final seq = ++_danmakuSeq;
    final detail = _detail;
    final keyword = detail.name.trim();
    if (keyword.isEmpty) return;
    final (:ep, :season) = _danmakuTarget;
    final settings = _app.danmakuSettings;
    final enabled = settings.endpoints
        .where((e) => e.enabled && e.url.trim().isNotEmpty)
        .toList();
    final broad = <DanmakuEndpoint>[...enabled];
    const broadLimit = 12;
    if (broad.length < broadLimit) {
      for (final e in settings.endpoints) {
        if (broad.length >= broadLimit) break;
        if (!e.enabled && e.url.trim().isNotEmpty) {
          broad.add(e.copyWith(enabled: true));
        }
      }
    }

    try {
      var broadTried = false;
      var candidates = await _app.danmakuService.search(
        keyword,
        season: season,
      );
      if (!mounted || seq != _danmakuSeq) return;
      if (candidates.isEmpty && broad.length > enabled.length) {
        broadTried = true;
        _toast('主弹幕源未命中，正在扩大搜索…');
        candidates = await _app.danmakuService.search(
          keyword,
          endpoints: broad,
          season: season,
        );
        if (!mounted || seq != _danmakuSeq) return;
      }
      if (candidates.isEmpty) {
        _toast('没有找到「$keyword」的弹幕，可在更多 → 弹幕 → 搜索弹幕中手动选择');
        return;
      }

      Future<DanmakuSelection?> fetchFirst() async {
        final picks = DanmakuService.autoCandidates(
          candidates,
          keyword,
          season: season,
          ep: ep,
        ).take(3).toList();
        Future<DanmakuSelection> fetchOne(DanmakuCandidate candidate) async {
          try {
            final items = await _app.danmakuService.fetch(
              candidate,
              timeout: const Duration(seconds: 20),
            );
            return (candidate: candidate, items: items);
          } catch (_) {
            return (candidate: candidate, items: const <DanmakuItem>[]);
          }
        }

        if (picks.isEmpty) return null;
        // 最佳候选先单独拉：命中就立刻上屏；空了再并发试其余候选。
        final first = await fetchOne(picks.first);
        if (!mounted || seq != _danmakuSeq) return null;
        if (first.items.isNotEmpty) return first;
        if (picks.length > 1) {
          final restResults = await Future.wait(picks.skip(1).map(fetchOne));
          for (final result in restResults) {
            if (result.items.isNotEmpty) return result;
          }
        }
        return null;
      }

      var hit = await fetchFirst();
      if (!mounted || seq != _danmakuSeq) return;
      if ((hit == null) && !broadTried && broad.length > enabled.length) {
        broadTried = true;
        _toast('已找到条目但没有可用弹幕，正在换源重试…');
        candidates = await _app.danmakuService.search(
          keyword,
          endpoints: broad,
          season: season,
        );
        if (!mounted || seq != _danmakuSeq) return;
        if (candidates.isNotEmpty) hit = await fetchFirst();
      }
      if (!mounted || seq != _danmakuSeq) return;
      if (hit == null) {
        _toast('第 $ep 集未匹配到可用弹幕，可在更多 → 弹幕 → 搜索弹幕中手动选择');
        return;
      }

      _applyDanmaku(hit, manual: false);
    } catch (_) {
      if (mounted && seq == _danmakuSeq) _toast('弹幕加载失败，请检查弹幕接口或手动搜索');
    }
  }
}
