import 'package:flutter/material.dart';

import '../app.dart';
import '../models/site_config.dart';
import '../models/spider_action.dart';
import '../models/vod.dart';
import '../state/app_state.dart';
import 'widgets/spider_action_web_page.dart';

/// 条目是「源自己的配置中心」时按原生方式处理，不进详情页：
///
///   · 条目带 `action`（TVBox 原生链路）：调 `spider.action(action)`，蜘蛛返回
///     `web` 就用内置浏览器打开、`msg` 就提示一句；
///   · 猫源（nodecat）配置中心：bundle 只给一张指向自己 `/website` 的二维码，
///     桌面端扫码没意义，直接用内置浏览器打开那个页面。
///
/// 返回 true 表示这次点击已被处理，调用方不要再进详情；返回 false 表示源没有
/// 实现 / 调用失败，调用方按原逻辑回落。
Future<bool> tryHandleSpiderAction(BuildContext context, VodItem item) async {
  final app = AppScope.of(context);
  final site = _siteOf(app, item);
  if (site == null) return false;

  if (site.api.startsWith('nodecat://')) {
    final config = catConfigWebsiteOf(item);
    if (config != null) {
      // 页面里的接口用的是根绝对路径（`/website/...`），经中继前缀打开会全部 404，
      // 所以优先直连 bundle 自己；拿不到端口才退回中继地址。
      final direct = await app.sourceService.js.catDirectUrl(site, config.path);
      if (!context.mounted) return true;
      await openSpiderActionWeb(
        context,
        SpiderWeb(url: direct ?? config.url, mode: 'view'),
      );
      return true;
    }
  }

  final action = item.action.trim();
  if (action.isEmpty) return false;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final result = await app.sourceService.action(site, action);
  final msg = result.msg.trim();
  if (msg.isNotEmpty) {
    messenger?.showSnackBar(SnackBar(content: Text(msg)));
  }
  final web = result.web;
  if (web == null) return msg.isNotEmpty;
  if (!context.mounted) return true;
  final title = item.name.trim();
  await openSpiderActionWeb(
    context,
    web,
    title: title.isEmpty ? '配置中心' : title,
  );
  return true;
}

/// 猫源配置中心入口对应的网页地址；不是配置中心入口时返回 null。
///
/// nodecat bundle 的配置中心是它自己 HTTP 服务上的 `/website` 页面，首页 / 分类
/// 里只给一张二维码（海报地址形如 `/website/api/config/qr?url=<配置页地址>`）。
/// [url] 是按海报同源推回的完整地址（自指地址已被改写成稳定的本机中继地址），
/// [path] 是 `/website`（给直连 bundle 用）。只认本机 / 局域网地址，避免被海报
/// 地址带着打开任意外站。
({String url, String path})? catConfigWebsiteOf(VodItem item) {
  const qrSuffix = '/api/config/qr';
  final pic = Uri.tryParse(item.cleanPic.trim());
  if (pic == null || !pic.path.endsWith(qrSuffix)) return null;
  final index = pic.path.indexOf('/website/');
  if (index < 0) return null;
  final end = pic.path.length - qrSuffix.length;
  final website = Uri(
    scheme: pic.scheme,
    host: pic.host,
    port: pic.hasPort ? pic.port : null,
    path: pic.path.substring(0, end),
  );
  if (!_isLocalHttp(website)) return null;
  return (url: website.toString(), path: pic.path.substring(index, end));
}

bool _isLocalHttp(Uri uri) {
  if (uri.scheme != 'http' && uri.scheme != 'https') return false;
  final host = uri.host.toLowerCase();
  if (host == '127.0.0.1' || host == 'localhost' || host == '::1') {
    return true;
  }
  if (host.startsWith('192.168.') || host.startsWith('10.')) return true;
  final parts = host.split('.');
  if (parts.length == 4 && parts[0] == '172') {
    final second = int.tryParse(parts[1]) ?? 0;
    if (second >= 16 && second <= 31) return true;
  }
  return false;
}

/// 条目所属站点：当前站点优先，其次按 `sourceKey` 找回。
SourceBean? _siteOf(AppState app, VodItem item) {
  final key = item.sourceKey.trim();
  final active = app.activeSite;
  if (key.isEmpty) return active;
  if (active != null && active.key == key) return active;
  for (final site in app.config?.sites ?? const <SourceBean>[]) {
    if (site.key == key) return site;
  }
  return null;
}
