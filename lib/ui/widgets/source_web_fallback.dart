import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../models/site_config.dart';
import '../../models/spider_action.dart';
import 'spider_action_web_page.dart';

/// 只允许已识别的公开站点首页与剧集页。不能把通用 ext（可能是
/// 配置文件、个人令牌或脚本）交给浏览器。
Uri? sourceWebPage(SourceBean? site, {String? episode}) {
  if (site == null || !site.isJarSpider) return null;
  final root = Uri.tryParse(site.ext.split(',').first.trim());
  if (root == null ||
      root.scheme != 'https' ||
      root.hasPort ||
      root.userInfo.isNotEmpty ||
      root.hasQuery ||
      root.hasFragment ||
      (root.path.isNotEmpty && root.path != '/')) {
    return null;
  }
  if (site.api == 'csp_Czsapp' &&
      root.host == 'www.4kcz.com' &&
      episode == null) {
    return root;
  }
  if (site.api == 'csp_Jpys' && root.host == 'www.sunnafh.com') {
    if (episode == null) return root;
    final ids = RegExp(r'^(\d+)\|(\d+)$').firstMatch(episode);
    if (ids != null) return root.resolve('/vod/play/${ids[1]}/sid/${ids[2]}');
  }
  return null;
}

class SourceWebButton extends StatelessWidget {
  const SourceWebButton({super.key, required this.page, required this.title});
  final Uri page;
  final String title;

  @override
  Widget build(BuildContext context) => FilledButton.tonalIcon(
    onPressed: () async {
      try {
        if (kIsWeb || defaultTargetPlatform == TargetPlatform.linux) {
          if (await launchUrl(page, mode: LaunchMode.externalApplication)) {
            return;
          }
        } else {
          await openSpiderActionWeb(
            context,
            SpiderWeb(url: page.toString(), mode: 'view'),
            title: title,
          );
          return;
        }
      } catch (_) {}
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('未能打开来源网页')));
      }
    },
    icon: const Icon(Icons.language_rounded),
    label: Text(title),
  );
}
