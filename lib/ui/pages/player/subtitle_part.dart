part of '../player_page.dart';

extension _PlayerSubtitleExt on _PlayerPageState {
  String get _subtitleResource => '${_detail.sourceKey}|${_detail.id}';
  int get _subtitleEpisodeNumber =>
      widget.session.persistentEpisodeIndex(_episodes, _index) + 1;
  String get _subtitleEpisode => _subtitleEpisodeNumber.toString();
  bool get _embeddedEnabled => _isDesktop && _mdkEnabled && !_live;

  void _resetSubtitles() {
    _subtitleSeq++;
    _subtitleTracks = const [];
    _activeSubtitle = null;
    _subtitleMode = 'auto';
    _subtitleStatus = '';
  }

  // 历史字幕写文件、打开选择器期间可能切集、换源或再次选轨。
  bool Function() _subtitleGuard(VideoPlayerController controller) {
    final open = _openSeq;
    final seq = _subtitleSeq;
    return () =>
        mounted &&
        open == _openSeq &&
        seq == _subtitleSeq &&
        identical(controller, _controller);
  }

  void _readSubtitleTracks(VideoPlayerController controller) {
    try {
      final streams = controller.getMediaInfo()?.subtitle;
      if (streams == null || streams.isEmpty) return;
      _subtitleTracks = [
        for (final (index, stream) in streams.indexed)
          EmbeddedSubtitle(index, stream.metadata, stream.codec.codec),
      ];
      AppLog.i(
        'subtitle',
        '内嵌字幕 ${_subtitleTracks.length} 条：'
            '${_subtitleTracks.map((t) => "${t.index}:${t.language}/${t.codec}").join(", ")}',
      );
    } catch (e) {
      AppLog.i('subtitle', '无法读取内嵌字幕：${e.runtimeType}');
    }
  }

  Future<void> _autoRestoreSubtitle(VideoPlayerController controller) async {
    if (!mounted || controller != _controller) return;
    if (_embeddedEnabled) _readSubtitleTracks(controller);
    final choice = _embeddedEnabled
        ? _app.playerSubtitleChoiceFor(_subtitleResource, _subtitleEpisode)
        : _app.subtitleChoiceFor(_subtitleResource, _subtitleEpisode);
    if (!_embeddedEnabled && (choice == null || !choice.containsKey('p'))) {
      return;
    }
    await _selectSubtitle(
      controller,
      choice ?? const {'mode': 'auto'},
      restore: true,
    );
  }

  Future<void> _showSubtitlePanel() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      _toast('播放器还没准备好，稍后再试');
      return;
    }
    final current = _subtitleGuard(controller);
    var choice = <String, String>{'mode': 'online'};
    if (_embeddedEnabled) {
      if (_subtitleTracks.isEmpty) _readSubtitleTracks(controller);
      final selected = await showPlayerSubtitleMenu(
        context,
        tracks: _subtitleTracks,
        mode: _subtitleMode,
        activeIndex: _activeSubtitle,
        status: _subtitleStatus,
      );
      if (selected == null || !current()) return;
      choice = selected;
    }
    SubtitleFile? file;
    if (choice['mode'] == 'local') {
      try {
        final path = await FileDialogService.pickFile(
          types: const [
            XTypeGroup(label: '字幕', extensions: ['srt', 'ass', 'ssa', 'vtt']),
          ],
        );
        if (path == null || !current()) return;
        choice['path'] = path;
      } catch (_) {
        if (current()) _toast('无法打开字幕文件选择器');
        return;
      }
    } else if (choice['mode'] == 'online') {
      if (!mounted) return;
      final pick = await showSubtitlePanel(
        context,
        service: _app.subtitleService,
        query: SubtitleQuery(
          title: _detail.name,
          year: int.tryParse(_detail.year),
          episode: int.tryParse(epOf(_episodeName)) ?? _subtitleEpisodeNumber,
          rawName: _episodeName,
        ),
        currentName: _subtitleStatus,
        onClear: () {
          if (!current()) return;
          if (_embeddedEnabled) {
            unawaited(_selectSubtitle(controller, const {'mode': 'off'}));
            return;
          }
          // 移动端仍只清除本次外挂字幕，不把关闭状态写入跨集记忆。
          try {
            controller.setExternalSubtitle('');
            controller.setSubtitleTracks(const []);
          } catch (_) {
            // 非 fvp 内核没有字幕轨接口。
          }
          _setState(_resetSubtitles);
        },
      );
      if (pick == null || !current()) return;
      file = pick.file;
      choice.addAll({
        'p': pick.candidate.providerId,
        'i': pick.candidate.id,
        'n': file.name,
      });
    }
    await _selectSubtitle(controller, choice, file: file);
  }

  SubtitleFile? _cachedSubtitle(Map<String, String> choice) {
    final candidate = SubtitleCandidate(
      providerId: choice['p'] ?? '',
      providerName: '',
      id: choice['i'] ?? '',
      title: choice['n'] ?? '',
      language: '',
      format: '',
      downloadUrl: '',
    );
    if (candidate.id.isEmpty || candidate.providerId.isEmpty) return null;
    final cached = _app.subtitleService.cachedChoices(candidate);
    return SubtitleChoice.restoreFile(cached, candidate.title);
  }

  Future<String> _writeOnlineSubtitle(SubtitleFile file) async {
    final support = await getApplicationSupportDirectory();
    final dir = await Directory(p.join(support.path, 'subtitles'))
        .create(recursive: true);
    final ext = switch (file.format.toLowerCase()) {
      'ass' || 'ssa' => 'ass',
      'vtt' => 'vtt',
      _ => 'srt',
    };
    final target = File(
      p.join(dir.path, 'current-${DateTime.now().microsecondsSinceEpoch}.$ext'),
    );
    await target.writeAsString(file.text);
    return target.path;
  }

  Future<void> _selectSubtitle(
    VideoPlayerController controller,
    Map<String, String> choice, {
    SubtitleFile? file,
    bool restore = false,
  }) async {
    _subtitleSeq++;
    final current = _subtitleGuard(controller);
    final mode = choice['mode'] ?? 'online';
    final resource = _subtitleResource;
    final episode = _subtitleEpisode;
    try {
      if (mode == 'local' || mode == 'online') {
        String? path;
        if (mode == 'local') {
          final source = File(choice['path'] ?? '');
          if (await source.exists()) path = source.path;
        } else {
          file ??= _cachedSubtitle(choice);
          if (file != null) path = await _writeOnlineSubtitle(file);
        }
        if (!current()) return;
        if (path == null) throw const FormatException('字幕文件已失效');
        controller.setExternalSubtitle(path);
        // 外挂源的序号独立于内嵌字幕，不能沿用之前的中文轨序号。
        controller.setSubtitleTracks(const [0]);
        _setState(() {
          _activeSubtitle = null;
          _subtitleMode = mode;
          _subtitleStatus = file?.name ?? p.basename(path!);
          if (_subtitleStatus.isEmpty) _subtitleStatus = '外挂字幕';
        });
        final health = file?.health;
        if (health != null && health.isLikelySummary) {
          _toast(
            '字幕已载入，但这是摘要字幕（${health.averageGapSeconds.round()}s/条，'
            '共 ${health.entries} 条），画面与文字可能不同步',
          );
        } else if (!restore) {
          _toast('字幕已载入：$_subtitleStatus');
        }
      } else {
        _selectEmbedded(controller, choice);
      }
    } catch (error) {
      if (!current()) return;
      AppLog.i('subtitle', '字幕选择失败 mode=$mode ${error.runtimeType}');
      if (!restore) {
        _toast('字幕切换失败，请检查文件或选择其他轨道');
      } else if (_embeddedEnabled && (mode == 'local' || mode == 'online')) {
        await _selectSubtitle(controller, const {
          'mode': 'auto',
        }, restore: true);
      }
      return;
    }
    if (!restore && current()) {
      try {
        await _app.savePlayerSubtitleChoice(resource, episode, choice);
      } catch (_) {
        if (current()) _toast('字幕已切换，但未能保存选择');
      }
    }
  }

  void _selectEmbedded(
    VideoPlayerController controller,
    Map<String, String> choice,
  ) {
    final track = EmbeddedSubtitle.select(_subtitleTracks, choice);
    final off = choice['mode'] == 'off';
    final external = _subtitleMode == 'online' || _subtitleMode == 'local';
    if (external) controller.setExternalSubtitle('');
    if (track != null || off || external) {
      controller.setSubtitleTracks(track == null ? const [] : [track.index]);
    }
    _setState(() {
      _activeSubtitle = track?.index;
      _subtitleStatus = track == null
          ? ''
          : '${track.displayName(_subtitleTracks)} · 轨道 ${track.index + 1}';
      _subtitleMode = off
          ? 'off'
          : choice['mode'] == 'embedded' &&
                track != null &&
                mapEquals(track.choice(_subtitleTracks), choice)
          ? 'embedded'
          : 'auto';
    });
    AppLog.i('subtitle', '选轨 mode=$_subtitleMode index=$_activeSubtitle');
  }
}
