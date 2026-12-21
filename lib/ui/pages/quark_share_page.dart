import 'package:material_ui/material_ui.dart';

import '../../app.dart';
import '../../models/vod.dart';
import '../../services/drive/drive_guest.dart';
import '../../services/drive/quark_guest.dart';
import '../../services/drive/quark_native.dart';
import '../../state/app_state.dart';
import '../raw_play.dart';

/// 只读分享详情。目录可以匿名浏览，播放权限在选择文件时才判断。
class QuarkSharePage extends StatefulWidget {
  const QuarkSharePage({super.key, required this.link, this.transport});

  final String link;
  final GuestTransport? transport;

  @override
  State<QuarkSharePage> createState() => _QuarkSharePageState();
}

class _QuarkSharePageState extends State<QuarkSharePage> {
  QuarkShareListing? _listing;
  String? _error;
  bool _opening = false;
  int? _selected;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_error != null) setState(() => _error = null);
    try {
      final listing = await listQuarkShare(
        widget.link,
        transport: widget.transport,
        canceled: () => !mounted,
      );
      if (!mounted) return;
      setState(() => _listing = listing);
      if (listing.entries.length == 1 &&
          !listing.truncated &&
          ModalRoute.of(context)?.isCurrent == true &&
          _canPlay(AppScope.of(context))) {
        await _play(0);
      }
    } on SourceException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  bool _canPlay(AppState app) =>
      (app.driveTokens['quark'] ?? '').trim().isNotEmpty ||
      app.playerSettings.driveGuestLinks;

  Future<void> _play(int index) async {
    final listing = _listing;
    if (_opening || listing == null) return;
    final app = AppScope.of(context);
    if (!_canPlay(app)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('播放时请绑定夸克账号，或在功能页开启「网盘免登录直链」')),
      );
      return;
    }
    final link = widget.link;
    final entries = listing.entries;
    final folders = entries.map((e) => e.folder).toSet();
    final episodes = [
      for (var i = 0; i < entries.length; i++)
        Episode(
          name: folders.length > 1 && entries[i].folder.isNotEmpty
              ? '${entries[i].folder} / ${entries[i].file.name}'
              : entries[i].file.name,
          // 传给播放器的只是本次列表的索引，不含分享凭据和临时直链。
          url: 'drive-push:quark/$i',
        ),
    ];
    setState(() {
      _opening = true;
      _selected = index;
    });
    try {
      await openRawPlayback(
        context,
        title: listing.title,
        subtitle: '夸克网盘分享',
        sourceKey: 'drive-push',
        flag: '夸克',
        episodes: episodes,
        initialIndex: index,
        resolveEpisode: (i) async {
          final cookie = (app.driveTokens['quark'] ?? '').trim();
          final guest = cookie.isEmpty;
          if (guest && !app.playerSettings.driveGuestLinks) {
            return const PlayResult(url: '', message: '未绑定夸克账号，请先登录或开启网盘免登录直链');
          }
          final file = entries[i].file;
          final result = guest
              ? await resolveQuarkGuest(
                  link,
                  selectedFile: file,
                  transport: widget.transport,
                )
              : await resolveQuarkDirect(
                  link,
                  cookie: cookie,
                  selectedFile: file,
                );
          if (!result.ok || result.url.isEmpty) {
            return PlayResult(
              url: '',
              message: result.reason.isEmpty ? '无法播放所选视频' : result.reason,
            );
          }
          return PlayResult(
            url: result.url,
            headers: result.headers,
            guest: guest,
            flag: '夸克',
          );
        },
      );
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final listing = _listing;
    final error = _error;
    return Scaffold(
      appBar: AppBar(title: const Text('播放详情')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 920),
            child: error != null
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(error),
                      const SizedBox(height: 16),
                      OutlinedButton(onPressed: _load, child: const Text('重试')),
                    ],
                  )
                : listing == null
                ? const Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(),
                      SizedBox(height: 16),
                      Text('正在读取夸克分享…'),
                    ],
                  )
                : _content(context, listing),
          ),
        ),
      ),
    );
  }

  Widget _content(BuildContext context, QuarkShareListing listing) {
    final theme = Theme.of(context);
    final entries = listing.entries;
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      itemCount: entries.length + 1,
      itemBuilder: (context, row) {
        if (row == 0) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(listing.title, style: theme.textTheme.headlineSmall),
                const SizedBox(height: 8),
                Text(
                  '夸克网盘 · ${listing.truncated ? '已读取' : '共'} ${entries.length} 个视频',
                ),
                if (listing.truncated) const Text('分享目录较大，仅展示已读取的视频'),
                const SizedBox(height: 18),
                FilledButton.icon(
                  icon: const Icon(Icons.play_arrow_rounded),
                  onPressed: _opening ? null : () => _play(_selected ?? 0),
                  label: Text(_selected == null ? '立即播放' : '播放所选视频'),
                ),
                const SizedBox(height: 22),
                Text('选集', style: theme.textTheme.titleMedium),
              ],
            ),
          );
        }
        final i = row - 1;
        final entry = entries[i];
        final bytes = entry.file.size;
        final subtitle = [
          if (entry.folder.isNotEmpty && entry.folder != listing.title)
            entry.folder,
          if (bytes > 0)
            bytes >= 1 << 30
                ? '${(bytes / (1 << 30)).toStringAsFixed(2)} GB'
                : '${(bytes / (1 << 20)).toStringAsFixed(1)} MB',
        ].join(' · ');
        return ListTile(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          selected: _selected == i,
          selectedTileColor: theme.colorScheme.secondaryContainer,
          leading: Text(
            '${i + 1}'.padLeft(2, '0'),
            style: theme.textTheme.labelLarge,
          ),
          title: Text(
            entry.file.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: subtitle.isEmpty
              ? null
              : Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: const Icon(Icons.play_circle_outline_rounded),
          onTap: _opening ? null : () => _play(i),
        );
      },
    );
  }
}
