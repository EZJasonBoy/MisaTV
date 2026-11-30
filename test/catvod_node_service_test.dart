import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/services/js_spider/node_cat_vod.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('猫源 .js.md5 支持 JPEG 伪装的 Node 脚本并导入完整配置', () async {
    final node = await _findNode();
    if (node == null) {
      markTestSkipped('测试机未安装 Node.js');
      return;
    }
    final root = await Directory.systemTemp.createTemp('kniephos-catvod-test-');
    var source = '''
async function Rtt() {
  return {
    inject: async function (request) {
      if (request.url === '/config') {
        return {statusCode: 200, body: JSON.stringify({video: {sites: [{
          key: 'demo', name: '演示源', type: 3, api: '/spider/demo/3',
          searchable: 1, quickSearch: 1, filterable: 1
        }]}})};
      }
      if (request.url === '/spider/demo/3' || request.url === '/spider/demo/3/home') {
        return {statusCode: 200, body: JSON.stringify({class: [
          {type_id: 'movie', type_name: '电影'}
        ], list: []})};
      }
      return {statusCode: 404, body: '{}'};
    }
  };
}
''';
    var checksum = md5.convert(utf8.encode(source)).toString();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      if (request.uri.path.endsWith('.md5')) {
        request.response.headers.contentType = ContentType.binary;
        request.response.write(checksum);
      } else {
        // 复现真实猫源：响应头声称 JPEG，正文实际是完整 Node bundle。
        request.response.headers.contentType = ContentType('image', 'jpeg');
        request.response.add(utf8.encode(source));
      }
      await request.response.close();
    });
    final service = NodeCatVodService.forTesting(root: root, node: node);
    addTearDown(() async {
      await service.dispose();
      await server.close(force: true);
      await root.delete(recursive: true);
    });

    final url = 'http://127.0.0.1:${server.port}/index.js.md5';
    HttpOverrides.global = null;
    final text = await service.loadConfig(url);
    final config = jsonDecode(text) as Map<String, dynamic>;
    final sites = (config['video'] as Map<String, dynamic>)['sites'] as List;
    expect(sites, hasLength(1));
    final site = SourceBean.fromJson(
      Map<String, dynamic>.from(sites.first as Map),
    );
    expect(site.api, startsWith('nodecat://'));
    expect(site.isJsSpider, isTrue);

    final home = jsonDecode(await service.invoke(site, 'home', const []));
    expect((home as Map)['class'], hasLength(1));

    source = source.replaceFirst(
      "{type_id: 'movie', type_name: '电影'}",
      "{type_id: 'movie', type_name: '电影'}, {type_id: 'series', type_name: '剧集'}",
    );
    checksum = md5.convert(utf8.encode(source)).toString();
    await service.loadConfig(url);
    final refreshed = jsonDecode(await service.invoke(site, 'home', const []));
    expect((refreshed as Map)['class'], hasLength(2));
  });
}

Future<String?> _findNode() async {
  for (final candidate in ['node', r'E:\Cache\npm-global\node.exe']) {
    try {
      final result = await Process.run(candidate, const ['--version']);
      if (result.exitCode == 0) return candidate;
    } catch (_) {}
  }
  return null;
}
