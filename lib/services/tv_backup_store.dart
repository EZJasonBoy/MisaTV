import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/app_variant.dart';
import 'file_dialog_service.dart';
import 'tv_file_store.dart';

typedef TvBackupChoice = ({String label, Future<String?> Function() read});

/// 只有 Android TV 版的设置备份写入公共目录。其他导出仍用原来的目录。
abstract final class TvBackupStore {
  static const _downloads = MethodChannel('com.kniephos.kniephos/tv_backup');

  static bool get usesDownloads =>
      kMisaTv && !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<String> save(String text) async {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final seconds = usesDownloads ? two(now.second) : '';
    final name =
        'misatv-backup-${now.year}${two(now.month)}${two(now.day)}-'
        '${two(now.hour)}${two(now.minute)}$seconds.json';
    if (!usesDownloads) return exportTextFile(name, text);

    final path = await _downloads.invokeMethod<String>('save', {
      'name': name,
      'text': text,
    });
    if (path == null || path.isEmpty) {
      throw PlatformException(code: 'BACKUP_IO', message: '未能保存到公共下载目录');
    }
    return path;
  }

  static Future<List<TvBackupChoice>> choices() async {
    final choices = <TvBackupChoice>[];
    if (usesDownloads) {
      try {
        final names = await _downloads.invokeListMethod<String>('list');
        for (final name in names ?? const <String>[]) {
          choices.add((
            label: '下载 / MisaTV / $name',
            read: () => _downloads.invokeMethod<String>('read', {'name': name}),
          ));
        }
      } on PlatformException {
        // 旧设备拒绝存储权限时，仍可导入应用内的旧备份。
      }
    }
    for (final file in await listExportFiles('.json')) {
      choices.add((
        label: usesDownloads ? '应用内 / ${file.name}' : file.name,
        read: () async {
          final text = await readTextFile(file.path);
          if (text == null) {
            throw PlatformException(code: 'BACKUP_IO', message: '无法读取应用内备份');
          }
          return text;
        },
      ));
    }
    if (usesDownloads) {
      // 重装后或从其他设备拷入的备份可能不在本应用可查询的下载记录中。
      choices.add((
        label: '通过系统文件管理器选择备份…',
        read: () async {
          final path = await FileDialogService.pickFile(
            types: [FileDialogService.backupType],
          );
          if (path == null) return null;
          return FileDialogService.readText(path);
        },
      ));
    }
    return choices;
  }
}
