import 'package:material_ui/material_ui.dart';

import '../../../services/subtitle/embedded_subtitle.dart';
import 'player_sheet.dart';

Future<Map<String, String>?> showPlayerSubtitleMenu(
  BuildContext context, {
  required List<EmbeddedSubtitle> tracks,
  required String mode,
  required int? activeIndex,
  required String status,
}) {
  return showPlayerSheet<Map<String, String>>(
    context,
    title: '字幕',
    builder: (ctx) {
      Widget action(String key, String label, IconData icon, {String? hint}) {
        final selected = mode == key;
        return PlayerSheetTile(
          title: label,
          leading: Icon(selected ? Icons.check_circle_rounded : icon),
          subtitle: selected && status.isNotEmpty ? status : hint,
          onTap: () => Navigator.of(ctx).pop({'mode': key}),
        );
      }

      return SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            action('off', '关闭字幕', Icons.subtitles_off_outlined),
            action(
              'auto',
              '自动选择',
              Icons.auto_awesome_outlined,
              hint: '优先简体中文、繁体中文',
            ),
            const Divider(),
            Text('内嵌字幕', style: Theme.of(ctx).textTheme.titleSmall),
            if (tracks.isEmpty) const Text('未检测到内嵌字幕'),
            for (final track in tracks)
              PlayerSheetTile(
                leading: Icon(
                  activeIndex == track.index
                      ? Icons.check_circle_rounded
                      : Icons.subtitles_outlined,
                  color: activeIndex == track.index
                      ? Theme.of(ctx).colorScheme.primary
                      : null,
                ),
                title: track.displayName(tracks),
                subtitle: [
                  '轨道 ${track.index + 1}',
                  if (track.language.isNotEmpty &&
                      track.label != track.language)
                    track.language,
                  if (track.codec.isNotEmpty) track.codec.toUpperCase(),
                  if (track.isDefault) '默认',
                ].join(' · '),
                onTap: () => Navigator.of(ctx).pop(track.choice(tracks)),
              ),
            const Divider(),
            Text('外挂字幕', style: Theme.of(ctx).textTheme.titleSmall),
            action('local', '加载本地字幕', Icons.folder_open_rounded),
            action('online', '在线搜索字幕', Icons.search_rounded),
          ],
        ),
      );
    },
  );
}
