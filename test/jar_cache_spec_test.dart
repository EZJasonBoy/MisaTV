import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/services/jar_spider/jar_cache_spec.dart';
import 'package:kniephos/services/jar_spider/jar_spider.dart';
import 'package:path/path.dart' as p;

void main() {
  const url = 'https://example.org/spider.jar?signature=a+b%2Fc=';
  const digest = '0123456789abcdef0123456789abcdef';
  const marked = '$url;md5;$digest\u200e';

  test('Windows JAR 路径清除校验值中的方向标记，保留签名', () {
    final spec = JarCacheSpec.parse(marked);
    expect(spec.url, url);
    expect(spec.md5, digest);
    expect(spec.key, digest);
    final upper = digest.toUpperCase();
    expect(JarCacheSpec.parse('$url;MD5;\u200b$upper\u200f').key, digest);
  });

  test('全局和分站引用与下载使用相同的缓存键', () {
    const config = SiteConfig(
      spider: marked,
      sites: [
        SourceBean(
          key: 'a',
          name: 'test',
          type: 3,
          api: 'csp_A',
          jar: '$url;md5;$digest',
        ),
        SourceBean(
          key: 'b',
          name: 'test',
          type: 3,
          api: 'csp_B',
          jar: 'https://测试.example/a.jar;md5;abc',
        ),
      ],
    );
    final fallback = JarCacheSpec.parse('https://测试.example/a.jar');
    expect(JarSpiderService().jarKeysOf(config), {digest, fallback.key});
  });

  test('非法声明退回地址缓存键，不直接用作文件名', () {
    for (final invalid in ['abc', '../x', 'x?', '$digest!', '']) {
      final spec = JarCacheSpec.parse('$url;md5;$invalid');
      expect(spec.md5, isEmpty);
      expect(spec.key, JarCacheSpec.parse(url).key);
      expect(spec.key, matches(RegExp(r'^[0-9a-f]{32}$')));
    }
  });

  test('只复用摘要相符的旧缓存，不覆盖已有文件或改动旧文件', () async {
    final dir = await Directory.systemTemp.createTemp('misa-jar-spec-');
    addTearDown(() => dir.delete(recursive: true));
    final bytes = List.filled(2048, 42);
    final checksum = crypto.md5.convert(bytes).toString();
    final spec = JarCacheSpec.parse('$url;md5;$checksum\u200e');
    final old = File(p.join(dir.path, '$checksum\u200e.jar'));
    final key = spec.key;
    final target = File(p.join(dir.path, '$key.jar'));
    await old.writeAsBytes(List.filled(2048, 0));
    expect(await spec.reuseLegacyFile(target), isFalse);
    expect(target.existsSync(), isFalse);
    await old.writeAsBytes(bytes);
    expect(await spec.reuseLegacyFile(target), isTrue);
    expect(await target.readAsBytes(), bytes);
    expect(await old.readAsBytes(), bytes);
    expect(await spec.reuseLegacyFile(target), isFalse);
  });
}
