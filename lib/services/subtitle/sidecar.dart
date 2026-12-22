import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../models/subtitle_sidecar.dart';
import 'subtitle_models.dart';
import 'subtitle_text.dart';

const _limit = 4 * 1024 * 1024;

Future<Uint8List> _bounded(Stream<List<int>> input) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in input) {
    if (bytes.length + chunk.length > _limit) {
      throw const FormatException('文件过大');
    }
    bytes.add(chunk);
  }
  return bytes.takeBytes();
}

Future<T> _request<T>(Future<T> Function(HttpClient) run) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    return await run(client).timeout(const Duration(seconds: 10));
  } finally {
    client.close(force: true);
  }
}

Future<Uint8List> _download(SubtitleSidecar track, HttpClient client) async {
  var uri = track.uri;
  var authenticated = true;
  for (var attempt = 0; attempt < 5; attempt++) {
    if (!['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      break;
    }
    if (track.allowed?.call() == false) break;
    final request = await client.getUrl(uri);
    request.followRedirects = false;
    if (authenticated) track.headers.forEach(request.headers.set);
    final response = await request.close();
    if (response.isRedirect) {
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (location == null) break;
      final next = uri.resolve(location);
      if (next.origin != uri.origin) authenticated = false;
      uri = next;
      continue;
    }
    if (response.statusCode != 200 || response.contentLength > _limit) break;
    return _bounded(response);
  }
  throw const FormatException('无法读取字幕');
}

Future<SubtitleFile> loadSidecar(SubtitleSidecar track) async {
  if (track.allowed?.call() == false) throw const FormatException('资源已失效');
  final Uint8List data;
  if (track.uri.scheme == 'file' && track.allowed != null) {
    final file = File.fromUri(track.uri);
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FormatException('不是普通文件');
    }
    data = await _bounded(file.openRead());
  } else {
    data = await _request((client) => _download(track, client));
  }
  if (track.allowed?.call() == false) throw const FormatException('资源已失效');
  final text = SubtitleText.decode(data);
  if (!RegExp(r'\d{1,2}:\d{2}(?:[.,]\d+)?\s*-->').hasMatch(text) &&
      !RegExp(
        r'^\s*Dialogue\s*:',
        caseSensitive: false,
        multiLine: true,
      ).hasMatch(text)) {
    throw const FormatException('没有字幕时间轴');
  }
  return SubtitleFile(
    name: track.name,
    format: p.extension(track.name).substring(1).toLowerCase(),
    text: text,
  );
}

Future<List<SubtitleSidecar>> localSidecars(
  String path,
  bool Function() allowed,
) async {
  if (!allowed()) return const [];
  final files = <SubtitleSidecar>[];
  await for (final item in File(path).parent.list(followLinks: false)) {
    final name = p.basename(item.path);
    if (item is File && SubtitleSidecar.matches(p.basename(path), name)) {
      files.add(SubtitleSidecar(name, item.uri, allowed: allowed));
    }
  }
  return files;
}

/// 仅目录源的 AList 下载链接。使用同站公开目录，绝不把视频请求头转发给列表接口。
Future<List<SubtitleSidecar>> alistSidecars(String address) async {
  final uri = Uri.tryParse(address);
  if (uri == null ||
      !['http', 'https'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return const [];
  }
  final parts = uri.pathSegments;
  final d = parts.indexOf('d');
  if (d < 0 ||
      d == parts.length - 1 ||
      parts.any((s) => s.contains('/') || s.contains('\\') || s == '..')) {
    return const [];
  }
  final video = parts.last;
  final folder = '/${parts.sublist(d + 1, parts.length - 1).join('/')}';
  final endpoint = Uri.parse(uri.origin)
      .replace(pathSegments: [...parts.take(d), 'api', 'fs', 'list']);
  return _request((client) async {
    final req = await client.postUrl(endpoint);
    req.followRedirects = false;
    req.headers.contentType = ContentType.json;
    req.add(
      utf8.encode(
        jsonEncode({
          'path': folder,
          'page': 1,
          'per_page': 0,
          'refresh': false,
        }),
      ),
    );
    final response = await req.close();
    if (response.statusCode != 200) return <SubtitleSidecar>[];
    final json = jsonDecode(utf8.decode(await _bounded(response)));
    final data = json is Map ? json['data'] : null;
    final files = data is Map ? data['content'] : null;
    if (files is! List) return <SubtitleSidecar>[];
    final result = <SubtitleSidecar>[];
    for (final file in files.whereType<Map>()) {
      final name = file['name'];
      if (name is! String ||
          file['is_dir'] == true ||
          name.contains('/') ||
          name.contains('\\') ||
          !SubtitleSidecar.matches(video, name)) {
        continue;
      }
      final sign = file['sign'];
      final url = Uri.parse(uri.origin).replace(
        pathSegments: [...parts.take(parts.length - 1), name],
        queryParameters: sign is String && sign.isNotEmpty
            ? {'sign': sign}
            : null,
      );
      result.add(SubtitleSidecar(name, url));
    }
    return result;
  });
}
