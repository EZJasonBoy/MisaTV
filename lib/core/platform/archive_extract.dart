import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

/// 用 Dart 内置解压（不依赖系统 `tar.exe` / 7-Zip）。
Future<void> extractZipArchive(String zipPath, String targetDir) async {
  final input = InputFileStream(zipPath);
  try {
    final archive = ZipDecoder().decodeStream(input);
    await extractArchiveToDisk(archive, targetDir);
  } finally {
    input.closeSync();
  }
}

Future<void> extractTarGzArchive(String tarGzPath, String targetDir) async {
  final compressed = await File(tarGzPath).readAsBytes();
  final tarBytes = const GZipDecoder().decodeBytes(compressed);
  final archive = TarDecoder().decodeBytes(tarBytes);
  await extractArchiveToDisk(archive, targetDir);
}

/// python-build-standalone install_only archives contain python/bin/python.
/// Strip only the known wrapper and retain relative interpreter symlinks.
Future<void> extractStandalonePython(String path, String targetDir) async {
  final tar = const GZipDecoder().decodeBytes(await File(path).readAsBytes());
  final files = TarDecoder().decodeBytes(tar);
  final payload = Archive();
  for (final file in files) {
    final name = p.posix.normalize(file.name);
    if (name == 'python' || name == '.') continue;
    if (!name.startsWith('python/')) {
      throw const FormatException('Python 归档目录不符合预期');
    }
    file.name = name.substring('python/'.length);
    payload.addFile(file);
  }
  if (!payload.any((file) => file.name == 'bin/python')) {
    throw const FormatException('Python 归档缺少 bin/python');
  }
  await extractArchiveToDisk(payload, targetDir);
}
