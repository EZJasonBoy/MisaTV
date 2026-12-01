/// 随包运行时：Windows 放在 `<exe>/runtime/<name>`，macOS 放在
/// `<app>/Contents/Resources/runtime/<name>`。安装时优先从这里复制，
/// 不再走网络下载；随包缺失才回落原有的下载逻辑。
///
/// 之所以「复制」而不是直接使用：安装目录里还要写 shims、版本标记和缓存，
/// 直接指向程序目录会在只读安装位置失败。
library;

import 'dart:io';

import 'package:path/path.dart' as p;

class BundledRuntime {
  const BundledRuntime._();

  /// 随包目录；不存在或非桌面平台返回 null。
  /// [exeDir] 仅供测试注入；注入时跳过平台限制。
  static Directory? locate(String name, {String? exeDir}) {
    if (!Platform.isWindows && !Platform.isMacOS && exeDir == null) return null;
    try {
      final base = exeDir ?? File(Platform.resolvedExecutable).parent.path;
      for (final root in [
        p.join(base, 'runtime'),
        p.join(base, '..', 'Resources', 'runtime'),
      ]) {
        final dir = Directory(p.join(root, name));
        if (dir.existsSync()) return dir;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 把 `<exe>/runtime/<name>` 复制到 target。
  /// 仅补充缺失文件，不覆盖用户目录中已有的文件；返回 true 表示随包内容已复制。
  static bool seed(String name, Directory target, {String? exeDir}) {
    final src = locate(name, exeDir: exeDir);
    if (src == null) return false;
    try {
      _copyTree(src, target);
      return true;
    } catch (_) {
      return false;
    }
  }

  static void _copyTree(Directory src, Directory dst) {
    dst.createSync(recursive: true);
    for (final entity in src.listSync()) {
      final dest = p.join(dst.path, p.basename(entity.path));
      if (entity is Directory) {
        _copyTree(entity, Directory(dest));
      } else if (entity is File) {
        if (!File(dest).existsSync()) {
          entity.copySync(dest);
          if (!Platform.isWindows) {
            final mode = entity.statSync().mode & 0x777;
            if (mode & 0x111 != 0) {
              Process.runSync('/bin/chmod', [mode.toRadixString(8), dest]);
            }
          }
        }
      }
    }
  }
}
