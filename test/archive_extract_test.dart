import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/core/platform/archive_extract.dart';

void main() {
  test('Python install_only 去掉一层 python/，保留解释器和依赖布局', () async {
    final dir = await Directory.systemTemp.createTemp('misa_python_');
    addTearDown(() => dir.delete(recursive: true));
    final archive = Archive()
      ..add(ArchiveFile('python/bin/python', 1, [1]))
      ..add(ArchiveFile('python/lib/python3.11/os.py', 1, [2]));
    final file = File('${dir.path}/python.tar.gz');
    await file.writeAsBytes(GZipEncoder().encode(TarEncoder().encode(archive)));
    final out = '${dir.path}/out';
    await extractStandalonePython(file.path, out);
    expect(File('$out/bin/python').readAsBytesSync(), [1]);
    expect(File('$out/lib/python3.11/os.py').readAsBytesSync(), [2]);
    expect(Directory('$out/python').existsSync(), isFalse);
  });
  test('extractZipArchive 用内置解压（.whl 这类 zip 也支持）', () async {
    final dir = await Directory.systemTemp.createTemp('misa_zip_');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    final archive = Archive()
      ..add(ArchiveFile('bin/java.exe', 3, [104, 105, 33]))
      ..add(ArchiveFile('Lib/site-packages/requests/__init__.py', 1, [120]));
    final bytes = ZipEncoder().encodeBytes(archive);
    final file = File('${dir.path}/payload.whl');
    await file.writeAsBytes(bytes, flush: true);

    final out = Directory('${dir.path}/out');
    await extractZipArchive(file.path, out.path);

    expect(File('${out.path}/bin/java.exe').existsSync(), isTrue);
    expect(
      File('${out.path}/Lib/site-packages/requests/__init__.py').existsSync(),
      isTrue,
    );
  });
}
