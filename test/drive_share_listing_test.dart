import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/drive/baidu_native.dart';
import 'package:kniephos/services/drive/drive_guest.dart';
import 'package:kniephos/services/drive/guangya_share.dart';
import 'package:kniephos/services/drive/quark_guest.dart';
import 'package:kniephos/services/drive/share_listing.dart';
import 'package:kniephos/services/drive/uc_guest.dart';
import 'package:kniephos/ui/widgets/drive_share_push.dart';
import 'package:kniephos/ui/widgets/xunlei_share_view.dart';

GuestResponse _result(Object data) => GuestResponse(
  status: 200,
  text: jsonEncode({'code': 0, 'data': data}),
  contentType: 'application/json',
);

void main() {
  test('百度按路径进入子目录，同名文件按 fs_id 分别保留', () async {
    final listing = await readShareTree(
      label: '百度',
      root: '',
      fetch: (dir, _, cursor) async {
        return parseBaiduSharePage({
          'errno': 0,
          'list': dir.isEmpty
              ? [
                  for (final name in ['B', 'A'])
                    {
                      'isdir': 1,
                      'server_filename': name,
                      'path': '/分享/$name',
                      'fs_id': 951,
                    },
                ]
              : [
                  {
                    'isdir': 0,
                    'server_filename': '01.mp4',
                    'fs_id': dir == '/分享/A' ? 123 : 456,
                  },
                  {'isdir': 0, 'server_filename': '说明.txt', 'fs_id': 999},
                ],
        }, 1);
      },
    );
    expect(listing.entries.map((e) => e.file.fid), ['123', '456']);
    expect(listing.entries.map((e) => e.folder), ['A', 'B']);
    expect(
      () => parseBaiduSharePage({'errno': -9}, 1),
      throwsA(isA<SourceException>()),
    );
  });
  test('推送保留分享提取码和片段，只在官方分享地址打开详情', () {
    for (final pair in {
      'drive.uc.cn': 'uc',
      'pan.baidu.com': 'baidu',
      'www.guangyapan.com': 'guangya',
      'pan.xunlei.com': 'thunder',
    }.entries) {
      final target = parsePushInput(
        '链接：https://${pair.key}/s/1share_Test-123#/share 提取码：ab12',
      )!;
      expect(target.provider, pair.value);
      expect(
        target.link,
        'https://${pair.key}/s/1share_Test-123?pwd=ab12#/share',
      );
    }
    final b = parsePushInput(
      'https://pan.baidu.com/s/1share_Test-123?pwd=aBc1 提取码：xxxx',
    )!;
    expect(extractBaiduShare(b.link)?.pwd, 'aBc1');
    expect(
      publicDriveShare('https://pan.xunlei.com.example.org/s/fake'),
      isNull,
    );
    expect(
      publicDriveShare('https://pan.baidu.com@evil.example/s/fake'),
      isNull,
    );
    expect(publicDriveShare('https://pan.quark.cn/s/id/other'), isNull);
  });
  test('UC 免登录列子目录，选集按数字排序，按选中的 ID 和文件令牌取链', () async {
    const link = 'https://drive.uc.cn/s/abcdef123456?pwd=ab12';
    final requests = <GuestRequest>[];
    Future<GuestResponse> send(GuestRequest request) async {
      requests.add(request);
      switch (request.uri.pathSegments.last) {
        case 'token':
          return _result({'stoken': 'share'});
        case 'detail':
          if (request.uri.queryParameters['pdir_fid'] == '0') {
            return _result({
              'list': [
                {
                  'dir': true,
                  'file_name': '系列',
                  'fid': 'dir',
                  'share_fid_token': 'sub',
                },
              ],
            });
          }
          return _result({
            'list': [
              for (final id in ['10', '2', '10'])
                {
                  'file_name': '第$id集.mp4',
                  'fid': id,
                  'share_fid_token': 'f$id',
                },
              {'file_name': '说明.txt', 'fid': 'doc'},
            ],
          });
        case 'download':
          return _result([
            {'download_url': 'https://example.org/test.mp4'},
          ]);
        default:
          throw StateError('未知请求');
      }
    }

    final listing = await listUcShare(link, transport: send);
    expect(listing.entries.map((e) => e.file.fid), ['2', '10']);
    expect(listing.entries.first.folder, '系列');
    expect(requests.length, 3);
    expect(jsonDecode(requests.first.body!)['passcode'], 'ab12');
    expect(requests.last.uri.queryParameters['share_fid_token'], 'sub');
    final result = await resolveUcGuest(
      link,
      selectedFile: listing.entries.last.file,
      transport: send,
      validate: false,
    );
    expect(result.ok, isTrue);
    expect(requests.where((r) => r.headers.containsKey('Cookie')), isEmpty);
    final body = jsonDecode(requests.last.body!);
    expect(body['fids'], ['10']);
    expect(body['fids_token'], ['f10']);
  });
  for (final quark in [true, false]) {
    test('${quark ? '夸克' : 'UC'}单文件缺令牌时按 ID 补取，不能换成同名文件', () async {
      const selected = GuestShareFile(
        fid: 'video',
        token: '',
        name: '正片.mp4',
        size: 0,
      );
      var available = true;
      var downloads = 0;
      Future<GuestResponse> send(GuestRequest request) async {
        switch (request.uri.pathSegments.last) {
          case 'token':
            return _result({'stoken': 'session'});
          case 'detail':
            return _result({
              'list': [
                for (final id in ['other', if (available) 'video'])
                  {
                    'file_type': 1,
                    'file_name': selected.name,
                    'fid': id,
                    'share_fid_token': 'key-$id',
                  },
              ],
            });
          case 'preview':
          case 'download':
            downloads++;
            expect(
              quark
                  ? request.uri.queryParameters['fid_token']
                  : jsonDecode(request.body!)['fids_token'].first,
              'key-video',
            );
            return _result({'download_url': 'https://cdn.example.test/media'});
          default:
            throw StateError('未预期的调用');
        }
      }

      final resolve = quark ? resolveQuarkGuest : resolveUcGuest;
      final url =
          'https://${quark ? 'pan.quark.cn' : 'drive.uc.cn'}/s/abcdef123456';
      final first = await resolve(
        url,
        selectedFile: selected,
        transport: send,
        validate: false,
      );
      expect(first.ok, isTrue, reason: first.reason);
      available = false;
      expect(
        (await resolve(
          url,
          selectedFile: selected,
          transport: send,
          validate: false,
        )).ok,
        isFalse,
      );
      expect(downloads, 1);
    });
  }
  test('光鸭分页、子目录与点播分离，不提前获取播放地址', () async {
    final actions = <String>[];
    Future<GuestResponse> send(GuestRequest request) async {
      final action = request.uri.pathSegments.last;
      actions.add(action);
      final params = jsonDecode(request.body!);
      switch (action) {
        case 'get_share_summary':
          return _result({'title': '例子', 'totalFileNum': 2});
        case 'get_share_access_token':
          expect(params['code'], 'test');
          return _result({'accessToken': 'public'});
        case 'get_share_page_files_list':
          expect(params['accessToken'], 'public');
          if (params['parentId'] == '') {
            return _result({
              'list': [
                {'resType': 2, 'fileName': '示例', 'fileId': 'dir'},
              ],
            });
          }
          final first = params['cursor'] == null;
          return _result({
            'list': [
              {
                'fileName': first ? '10.mkv' : '2.mp4',
                'fileId': first ? 'a' : 'b',
              },
            ],
            'hasMore': first,
            'cursor': 'next',
          });
        case 'get_share_download_url':
          expect(params['fileId'], 'b');
          return _result({'downloadUrl': 'https://example.org/2.mp4'});
        default:
          throw StateError('未知请求');
      }
    }

    final listing = await listGuangyaShare(
      Uri.parse('https://www.guangyapan.com/s/test_1?pwd=test'),
      transport: send,
    );
    expect(listing.entries.map((e) => e.file.name), ['2.mp4', '10.mkv']);
    expect(actions, isNot(contains('get_share_download_url')));
    expect(
      (await listing.resolve!(listing.entries.first.file, '')).url,
      'https://example.org/2.mp4',
    );
  });
  test('光鸭摘要有文件但目录为空，说明状态而非宣称无视频', () async {
    await expectLater(
      listGuangyaShare(
        Uri.parse('https://www.guangyapan.com/s/test'),
        transport: (r) async =>
            _result({'totalFileNum': 25, 'accessToken': 'token', 'list': []}),
      ),
      throwsA(
        isA<SourceException>().having(
          (e) => e.message,
          '提示',
          contains('25 个文件'),
        ),
      ),
    );
  });
  test('迅雷排序后仍指向官网原始行号，过滤非视频', () {
    final listing = xunleiVisibleVideos([
      {'name': '10.mp4'},
      {'name': '说明.txt'},
      {'name': '2.mkv', 'size': '1.5 GB'},
    ])!;
    expect(listing.entries.map((e) => e.file.fid), ['2', '0']);
    expect(listing.entries.first.file.size, 1536 * 1024 * 1024);
    expect(
      xunleiVisibleVideos([
        {'name': '目录', 'size': '20项'},
      ]),
      isNull,
    );
  });
  test('循环目录和重复分页游标不会无限请求或重复展示', () async {
    var calls = 0;
    final listing = await readShareTree(
      label: '测试',
      root: '0',
      fetch: (dir, token, cursor) async {
        calls++;
        return const SharePage([
          ShareNode('0', '目录', isDirectory: true),
          ShareNode('1', 'test.mp4'),
        ], next: 'repeat');
      },
    );
    expect(calls, 2);
    expect(listing.entries, hasLength(1));
    expect(listing.truncated, isTrue);
  });
}
