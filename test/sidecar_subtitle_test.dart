import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/models/dav.dart';
import 'package:kniephos/models/subtitle_sidecar.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/play_result_parser.dart';
import 'package:kniephos/services/subtitle/sidecar.dart';
import 'package:kniephos/services/webdav/dav_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const sample = '1\n00:00:01,000 --> 00:00:02,000\n测试字幕\n';

void main() {
  Future<HttpServer> server() async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => s.close(force: true));
    return s;
  }

  test('同目录精确匹配片名、语言和格式，拒绝串集、相似片名和其他文件', () async {
    final dir = await Directory.systemTemp.createTemp('misa-subs-');
    addTearDown(() => dir.delete(recursive: true));
    final video = File('${dir.path}/剧集.E01.mkv')..createSync();
    for (final name in [
      '剧集.E01.srt',
      '剧集.E01.zh-CN.ASS',
      '剧集.E01.繁體.ssa',
      '剧集.E01.en.vtt',
      '剧集.E010.srt',
      '剧集.E01 2.srt',
      '剧集.E02.srt',
      '剧集.E01.txt',
    ]) {
      File('${dir.path}/$name').writeAsStringSync(sample);
    }
    var allowed = true;
    final result = await localSidecars(video.path, () => allowed);
    expect(result, hasLength(4));
    expect((await loadSidecar(result.first)).text, contains('测试字幕'));
    allowed = false;
    await expectLater(loadSidecar(result.first), throwsFormatException);
  });

  test('AList 仅列当前目录，单独使用每个字幕的签名', () async {
    final api = await server();
    api.listen((req) async {
      if (req.uri.path == '/mount/api/fs/list') {
        expect(req.method, 'POST');
        final data = jsonDecode(await utf8.decoder.bind(req).join());
        expect(data['path'], '/电视剧/Season 1');
        req.response.write(
          jsonEncode({
            'data': {
              'content': [
                {'name': 'E01.chs.ass', 'sign': 'sub+sign'},
                {'name': 'E011.srt'},
                {'name': 'E01.srt', 'is_dir': true},
                {'name': 'E02.srt'},
              ],
            },
          }),
        );
      } else {
        expect(req.uri.pathSegments.last, 'E01.chs.ass');
        expect(req.uri.queryParameters, {'sign': 'sub+sign'});
        req.response.write(
          '[Events]\nDialogue: 0,0:00:00.00,0:00:01.00,Default,,0,0,0,,Hi',
        );
      }
      await req.response.close();
    });
    final tracks = await alistSidecars(
      'http://127.0.0.1:${api.port}/mount/d/电视剧/Season%201/E01.mkv?sign=video',
    );
    expect((await loadSidecar(tracks.single)).format, 'ass');
  });

  test('WebDAV 同目录字幕随集切换，跨域跳转剥离认证，移除服务器即失效', () async {
    SharedPreferences.setMockInitialValues({});
    final dav = DavService(await LocalStore.create());
    final api = await server();
    final files = await server();
    final srv = await dav.save(
      DavServer(
        id: '',
        name: 'demo',
        url: 'http://127.0.0.1:${api.port}/dav',
        username: 'test',
        password: 'fixture',
      ),
    );
    api.listen((req) async {
      expect(req.headers.value('authorization'), startsWith('Basic '));
      expect(req.uri.pathSegments, ['dav', '剧', '01.zh.srt']);
      await req.response.redirect(
        Uri.parse('http://127.0.0.1:${files.port}/file'),
      );
    });
    files.listen((req) async {
      expect(req.headers.value('authorization'), isNull);
      req.response.add(utf8.encode(sample));
      await req.response.close();
    });
    DavEntry entry(String name, [String parent = '剧']) =>
        DavEntry(name: name, path: '/$parent/$name', url: '', isDir: false);
    final list = [
      entry('01.zh.srt'),
      entry('02.chs.ass'),
      entry('01.zh.srt', '其他'),
    ];
    final track = dav.subtitlesFor(srv.id, entry('01.mkv'), list).single;
    expect(
      dav.subtitlesFor(srv.id, entry('02.mp4'), list).single.name,
      '02.chs.ass',
    );
    expect((await loadSidecar(track)).text, contains('测试字幕'));
    await dav.remove(srv.id);
    await expectLater(loadSidecar(track), throwsFormatException);
  });

  test('蜘蛛的字幕适用于各清晰度，拒绝本地路径，临时信息不进历史', () {
    final play = normalizeSpiderPlay(
      jsonEncode({
        'url': [
          '高清',
          'https://example.org/1.mp4',
          '标清',
          'https://example.org/2.mp4',
        ],
        'subs': [
          {'name': '中文', 'url': 'https://example.org/1.ass?private=1'},
          {'url': 'file:///private.srt'},
        ],
      }),
      'main',
    );
    expect(play.sidecars.single.name, '中文.ass');
    expect(
      play.alternatives.single.sidecars.single.uri,
      play.sidecars.single.uri,
    );
    expect(
      jsonEncode(play.toJson(includeAlternatives: true)),
      isNot(contains('private')),
    );
  });

  test('拒绝登录页与超限响应', () async {
    final api = await server();
    api.listen((req) async {
      if (req.uri.path == '/large') {
        req.response.add(List.filled(4 * 1024 * 1024 + 1, 0));
      } else {
        req.response.write('<html>登录</html>');
      }
      try {
        await req.response.close();
      } catch (_) {}
    });
    for (final name in ['html', 'large']) {
      final track = SubtitleSidecar(
        'a.srt',
        Uri.parse('http://127.0.0.1:${api.port}/$name'),
      );
      await expectLater(loadSidecar(track), throwsFormatException);
    }
  });
}
