import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 沉浸模式应用内导出目录，仍用于旧备份、片头片尾和审计报告。
/// Android TV 新设置备份由 TvBackupStore 写入公共下载目录。
Future<Directory> tvExportDirectory() async {
  final support = await getApplicationSupportDirectory();
  final dir = Directory('${support.path}${Platform.pathSeparator}exports');
  if (!dir.existsSync()) dir.createSync(recursive: true);
  return dir;
}

/// 导出文本文件到 [tvExportDirectory]，返回完整路径。
Future<String> exportTextFile(String name, String text) async {
  final dir = await tvExportDirectory();
  final file = File('${dir.path}${Platform.pathSeparator}$name');
  await file.writeAsString(text);
  return file.path;
}

/// 列出导出目录里后缀匹配的文件（新的在前）。
Future<List<({String name, String path})>> listExportFiles(
  String suffix,
) async {
  final dir = await tvExportDirectory();
  final files =
      dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.toLowerCase().endsWith(suffix))
          .toList()
        ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
  return [
    for (final file in files)
      (name: file.uri.pathSegments.last, path: file.path),
  ];
}

/// 读文本文件；失败返回 null。
Future<String?> readTextFile(String path) async {
  try {
    return await File(path).readAsString();
  } catch (_) {
    return null;
  }
}
