import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/logging/app_log.dart';
import '../../core/net/url_utils.dart';
import '../../models/vod.dart';
import '../../services/drive/baidu_native.dart';
import '../../services/drive/drive_descriptor.dart';
import '../../services/drive/drive_guest.dart' show GuestTransport;
import '../../services/drive/quark_guest.dart';
import '../../services/drive/quark_native.dart';
import '../../services/drive/uc_guest.dart';
import '../../services/drive/uc_native.dart';
import '../../services/player/push_headers.dart';
import '../../state/app_state.dart';
import '../raw_play.dart';
import '../pages/drive_share_page.dart';

/// 支持 HTTP(S) 媒体直链和已适配的网盘分享。
///
/// 复用播放器里已有的「免转存」原生解链（[resolveQuarkDirect] /
/// [resolveUcDirect] / [resolveBaiduDirect]），只读分享、不转存、不写用户网盘；
/// 拿到直链后走 [openRawPlayback] 的一次性会话，不进历史。
Future<void> showDriveSharePushDialog(
  BuildContext context,
  AppState app,
) async {
  var draft = '';
  String? error;
  final text = await showDialog<String>(
    context: context,
    builder: (_) => StatefulBuilder(
      builder: (ctx, refresh) {
        void submit(String input) {
          if (!ctx.mounted || ModalRoute.of(ctx)?.isCurrent != true) return;
          if (parsePushInput(input) == null) {
            refresh(
              () => error = input.trim().isEmpty
                  ? '请先输入或复制链接'
                  : '请提供一条 HTTP(S) 视频直链或支持的网盘分享链接，并检查请求头格式',
            );
            return;
          }
          Navigator.of(ctx).pop(input);
        }

        return AlertDialog(
          title: const Text('推送播放'),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextFormField(
                autofocus: true,
                maxLines: 3,
                minLines: 1,
                textInputAction: TextInputAction.newline,
                decoration: InputDecoration(
                  labelText: '视频直链或网盘分享链接',
                  hintText: 'https://example.com/video.m3u8',
                  helperText: '可在直链下方每行填写一个请求头，如 User-Agent: Demo Player',
                  helperMaxLines: 2,
                  errorText: error,
                  errorMaxLines: 2,
                ),
                onChanged: (value) {
                  draft = value;
                  if (error != null) refresh(() => error = null);
                },
              ),
              const SizedBox(height: 14),
              // 账号绑定状态：粘贴之前就知道哪家能用、哪家要先登录。
              DriveBindStatus(app: app),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            TextButton.icon(
              onPressed: () async {
                try {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  submit(data?.text ?? '');
                } on PlatformException {
                  if (ctx.mounted) refresh(() => error = '无法读取剪贴板，请手动粘贴');
                }
              },
              icon: const Icon(Icons.content_paste_rounded),
              label: const Text('粘贴并播放'),
            ),
            FilledButton(
              onPressed: () => submit(draft),
              child: const Text('播放'),
            ),
          ],
        );
      },
    ),
  );
  final link = (text ?? '').trim();
  if (link.isEmpty || !context.mounted) return;
  await playDriveShare(context, app, link);
}

/// 推送支持的网盘与各自是否已绑定账号。
List<({String provider, String label, bool bound})> driveSharePushProviders(
  AppState app,
) => [
  for (final provider in const ['quark', 'uc', 'baidu'])
    (
      provider: provider,
      label: _labelOf(provider),
      bound: (app.driveTokens[provider] ?? '').trim().isNotEmpty,
    ),
];

/// 推送弹窗里的账号绑定状态：逐家标出「已绑定 / 未绑定」。
class DriveBindStatus extends StatelessWidget {
  const DriveBindStatus({super.key, required this.app});

  final AppState app;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final providers = driveSharePushProviders(app);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final provider in providers)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color:
                      (provider.bound
                              ? theme.colorScheme.primary
                              : theme.colorScheme.error)
                          .withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      provider.bound
                          ? Icons.check_circle_rounded
                          : Icons.error_outline_rounded,
                      size: 15,
                      color: provider.bound
                          ? theme.colorScheme.primary
                          : theme.colorScheme.error,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      '${provider.label} ${provider.bound ? '已绑定' : '未绑定'}',
                      style: theme.textTheme.labelSmall,
                    ),
                  ],
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          app.playerSettings.driveGuestLinks
              ? '夸克、UC、百度和光鸭可先查看分享目录，迅雷使用官方页面。未绑定的夸克 / UC 播放时尝试免登录直链，百度播放需登录。'
              : '夸克、UC、百度和光鸭可先查看分享目录，迅雷使用官方页面。夸克 / UC 播放可开启「网盘免登录直链」，百度播放需登录。',
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
            height: 1.5,
          ),
        ),
      ],
    );
  }
}

/// 保留原始签名查询串。支持没有扩展名的流地址，不接收本地路径或带账号的地址。
String? directPushUrl(String input) {
  final text = normalizeHostUrl(input.trim());
  if (RegExp(r'[\s\x00-\x1F\\]').hasMatch(text)) return null;
  final uri = Uri.tryParse(text);
  if (uri == null ||
      !{'http', 'https'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      _providerOf(text) != null ||
      isLikelyVideoPage(text)) {
    return null;
  }
  return text;
}

/// 只对视频直链使用用户附带的请求头，不把它们传给分享目录接口。
({String link, String? provider, Map<String, String> headers})? parsePushInput(
  String input,
) {
  final parts = splitPushHeaders(
    input
        .trim()
        .replaceAll(RegExp(r'^[\u200B\u2060]+|[\u200B\u2060]+$'), '')
        .trim(),
  );
  if (parts == null) return null;
  final target = _parsePushLink(parts.text);
  if (target == null || (target.provider != null && parts.headers.isNotEmpty)) {
    return null;
  }
  return (link: target.link, provider: target.provider, headers: parts.headers);
}

/// 手输和剪贴板共用。提取单链接分享文案，不改写媒体地址的签名参数。
({String link, String? provider})? _parsePushLink(String input) {
  final text = input.trim();
  if (text.isEmpty) return null;
  final direct = text.contains(RegExp(r'[，；。](?:提取码|访问码|密码)'))
      ? null
      : directPushUrl(text.replaceFirst(RegExp(r'[。；，！、]+$'), ''));
  if (direct != null) return (link: direct, provider: null);

  final links = RegExp(
    r'''https?://[^\s<>"'“”【】]+''',
    caseSensitive: false,
  ).allMatches(text).take(2).toList();
  if (links.length > 1) return null;
  if (links.isEmpty) {
    // 兼容无协议分享、已有的网盘描述符。
    final public = publicDriveShare(text);
    if (public != null) {
      return (link: public.uri.toString(), provider: public.provider);
    }
    final provider = _providerOf(text);
    return provider == null ? null : (link: text, provider: provider);
  }
  final match = links.single;
  var link = match.group(0)!.replaceFirst(RegExp(r'[。；，！、]+$'), '');
  final codeAt = link.indexOf(RegExp(r'[，；。](?:提取码|访问码|密码)'));
  if (codeAt > 0) link = link.substring(0, codeAt);
  final uri = Uri.tryParse(normalizeHostUrl(link));
  if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) return null;
  final provider = _providerOf(link);
  if (provider == null) {
    final url = directPushUrl(link);
    return url == null ? null : (link: url, provider: null);
  }
  // 分享文案常把四位提取码放在下一行。不要覆盖链接自带的提取码。
  final passcode =
      RegExp(r'(?:提取码|访问码|密码)\s*[:：]?\s*([a-zA-Z0-9]{4})(?![a-zA-Z0-9])')
          .firstMatch(
            text.replaceRange(match.start, match.start + link.length, ' '),
          )
          ?.group(1);
  if (passcode != null &&
      !RegExp(
        r'[?&](?:pwd|password|passcode|code)=',
        caseSensitive: false,
      ).hasMatch(link)) {
    final fragment = link.indexOf('#');
    final end = fragment < 0 ? link.length : fragment;
    link = link.replaceRange(
      end,
      end,
      '${uri.hasQuery ? '&' : '?'}pwd=$passcode',
    );
  }
  return (link: link, provider: provider);
}

/// 只有官方分享地址进入详情页。播放描述符、嵌套代理继续走原来的单文件入口。
({String provider, Uri uri})? publicDriveShare(String text) {
  final uri = Uri.tryParse(text.contains('://') ? text : 'https://$text');
  if (uri == null ||
      !{'http', 'https'}.contains(uri.scheme) ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort) {
    return null;
  }
  final provider = switch (uri.host) {
    'pan.quark.cn' => 'quark',
    'drive.uc.cn' || 'fast.uc.cn' => 'uc',
    'pan.baidu.com' || 'yun.baidu.com' => 'baidu',
    'www.guangyapan.com' || 'guangyapan.com' => 'guangya',
    'pan.xunlei.com' => 'thunder',
    _ => null,
  };
  if (provider == null ||
      !RegExp(r'^/s/[A-Za-z0-9_-]+/?$').hasMatch(uri.path)) {
    return null;
  }
  return (provider: provider, uri: uri.replace(scheme: 'https'));
}

/// 打开分享详情或播放会话。
Future<bool> playDriveShare(
  BuildContext context,
  AppState app,
  String text, {
  GuestTransport? shareTransport,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  final target = parsePushInput(text);
  if (target == null) {
    messenger.showSnackBar(
      const SnackBar(content: Text('请提供 HTTP(S) 视频直链或夸克、UC、百度、光鸭、迅雷分享链接')),
    );
    return false;
  }
  final provider = target.provider;
  if (provider == null) {
    // 直链本身就是媒体，避免网页探测提前消耗一次性地址。重试仍使用
    // 原始签名和请求头，临时剧集列表中不放地址、Cookie 或访问令牌。
    final play = pushedMedia(target.link, target.headers);
    await openRawPlayback(
      context,
      title: '直链播放',
      subtitle: '推送',
      episodes: const [Episode(name: '视频', url: 'direct-push:0')],
      resolveEpisode: (_) async => play,
      sourceKey: 'direct-push',
      flag: '推送',
      forceEmbedded: true,
    );
    return true;
  }
  final share = publicDriveShare(target.link);
  if (share != null) {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DriveSharePage(
          link: share.uri.toString(),
          provider: share.provider,
          label: _labelOf(share.provider),
          transport: shareTransport,
        ),
      ),
    );
    return true;
  }
  final cookie = (app.driveTokens[provider] ?? '').trim();
  // 免登录直链：功能页开关打开时，未绑定的夸克 / UC 走游客取链（百度不支持）。
  final guest =
      cookie.isEmpty &&
      app.playerSettings.driveGuestLinks &&
      provider != 'baidu';
  if (cookie.isEmpty && !guest) {
    messenger.showSnackBar(
      SnackBar(content: Text('未绑定${_labelOf(provider)}账号，请先到「设置 → 网盘与下载」登录')),
    );
    return false;
  }

  // 解链要几秒（要向网盘申请分享令牌再列目录）：给一个不可取消的进度弹窗，
  // 否则用户会以为点了没反应。
  final navigator = Navigator.of(context, rootNavigator: true);
  final progress = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const PopScope(
      canPop: false,
      child: Center(child: CircularProgressIndicator()),
    ),
  );
  navigator.push(progress);
  late final NativeDriveLink link;
  try {
    link = switch (provider) {
      'baidu' => await resolveBaiduDirect(target.link, cookie: cookie),
      'uc' =>
        guest
            ? await resolveUcGuest(target.link)
            : await resolveUcDirect(target.link, cookie: cookie),
      _ =>
        guest
            ? await resolveQuarkGuest(target.link)
            : await resolveQuarkDirect(target.link, cookie: cookie),
    };
  } finally {
    if (navigator.mounted && progress.isActive) navigator.removeRoute(progress);
  }
  if (!context.mounted) return false;
  if (!link.ok || link.url.trim().isEmpty) {
    AppLog.w('drive', '推送解链失败（$provider）：${link.reason}');
    messenger.showSnackBar(
      SnackBar(
        content: Text('解链失败：${link.reason.isEmpty ? '未知原因' : link.reason}'),
      ),
    );
    return false;
  }
  AppLog.i('drive', '推送解链成功（$provider${guest ? '·免登录' : ''}）');
  // 游客直链必须经中继补 UA 且不带账号 Cookie：这里先包好中继地址，
  // 播放器拿到的就是已经带 `ng` 标记的地址。
  final prepared = app.preparePlay(
    PlayResult(url: link.url, headers: link.headers, guest: guest),
  );
  await openRawPlayback(
    context,
    title: '网盘推送 · ${_labelOf(provider)}',
    subtitle: '网盘分享',
    episodes: [Episode(name: '分享资源', url: prepared.url)],
    flag: '推送',
    headers: prepared.headers,
    sourceKey: 'drive-push',
    forceEmbedded: true,
  );
  return true;
}

/// 功能页卡片右侧的状态摘要：哪些网盘账号已绑定。
String driveSharePushStatus(AppState app) {
  final bound = <String>[
    for (final provider in const ['quark', 'uc', 'baidu'])
      if ((app.driveTokens[provider] ?? '').trim().isNotEmpty)
        _labelOf(provider),
  ];
  return bound.isEmpty ? '未绑定账号' : '已绑定 ${bound.join(' / ')}';
}

String? _providerOf(String text) {
  final share = publicDriveShare(text);
  if (share != null) return share.provider;
  // 直链的签名参数、文件名、来源地址都可能包含分享 URL。
  // 只有明确的网盘代理和百度旧版分享入口才继续按网盘描述解析。
  final uri = Uri.tryParse(text);
  if (uri != null && (uri.isScheme('http') || uri.isScheme('https'))) {
    if ((uri.host == 'pan.baidu.com' || uri.host == 'yun.baidu.com') &&
        uri.path == '/share/init' &&
        RegExp(r'(?:^|&)surl=').hasMatch(uri.query)) {
      return 'baidu';
    }
    if (!RegExp(
      r'(?:^|&)(?:do=pan|site=baidu)(?:&|$)',
      caseSensitive: false,
    ).hasMatch(uri.query)) {
      return null;
    }
  }
  if (looksLikeBaiduShare(text)) return 'baidu';
  if (looksLikeUcShare(text)) return 'uc';
  if (looksLikeQuarkShare(text)) return 'quark';
  return null;
}

String _labelOf(String provider) => switch (provider) {
  'quark' => '夸克',
  'uc' => 'UC',
  'baidu' => '百度',
  'guangya' => '光鸭云盘',
  'thunder' => '迅雷云盘',
  _ => provider,
};
