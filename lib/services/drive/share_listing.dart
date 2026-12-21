import '../../models/vod.dart' show SourceException;
import '../torrent/magnet.dart' show isVideoFile;
import 'drive_descriptor.dart';
import 'drive_guest.dart';

typedef DriveShareEntry = ({GuestShareFile file, String folder});
typedef ShareResolver = Future<NativeDriveLink> Function(
  GuestShareFile file,
  String cookie,
);

/// 分享会话只在本次页面和播放器中存活。凭据和临时直链不进入剧集地址。
class DriveShareListing {
  const DriveShareListing(
    this.title,
    this.entries, {
    this.truncated = false,
    this.resolve,
  });
  final String title;
  final List<DriveShareEntry> entries;
  final bool truncated;
  final ShareResolver? resolve;
}

class ShareNode {
  const ShareNode(
    this.id,
    this.name, {
    this.token = '',
    this.isDirectory = false,
    this.video = false,
    this.size = 0,
  });
  final String id;
  final String name;
  final String token;
  final bool isDirectory;
  final bool video;
  final int size;
}

class SharePage {
  const SharePage(this.nodes, {this.next = '', this.title = ''});
  final List<ShareNode> nodes;
  final String next;
  final String title;
}

/// 根目录与嵌套文件夹共用请求预算；分页令牌和文件 ID 均由各家解析。
Future<DriveShareListing> readShareTree({
  required String label,
  required String root,
  required Future<SharePage> Function(String dir, String token, String cursor)
  fetch,
  bool Function()? canceled,
  bool videosOnly = true,
  ShareResolver? resolve,
}) async {
  final queue = <(String, String, String)>[(root, '', '')];
  final visited = <String>{};
  final files = <String, DriveShareEntry>{};
  var title = '';
  var truncated = false;
  var pages = 0;
  outer:
  for (var i = 0; i < queue.length; i++) {
    final (dir, token, path) = queue[i];
    if (!visited.add(dir)) continue;
    final cursors = <String>{};
    var cursor = '';
    do {
      if (canceled?.call() == true) throw SourceException('已取消读取分享');
      if (pages++ >= 60) {
        truncated = true;
        break outer;
      }
      if (cursors.length >= 10 || !cursors.add(cursor)) {
        truncated = true;
        break;
      }
      final page = await fetch(dir, token, cursor);
      if (title.isEmpty) title = page.title;
      for (final node in page.nodes) {
        if (node.id.isEmpty) continue;
        if (node.isDirectory) {
          queue.add((
            node.id,
            node.token,
            path.isEmpty ? node.name : '$path / ${node.name}',
          ));
        } else if (!videosOnly || node.video || isVideoFile(node.name)) {
          files[node.id] = (
            file: GuestShareFile(
              fid: node.id,
              token: node.token,
              name: node.name,
              size: node.size,
            ),
            folder: path,
          );
        }
      }
      cursor = page.next;
    } while (cursor.isNotEmpty);
  }
  final entries = files.values.toList();
  if (videosOnly) {
    if (entries.isEmpty) {
      throw SourceException(
        truncated ? '已读取的目录中没有视频，请尝试分享更小的文件夹' : '分享中没有可播放的视频',
      );
    }
    entries.sort((a, b) {
      final dir = compareDriveNames(a.folder, b.folder);
      return dir != 0 ? dir : compareDriveNames(a.file.name, b.file.name);
    });
  }
  if (title.isEmpty && entries.isNotEmpty) title = entries.first.folder;
  return DriveShareListing(
    title.isEmpty ? '$label分享' : title,
    entries,
    truncated: truncated,
    resolve: resolve,
  );
}

/// UC 与夸克的目录协议相同，各自使用自己的站点、客户端参数和分享会话。
Future<DriveShareListing> readCloudDirectory(
  GuestTransport send, {
  required String api,
  required String client,
  required Map<String, String> headers,
  required String label,
  required int pageSize,
  required String pwdId,
  required String stoken,
  String root = '0',
  bool videosOnly = true,
  bool Function()? canceled,
}) => readShareTree(
  label: label,
  root: root,
  canceled: canceled,
  videosOnly: videosOnly,
  fetch: (dir, dirToken, cursor) async {
    final page = int.tryParse(cursor) ?? 1;
    final response = await send(
      GuestRequest(
        uri: Uri.parse('$api/share/sharepage/detail').replace(
          queryParameters: {
            'pr': client,
            'fr': 'pc',
            'pwd_id': pwdId,
            'stoken': stoken,
            'pdir_fid': dir,
            'force': '0',
            '_fetch_banner': '0',
            '_fetch_share': videosOnly && dir == root && page == 1 ? '1' : '0',
            '_fetch_total': '1',
            '_sort': 'file_type:asc,file_name:asc',
            'share_fid_token': dirToken,
            '_page': '$page',
            '_size': '$pageSize',
          },
        ),
        headers: headers,
      ),
    );
    if (!response.ok) throw SourceException('无法读取$label分享目录，请检查分享是否有效');
    final data = response.json;
    final list = guestDig(data, ['data', 'list']);
    if (list is! List) throw SourceException('$label分享目录格式异常');
    final total = guestInt(guestDig(data, ['metadata', '_total']));
    return SharePage(
      [
        for (final raw in list.whereType<Map>())
          ShareNode(
            guestStr(raw['fid']),
            guestStr(raw['file_name']),
            token: guestStr(raw['share_fid_token']),
            size: guestInt(raw['size']) ?? 0,
            isDirectory: raw['dir'] == true || guestInt(raw['file_type']) == 0,
            video:
                raw['obj_category'] == 'video' ||
                guestStr(raw['format_type']).startsWith('video/'),
          ),
      ],
      title: guestStr(guestDig(data, ['data', 'share', 'title'])),
      next:
          list.length >= pageSize && (total == null || page * pageSize < total)
          ? '${page + 1}'
          : '',
    );
  },
);
