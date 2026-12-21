import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;

import '../../core/net/url_utils.dart';

/// TVBox 的 JAR 声明。只清理校验值，不改写 URL 里的路径或签名。
class JarCacheSpec {
  JarCacheSpec._(this.url, this.md5, this._legacyKey);

  final String url;
  final String md5;
  final String _legacyKey;

  static final _formatMarks = RegExp(
    r'[\u061c\u200b-\u200f\u202a-\u202e\u2060\u2066-\u2069\ufeff]',
  );
  static final _digest = RegExp(r'^[0-9a-f]{32}$');

  factory JarCacheSpec.parse(String raw) {
    final parts = raw.split(';');
    final url = normalizeHostUrl(parts.first.trim());
    for (var i = 1; i + 1 < parts.length; i++) {
      if (parts[i].trim().toLowerCase() != 'md5') continue;
      final original = parts[i + 1].trim().toLowerCase();
      // 某些订阅在摘要尾部带 U+200E。Windows 的 Java 启动器会将它
      // 转成问号，导致 dex2jar 根本无法打开输入或输出路径。
      final cleaned = original.replaceAll(_formatMarks, '').trim();
      if (_digest.hasMatch(cleaned)) {
        return JarCacheSpec._(url, cleaned, original);
      }
    }
    return JarCacheSpec._(url, '', '');
  }

  String get key => md5.isNotEmpty || url.isEmpty
      ? md5
      : crypto.md5.convert(utf8.encode(url)).toString();

  /// 在同一下载锁内复用旧文件。旧名只允许十六进制和格式标记，
  /// 并且文件内容必须与声明相符。保留旧文件供旧版客户端使用。
  Future<bool> reuseLegacyFile(File target) async {
    if (_legacyKey == md5 ||
        _legacyKey.length > 64 ||
        _legacyKey.replaceAll(_formatMarks, '') != md5) {
      return false;
    }
    final old = File(p.join(target.parent.path, '$_legacyKey.jar'));
    try {
      if (await FileSystemEntity.type(old.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await old.length() <= 1024 ||
          (await crypto.md5.bind(old.openRead()).first).toString() != md5 ||
          await target.exists()) {
        return false;
      }
      await old.copy(target.path);
      return true;
    } on FileSystemException {
      return false;
    }
  }
}
