import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/services/diagnostics/play_diagnosis.dart';
import 'package:kniephos/services/jar_spider/catalog_fallback.dart';
import 'package:kniephos/services/matching/source_ranking.dart';
import 'package:kniephos/services/play_result_parser.dart';
import 'package:kniephos/services/player/episode_qualities.dart';
import 'package:kniephos/services/relay/local_relay.dart';
import 'package:kniephos/services/relay/play_response_watch.dart';
import 'package:kniephos/ui/widgets/source_web_fallback.dart';

void main() {
  test('多档地址保留源标注、公共头和独立窗口选项，同档镜像和重复链接不增加可选档', () {
    final result = normalizeSpiderPlay(
      jsonEncode({
        'url': [
          '720P',
          'https://example.org/low.m3u8',
          '1080P',
          'https://example.org/high.m3u8',
          '1080P',
          'https://example.org/mirror.m3u8',
          '1080P',
          'https://example.org/high.m3u8',
          {'resolutionName': '4K', 'url': 'https://example.org/ultra.m3u8'},
        ],
        'header': jsonEncode({'Referer': 'https://example.org/'}),
      }),
      '测试',
    );
    expect(result.toJson(), isNot(contains('alternatives')));
    final copy = PlayResult.fromJson(result.toJson(includeAlternatives: true));
    final group = EpisodeQualities(copy);
    expect(group.options(copy).map((e) => e.qualityLabel), [
      '720P',
      '1080P',
      '4K',
    ]);
    expect(group.streams.length, 4);
    expect(
      group.streams.every(
        (e) => e.headers['Referer'] == 'https://example.org/',
      ),
      isTrue,
    );
    expect(group.preferred(QualityPreference.auto).qualityLabel, '720P');
    final high = group.preferred(QualityPreference.high1080);
    expect(high.qualityLabel, '1080P');
    expect(group.backups(high).first.url, endsWith('mirror.m3u8'));
    expect(group.preferred(QualityPreference.uhd4k).qualityLabel, '4K');
  });
  test('单清晰度及同档备用地址不可切换', () {
    final single = normalizeSpiderPlay(
      '{"url":["高清","https://example.org/a.mp4","高清","https://example.org/b.mp4"]}',
      'test',
    );
    expect(EpisodeQualities(single).options(single), hasLength(1));
    expect(EpisodeQualities(single).backups(single), hasLength(1));
  });
  test('真实本机 HTTP 中继收到 403 时覆盖格式误判，备用地址 200 不继承失败', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final root = await Directory.systemTemp.createTemp('misa-quality-');
    final relay = LocalRelay.instance;
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await relay.stop();
      await upstream.close(force: true);
      await root.delete(recursive: true);
    });
    upstream.listen((req) async {
      final ok =
          req.uri.path == '/b.m3u8' &&
          req.headers.value('referer') == 'https://example.org/';
      req.response.statusCode = ok ? 200 : 403;
      req.response.headers.set('content-type', 'application/vnd.apple.mpegurl');
      req.response.write(ok ? '#EXTM3U\n#EXTINF:3,\nseg.ts\n' : 'forbidden');
      await req.response.close();
    });
    await relay.start(
      fileRoot: root.path,
      driveTokens: () => const {},
      rules: () => const [],
      purifyEnabled: () => false,
    );
    final base = 'http://127.0.0.1:${upstream.port}';
    final result = normalizeSpiderPlay(
      jsonEncode({
        'url': ['超清', '$base/a.m3u8', '高清', '$base/b.m3u8'],
        'header': {'Referer': 'https://example.org/'},
      }),
      'test',
    );
    final codes = <int?>[];
    for (final item in EpisodeQualities(result).streams) {
      final url = relay.playUrl(item.url, headers: item.headers);
      final watch = PlayResponseWatch.start(url)!;
      try {
        final res = await (await client.getUrl(Uri.parse(url))).close();
        await res.drain<void>();
        codes.add(watch.status);
      } finally {
        watch.close();
      }
    }
    expect(codes, [403, 200]);
    expect(
      PlayDiagnosisRecorder.classifyFailure(
        kind: 'init',
        message: 'invalid or unsupported media',
        upstreamStatus: codes.first,
      ),
      DiagnoseFailure.upstreamForbidden,
    );
  });
  test('旧请求的迟到响应不会污染下一次取链', () {
    const url = 'http://127.0.0.1:1234/play?p=abc';
    final first = PlayResponseWatch.start(url)!;
    final lateResponse = PlayResponseWatch.onRequest(Uri.parse(url))!;
    first.close();
    final next = PlayResponseWatch.start(url)!;
    lateResponse(403);
    expect(next.status, isNull);
    next.close();
  });
  test('首页首分类为空尝试有效分类，保留分类，跳过重复分类', () async {
    const classes = [
      SortClass(id: '1', name: '空'),
      SortClass(id: '1', name: '重复'),
      SortClass(id: '2', name: '电影'),
    ];
    final calls = <String>[];
    final result = await firstAvailableCategory(classes, (id) async {
      calls.add(id);
      return id == '2'
          ? const CmsResult(
              items: [VodItem(id: 'demo', name: '例子')],
            )
          : const CmsResult();
    });
    expect(calls, ['1', '2']);
    expect(result!.classes, classes);
    expect(result.items.single.id, 'demo');
  });
  test('网页回退仅使用已识别的站点和纯数字剧集编号', () {
    const jp = SourceBean(
      key: 'jp',
      name: 'jp',
      type: 3,
      api: 'csp_Jpys',
      ext: 'https://www.sunnafh.com,https://other.invalid',
    );
    expect(
      sourceWebPage(jp, episode: '123|456')?.path,
      '/vod/play/123/sid/456',
    );
    expect(sourceWebPage(jp, episode: '123|456?pwd=x'), isNull);
    const cz = SourceBean(
      key: 'cz',
      name: 'cz',
      type: 3,
      api: 'csp_Czsapp',
      ext: 'https://www.4kcz.com',
    );
    expect(sourceWebPage(cz)?.host, 'www.4kcz.com');
    const unknown = SourceBean(
      key: 'x',
      name: 'x',
      type: 3,
      api: 'csp_Czsapp',
      ext: 'https://example.org/?token=abc',
    );
    expect(sourceWebPage(unknown), isNull);
  });
}
