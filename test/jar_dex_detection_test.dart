import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/jar_spider/jar_spider.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late JarSpiderService service;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('misa-jar-dex-');
    service = JarSpiderService();
  });

  tearDown(() => root.delete(recursive: true));

  Future<File> jarWith(String name, {String data = 'sample'}) {
    final entry = ArchiveFile.string(name, data)
      ..compression = CompressionType.none;
    final archive = Archive()..addFile(entry);
    return File(p.join(root.path, 'test.jar'))
        .writeAsBytes(ZipEncoder().encode(archive));
  }

  test('普通 class 包首次检测和重复检测都能结束', () async {
    final jar = await jarWith('example/Spider.class');
    for (var i = 0; i < 2; i++) {
      expect(
        await service.jarHasDex(jar).timeout(const Duration(seconds: 5)),
        isFalse,
      );
    }
  });

  test('文件内容中的 classes.dex 字样不触发转换', () async {
    final jar = await jarWith('example/Spider.class', data: 'classes.dex');
    expect(await service.jarHasDex(jar), isFalse);
  });

  test('资源子目录中的 classes.dex 不触发转换', () async {
    final jar = await jarWith('assets/classes.dex');
    expect(await service.jarHasDex(jar), isFalse);
  });

  for (final name in ['classes.dex', 'classes2.dex', 'classes10.dex']) {
    test('识别根目录下的 $name', () async {
      final jar = await jarWith(name);
      expect(await service.jarHasDex(jar), isTrue);
    });
  }
}
