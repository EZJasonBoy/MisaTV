import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart'
    show kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:material_ui/material_ui.dart';

import '../../services/drive/drive_descriptor.dart';
import '../../services/drive/drive_guest.dart';
import '../../services/drive/share_listing.dart';
import '../../services/torrent/magnet.dart' show isVideoFile;

/// 迅雷网页自行完成分享验证。只读当前目录可见的文件名、大小和行号，
/// 不读取账号凭据、验证码或网络请求。选集后交还官网打开同一行。
class XunleiShareView extends StatefulWidget {
  const XunleiShareView({super.key, required this.link, required this.builder});
  final Uri link;
  final Widget Function(DriveShareListing listing, ValueChanged<int> open)
  builder;

  @override
  State<XunleiShareView> createState() => _XunleiShareViewState();
}

DriveShareListing? xunleiVisibleVideos(List rows) {
  final entries = <DriveShareEntry>[];
  for (var i = 0; i < rows.length; i++) {
    final row = rows[i];
    if (row is! Map) continue;
    final name = guestStr(row['name']);
    if (!isVideoFile(name)) continue;
    final match = RegExp(
      r'([\d.]+)\s*([KMGT])B',
      caseSensitive: false,
    ).firstMatch(guestStr(row['size']));
    final size = match == null
        ? 0
        : ((double.tryParse(match[1]!) ?? 0) *
                  (1 << (10 * ('KMGT'.indexOf(match[2]!.toUpperCase()) + 1))))
              .round();
    entries.add((
      file: GuestShareFile(fid: '$i', name: name, size: size, token: ''),
      folder: '',
    ));
  }
  if (entries.isEmpty) return null;
  entries.sort((a, b) => compareDriveNames(a.file.name, b.file.name));
  return DriveShareListing('迅雷云盘 · 当前目录', entries);
}

class _XunleiShareViewState extends State<XunleiShareView> {
  InAppWebViewController? _web;
  Timer? _timer;
  DriveShareListing? _listing;
  bool _busy = false;
  bool _entered = false;
  bool _preview = false;
  int _tries = 0;

  static const _rows = r"""
    if(location.hostname !== 'pan.xunlei.com' || location.protocol !== 'https:') return null;
    const rows = Array.from(document.querySelectorAll('li[class*="SourceListItem__item"]'));
    const name = r => r.querySelector('[class*="SourceListItem__name"] a');
    const size = r => r.querySelector('[class*="SourceListItem__size"]')?.innerText.trim() || '';
  """;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _scan({bool manual = false}) async {
    final web = _web;
    if (web == null || _busy || _preview && !manual) return;
    _busy = true;
    try {
      final raw = await web.evaluateJavascript(
        source:
            '''(() => { $_rows
        if (rows.length === 1 && ${!_entered && !manual} && name(rows[0]) &&
            /(?:^|\\s)\\d+\\s*项/.test(rows[0].innerText)) {
          name(rows[0]).click(); return 'folder';
        }
        return JSON.stringify(rows.map(r=>({name:name(r)?.innerText.trim(),size:size(r)})));
      })()''',
      );
      if (!mounted || _preview && !manual) return;
      final value = raw is String && raw.startsWith('"')
          ? jsonDecode(raw)
          : raw;
      if (value == 'folder') {
        _entered = true;
        return;
      }
      final data = value is String ? jsonDecode(value) : value;
      final listing = data is List ? xunleiVisibleVideos(data) : null;
      if (listing != null) {
        _timer?.cancel();
        setState(() {
          _listing = listing;
          _preview = false;
        });
        return;
      }
    } catch (_) {
      // 页面跳转、验证码或网站布局改变时仍可直接使用官方页面。
    } finally {
      _busy = false;
    }
    if (manual && mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请先在迅雷页面打开包含视频的文件夹')));
    }
  }

  Future<void> _open(int index) async {
    final current = _listing;
    if (current == null || index >= current.entries.length) return;
    final file = current.entries[index].file;
    final row = int.parse(file.fid);
    setState(() {
      _preview = true;
      _listing = null;
    });
    try {
      final ok = await _web?.evaluateJavascript(
        source:
            '''(() => { $_rows
        const row=rows[$row], a=row && name(row);
        if (!a || a.innerText.trim() !== ${jsonEncode(file.name)}) return false;
        a.click(); return true;
      })()''',
      );
      if (ok == true || ok == 'true') return;
    } catch (_) {}
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('目录已变化，请重新读取选集')));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb ||
        ![
          TargetPlatform.windows,
          TargetPlatform.android,
          TargetPlatform.iOS,
          TargetPlatform.macOS,
        ].contains(defaultTargetPlatform)) {
      return const Center(child: Text('请使用右上角按钮在迅雷官方分享页查看'));
    }
    final listing = _listing;
    return Column(
      children: [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            TextButton.icon(
              icon: const Icon(Icons.video_library_outlined),
              label: Text(listing == null ? '读取当前目录选集' : '返回迅雷网页'),
              onPressed: () {
                if (listing == null) {
                  _scan(manual: true);
                } else {
                  setState(() {
                    _listing = null;
                    _preview = true;
                  });
                }
              },
            ),
            const Text('由迅雷官网验证和预览'),
          ],
        ),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              Offstage(
                offstage: listing != null,
                child: InAppWebView(
                  initialUrlRequest: URLRequest(
                    url: WebUri(widget.link.toString()),
                  ),
                  initialSettings: InAppWebViewSettings(
                    javaScriptEnabled: true,
                    domStorageEnabled: true,
                    supportMultipleWindows: false,
                    userAgent: guestBrowserUa,
                  ),
                  onPermissionRequest: (_, _) async =>
                      PermissionResponse(action: PermissionResponseAction.DENY),
                  onWebViewCreated: (web) => _web = web,
                  onLoadStop: (_, _) async {
                    if (!mounted) return;
                    if (_preview || _listing != null) return;
                    _timer?.cancel();
                    _timer = Timer.periodic(const Duration(milliseconds: 650), (
                      timer,
                    ) {
                      if (!mounted ||
                          _tries++ >= 20 ||
                          _preview ||
                          _listing != null) {
                        timer.cancel();
                        return;
                      }
                      _scan();
                    });
                  },
                ),
              ),
              if (listing != null) widget.builder(listing, _open),
            ],
          ),
        ),
      ],
    );
  }
}
