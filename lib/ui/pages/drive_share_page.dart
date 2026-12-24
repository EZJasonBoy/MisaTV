import 'package:material_ui/material_ui.dart';

import 'package:url_launcher/url_launcher.dart';

import '../widgets/app_title_bar.dart';
import '../../app.dart';
import '../../services/drive/share_listing.dart';
import '../../services/drive/baidu_native.dart';
import '../../services/drive/uc_guest.dart';
import '../../services/drive/uc_native.dart';
import '../../services/drive/guangya_share.dart';
import '../widgets/xunlei_share_view.dart';
import '../../models/vod.dart';
import '../../services/drive/drive_guest.dart';
import '../../services/drive/quark_guest.dart';
import '../../services/drive/quark_native.dart';
import '../../state/app_state.dart';
import '../raw_play.dart';

/// 只读分享详情。目录可以匿名浏览，播放权限在选择文件时才判断。
class DriveSharePage extends StatefulWidget {
  const DriveSharePage({
    super.key,
    required this.link,
    required this.provider,
    required this.label,
    this.transport,
  });

  final String link;
  final String provider;
  final String label;
  final GuestTransport? transport;

  @override
  State<DriveSharePage> createState() => _DriveSharePageState();
}

class _DriveSharePageState extends State<DriveSharePage> {
  DriveShareListing? _listing;
  String? _error;
  bool _opening = false;
  int? _selected;

  @override
  void initState() {
    super.initState();
    if (widget.provider != 'thunder') _load();
  }

  Future<void> _load() async {
    if (_error != null) setState(() => _error = null);
    try {
      bool canceled() => !mounted;
      final listing = await switch (widget.provider) {
        'uc' => listUcShare(
          widget.link,
          transport: widget.transport,
          canceled: canceled,
        ),
        'baidu' => listBaiduShare(widget.link, canceled: canceled),
        'guangya' => listGuangyaShare(
          Uri.parse(widget.link),
          transport: widget.transport,
          canceled: canceled,
        ),
        _ => listQuarkShare(
          widget.link,
          transport: widget.transport,
          canceled: canceled,
        ),
      };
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
    } catch (_) {
      if (mounted) setState(() => _error = '读取${widget.label}分享失败，请检查网络后重试');
    }
  }

  bool get _supportsGuest =>
      widget.provider == 'quark' || widget.provider == 'uc';
  bool _canPlay(AppState app) =>
      widget.provider == 'guangya' ||
      (app.driveTokens[widget.provider] ?? '').trim().isNotEmpty ||
      (_supportsGuest && app.playerSettings.driveGuestLinks);

  Future<void> _play(int index, {bool guestOnce = false}) async {
    final listing = _listing;
    if (_opening || listing == null) return;
    final app = AppScope.of(context);
    final oneOff =
        guestOnce &&
        _supportsGuest &&
        listing.entries.length == 1 &&
        !listing.truncated;
    if (!_canPlay(app) && !oneOff) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _supportsGuest
                ? '播放时请绑定${widget.label}账号，或在功能页开启「网盘免登录直链」'
                : '播放时请先到设置中绑定${widget.label}账号',
          ),
        ),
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
          url: 'drive-push:${widget.provider}/$i',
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
        subtitle: '${widget.label}分享',
        sourceKey: 'drive-push',
        flag: widget.label,
        episodes: episodes,
        initialIndex: index,
        resolveEpisode: (i) async {
          final cookie = (app.driveTokens[widget.provider] ?? '').trim();
          if (!_canPlay(app) && !oneOff) {
            return PlayResult(url: '', message: '请先绑定${widget.label}账号');
          }
          final guest = cookie.isEmpty && _supportsGuest;
          final file = entries[i].file;
          final result = await switch (widget.provider) {
            'uc' =>
              guest
                  ? resolveUcGuest(
                      link,
                      selectedFile: file,
                      transport: widget.transport,
                    )
                  : resolveUcDirect(link, cookie: cookie, selectedFile: file),
            'quark' =>
              guest
                  ? resolveQuarkGuest(
                      link,
                      selectedFile: file,
                      transport: widget.transport,
                    )
                  : resolveQuarkDirect(
                      link,
                      cookie: cookie,
                      selectedFile: file,
                    ),
            _ => listing.resolve!(file, cookie),
          };
          if (!result.ok || result.url.isEmpty) {
            return PlayResult(
              url: '',
              message: result.reason.isEmpty ? '无法播放所选视频' : result.reason,
            );
          }
          return PlayResult(
            url: result.url,
            headers: result.headers,
            guest: guest || widget.provider == 'guangya',
            webMediaKind: WebMediaKind.video,
            flag: widget.label,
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
      appBar: windowPageToolbar(
        title: const Text('播放详情'),
        actions: [
          IconButton(
            tooltip: '打开官方分享页',
            icon: const Icon(Icons.open_in_new_rounded),
            onPressed: () async {
              try {
                if (await launchUrl(
                  Uri.parse(widget.link),
                  mode: LaunchMode.externalApplication,
                )) {
                  return;
                }
              } catch (_) {}
              if (context.mounted) {
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('无法打开分享页')));
              }
            },
          ),
        ],
      ),
      body: widget.provider == 'thunder'
          ? SafeArea(
              child: XunleiShareView(
                link: Uri.parse(widget.link),
                builder: (listing, open) => _content(context, listing, open),
              ),
            )
          : SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 920),
                  child: error != null
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(error),
                            const SizedBox(height: 16),
                            OutlinedButton(
                              onPressed: _load,
                              child: const Text('重试'),
                            ),
                          ],
                        )
                      : listing == null
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            CircularProgressIndicator(),
                            SizedBox(height: 16),
                            Text('正在读取${widget.label}分享…'),
                          ],
                        )
                      : _content(context, listing),
                ),
              ),
            ),
    );
  }

  Widget _content(
    BuildContext context,
    DriveShareListing listing, [
    ValueChanged<int>? webOpen,
  ]) {
    void select(int index) {
      if (webOpen != null) {
        webOpen(index);
      } else {
        _play(index);
      }
    }

    final theme = Theme.of(context);
    final entries = listing.entries;
    final offerGuest =
        _supportsGuest &&
        entries.length == 1 &&
        !listing.truncated &&
        !_canPlay(AppScope.of(context));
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
                  webOpen != null
                      ? '当前页面已读取 ${entries.length} 个视频'
                      : '${widget.label}${_supportsGuest || widget.provider == "baidu" ? "网盘" : ""} · ${listing.truncated ? '已读取' : '共'} ${entries.length} 个视频',
                ),
                if (listing.truncated) const Text('分享目录较大，仅展示已读取的视频'),
                if (offerGuest) ...[
                  const SizedBox(height: 12),
                  const Text('未绑定账号，可尝试免登录播放此视频，不会更改设置。'),
                ],
                const SizedBox(height: 18),
                FilledButton.icon(
                  icon: const Icon(Icons.play_arrow_rounded),
                  onPressed: _opening
                      ? null
                      : offerGuest
                      ? () => _play(0, guestOnce: true)
                      : () => select(_selected ?? 0),
                  label: Text(
                    offerGuest
                        ? '仅本次免登录播放'
                        : webOpen != null
                        ? '官网预览'
                        : _selected == null
                        ? '立即播放'
                        : '播放所选视频',
                  ),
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
          onTap: _opening ? null : () => select(i),
        );
      },
    );
  }
}
