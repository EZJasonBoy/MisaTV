import 'dart:convert';

import '../../models/vod.dart' show SourceException;
import 'drive_descriptor.dart';
import 'drive_guest.dart';
import 'share_listing.dart';

Future<DriveShareListing> listGuangyaShare(
  Uri link, {
  GuestTransport? transport,
  bool Function()? canceled,
}) async {
  final send = transport ?? defaultGuestTransport;
  final id = link.pathSegments[1];
  final pwd =
      link.queryParameters['pwd'] ??
      link.queryParameters['code'] ??
      link.queryParameters['passcode'] ??
      link.queryParameters['password'] ??
      '';
  Future<Map> post(String action, Map<String, Object> params) async {
    final response = await send(
      GuestRequest(
        uri: Uri.https('api.guangyapan.com', '/userres/v1/$action'),
        method: 'POST',
        body: jsonEncode(params),
        headers: const {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'User-Agent': guestBrowserUa,
          'Origin': 'https://www.guangyapan.com',
          'Referer': 'https://www.guangyapan.com/',
        },
      ),
    );
    final json = response.json;
    final code = guestInt(json['code']) ?? 0;
    if (response.status != 200 || code != 0 || json['data'] is! Map) {
      throw SourceException(switch (code) {
        209 => '光鸭分享需要正确的提取码',
        200 || 201 || 202 => '光鸭分享已失效或已过期',
        _ => '光鸭暂未提供访问权限，请在官方分享页确认',
      });
    }
    return json['data'] as Map;
  }

  final info = await post('get_share_summary', {'shareId': id});
  if (canceled?.call() == true) throw SourceException('已取消读取分享');
  final session = await post('get_share_access_token', {
    'shareId': id,
    if (pwd.isNotEmpty) 'code': pwd,
  });
  final token = guestStr(session['accessToken']);
  if (token.isEmpty) throw SourceException('无法打开光鸭分享，请确认提取码');
  return readShareTree(
    label: '光鸭云盘',
    root: '',
    canceled: canceled,
    fetch: (dir, _, cursor) async {
      final data = await post('get_share_page_files_list', {
        'parentId': dir,
        'accessToken': token,
        'orderBy': 0,
        'sortType': 0,
        'pageSize': 100,
        if (cursor.isNotEmpty) 'cursor': cursor,
      });
      final files = data['list'];
      if (dir.isEmpty &&
          cursor.isEmpty &&
          (files is! List || files.isEmpty) &&
          (guestInt(info['totalFileNum']) ?? 0) > 0 &&
          data['hasMore'] != true) {
        throw SourceException(
          '光鸭分享摘要显示 ${guestInt(info['totalFileNum'])} 个文件，但当前目录暂未显示文件，请在官方分享页确认',
        );
      }
      return SharePage(
        [
          if (files is List)
            for (final item in files.whereType<Map>())
              ShareNode(
                guestStr(item['fileId']),
                guestStr(item['fileName']),
                size: guestInt(item['fileSize']) ?? 0,
                isDirectory: guestInt(item['resType']) == 2,
              ),
        ],
        title: guestStr(info['title']),
        next: data['hasMore'] == true ? guestStr(data['cursor']) : '',
      );
    },
    resolve: (file, _) async {
      try {
        final data = await post('get_share_download_url', {
          'fileId': file.fid,
          'accessToken': token,
        });
        final url = Uri.tryParse(guestStr(data['downloadUrl']));
        if (url != null &&
            url.scheme == 'https' &&
            url.host.isNotEmpty &&
            url.userInfo.isEmpty) {
          return NativeDriveLink(
            ok: true,
            url: url.toString(),
            headers: const {'User-Agent': guestBrowserUa},
          );
        }
      } catch (_) {
        // 仅使用分享本身允许的地址，不创建订单或转存任务。
      }
      return NativeDriveLink.failed('光鸭未提供此文件的播放地址，请在官方分享页确认权限');
    },
  );
}
