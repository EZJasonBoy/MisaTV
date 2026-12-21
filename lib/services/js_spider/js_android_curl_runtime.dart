// ADR 003 §8.2 / §9.1：安卓内置 curl 运行时的一次性解析与资产释放。
//
// 职责（仅主 isolate 调用）：
//   1. 经 MethodChannel(com.kniephos.kniephos/node)#nativeLibraryDir 取得系统
//      解压 jniLibs 的目录，拼出可执行文件 <dir>/libcurl.so（PIE curl 改名而来）；
//   2. 把 assets/curl_runtime/cacert.pem 释放到 ApplicationSupport/curl_runtime/，
//      供 curl --cacert 使用（不依赖系统 CA 目录）；
//   3. 确保临时目录 <Temporary>/kniephos_js 存在（curl -D/-o 产物文件）；
//   4. 任一环节失败都记录 AppLog 并返回 null，由上层安全回退（系统 curl 或
//      curl_unavailable），绝不阻断 JS 蜘蛛 worker 启动。
//
// 非 Android 平台直接返回 null，不触碰 MethodChannel。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart'
    show
        AssetBundle,
        MethodChannel,
        MissingPluginException,
        PlatformException,
        rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/logging/app_log.dart';

/// 与 NodeHostPlugin.CHANNEL 相同；该 channel 同时承载 nodeRuntime 与
/// nativeLibraryDir 两个方法（不新增插件注册）。
const String kAndroidHostChannel = 'com.kniephos.kniephos/node';

/// pubspec.yaml 声明的 CA 资产路径；文件由 tool/prepare_android_curl.py 生成。
const String kAndroidCurlCaAsset = 'assets/curl_runtime/cacert.pem';

/// 系统解压 jniLibs 后，PIE curl 可执行文件按 ADR 003 §7.3 改名为 libcurl.so。
String resolveAndroidCurlExe(String nativeLibraryDir) =>
    p.join(nativeLibraryDir, 'libcurl.so');

/// CA 释放目标：`<ApplicationSupport>/curl_runtime/cacert.pem`。
String androidCurlCaFilePath(Directory supportDirectory) =>
    p.join(supportDirectory.path, 'curl_runtime', 'cacert.pem');

/// JS curl 子进程专用可写临时目录：`<Temporary>/kniephos_js`。
String androidCurlTempDirPath(Directory temporaryDirectory) =>
    p.join(temporaryDirectory.path, 'kniephos_js');

/// spawn worker 所需的三个 curl 注入值（对应 js_spider.dart 的可变字段）。
class AndroidCurlRuntime {
  const AndroidCurlRuntime({
    required this.curlExe,
    required this.caBundle,
    required this.tempDir,
  });

  final String curlExe;
  final String caBundle;
  final String tempDir;
}

/// 进程内只初始化一次；并发的多个 worker slot 共享同一个 in-flight Future。
Future<AndroidCurlRuntime?>? _inflight;
AndroidCurlRuntime? _cached;

/// 仅供单元测试重置单例缓存。
@visibleForTesting
void resetAndroidCurlRuntimeCache() {
  _inflight = null;
  _cached = null;
}

/// CA 文件替换写入器：默认走同目录临时文件 + 尽量原子替换；
/// 测试可注入计数/失败实现（参数仅用于测试，生产不传）。
typedef AndroidCaWriter = Future<void> Function(File target, List<int> bytes);

/// 解析安卓内置 curl 运行时；失败返回 null（调用方按无注入继续）。
///
/// 命名参数仅用于测试注入（channel / 资产 / 目录 / 平台标记 / CA 写入器），
/// 生产调用全部使用默认值。
Future<AndroidCurlRuntime?> ensureAndroidCurlRuntime({
  MethodChannel? channel,
  AssetBundle? bundle,
  Future<Directory> Function()? supportDirectory,
  Future<Directory> Function()? temporaryDirectory,
  bool? isAndroid,
  AndroidCaWriter? caWriter,
}) async {
  final android = isAndroid ?? Platform.isAndroid;
  if (!android) return null;
  final cached = _cached;
  if (cached != null) return cached;

  final task = _inflight ??= _load(
    channel: channel,
    bundle: bundle,
    supportDirectory: supportDirectory,
    temporaryDirectory: temporaryDirectory,
    caWriter: caWriter,
  );
  try {
    final runtime = await task;
    if (runtime != null) _cached = runtime;
    return runtime;
  } finally {
    if (identical(_inflight, task)) _inflight = null;
  }
}

Future<AndroidCurlRuntime?> _load({
  MethodChannel? channel,
  AssetBundle? bundle,
  Future<Directory> Function()? supportDirectory,
  Future<Directory> Function()? temporaryDirectory,
  AndroidCaWriter? caWriter,
}) async {
  const tag = 'js-curl';
  try {
    final hostChannel = channel ?? const MethodChannel(kAndroidHostChannel);
    final nativeLibraryDir = await hostChannel
        .invokeMethod<String>('nativeLibraryDir')
        .timeout(const Duration(seconds: 3));
    if (nativeLibraryDir == null || nativeLibraryDir.isEmpty) {
      AppLog.w(tag, 'nativeLibraryDir 返回空，内置 curl 不可用，回退默认解析');
      return null;
    }

    final curlExe = resolveAndroidCurlExe(nativeLibraryDir);
    if (!await File(curlExe).exists()) {
      // 例如 TV/旧包未包含 main 源集 jniLibs（理论上 main 源集双 flavor 都打包）。
      AppLog.w(tag, '内置 curl 二进制不存在: $curlExe，回退系统 curl/不可用');
      return null;
    }

    final support =
        await (supportDirectory ?? getApplicationSupportDirectory)();
    final caFile = File(androidCurlCaFilePath(support));

    // ADR 003 §16.8：每次初始化都读取 asset 内 CA（约 189KB，可接受）并与
    // 已释放文件做字节级比较。App 升级携带新 CA 时必须覆盖旧文件；长度或内容
    // 不一致（含写一半留下的非空截断文件）也要修复；内容一致则跳过写入，
    // 避免无谓 IO 与 mtime 抖动。
    final assets = bundle ?? rootBundle;
    final caData = await _loadAssetBytes(assets, kAndroidCurlCaAsset);
    if (caData.isEmpty || !_containsCertMarker(caData)) {
      AppLog.w(tag, '内置 CA 资产为空或缺少证书标记，回退默认 CA 解析');
      return null;
    }
    await caFile.parent.create(recursive: true);

    var needsWrite = true;
    if (await caFile.exists()) {
      try {
        final current = await caFile.readAsBytes();
        if (_sameBytes(current, caData)) needsWrite = false;
      } on FileSystemException {
        // 目标不可读（例如被目录占位）：继续走替换写入，失败由外层 catch 回退。
        needsWrite = true;
      }
    }
    if (needsWrite) {
      await (caWriter ?? _writeCaAtomically)(caFile, caData);
      AppLog.i(tag, '内置 CA 已释放/更新 path=${caFile.path} bytes=${caData.length}');
    }

    // 写后校验：必须存在、非空且至少含一个 PEM 证书块，防止截断/伪 CA 被使用。
    if (!await caFile.exists()) {
      AppLog.w(tag, 'CA 释放后不存在: ${caFile.path}，回退默认 CA 解析');
      return null;
    }
    final onDisk = await caFile.readAsBytes();
    if (onDisk.isEmpty || !_containsCertMarker(onDisk)) {
      AppLog.w(tag, 'CA 释放后内容无效（空或缺少证书标记）: ${caFile.path}，回退默认 CA 解析');
      return null;
    }

    final tempBase = await (temporaryDirectory ?? getTemporaryDirectory)();
    final tempDir = Directory(androidCurlTempDirPath(tempBase));
    await tempDir.create(recursive: true);

    AppLog.i(
      tag,
      '安卓内置 curl 就绪 exe=$curlExe ca=${caFile.path} temp=${tempDir.path}',
    );
    return AndroidCurlRuntime(
      curlExe: curlExe,
      caBundle: caFile.path,
      tempDir: tempDir.path,
    );
  } on MissingPluginException catch (error) {
    AppLog.w(tag, 'nativeLibraryDir 通道未注册，回退默认解析: $error');
    return null;
  } on PlatformException catch (error, stack) {
    AppLog.w(
      tag,
      'nativeLibraryDir 通道错误 code=${error.code} message=${error.message}',
      error,
      stack,
    );
    return null;
  } catch (error, stack) {
    // 资产缺失 / 文件 IO / 超时等任何意外都不允许阻断 worker 启动。
    AppLog.w(tag, '安卓 curl 运行时初始化失败，安全回退: $error', error, stack);
    return null;
  }
}

Future<Uint8List> _loadAssetBytes(AssetBundle bundle, String key) async {
  final data = await bundle.load(key);
  return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}

/// 定长字节比较；CA 约 189KB，逐字节比较成本可忽略，不引入 crypto 依赖。
bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 只检查是否至少含一个 PEM 证书块标记（CA bundle 可含多张证书）。
bool _containsCertMarker(List<int> bytes) {
  const marker = 'BEGIN CERTIFICATE';
  final pattern = marker.codeUnits;
  if (bytes.length < pattern.length) return false;
  for (var i = 0; i <= bytes.length - pattern.length; i++) {
    var matched = true;
    for (var j = 0; j < pattern.length; j++) {
      if (bytes[i + j] != pattern[j]) {
        matched = false;
        break;
      }
    }
    if (matched) return true;
  }
  return false;
}

/// 同目录唯一临时文件写入（flush + 关闭）后替换目标，避免截断文件被使用。
///
/// POSIX `rename(2)` 可原子覆盖已存在文件；Windows 上 rename 对已存在目标
/// 可能失败，此时退化为「删除目标后 rename」。删除与重命名之间存在极小窗口，
/// 但目标位于本应用私有 support 目录、且仅主 isolate 初始化时调用一次，
/// 风险可接受；调用方还会在替换后回读校验内容。
Future<void> _writeCaAtomically(File target, List<int> bytes) async {
  final dir = target.parent;
  final token = '$pid-${DateTime.now().microsecondsSinceEpoch}';
  final tmp = File(p.join(dir.path, '.${p.basename(target.path)}.tmp-$token'));
  try {
    // writeAsBytes(flush: true) 内部完成 open/write/flush/close。
    await tmp.writeAsBytes(bytes, flush: true);
    try {
      await tmp.rename(target.path);
    } on FileSystemException {
      // Windows 等平台 rename 不能覆盖已存在文件（或目录占位）：删后重试一次。
      if (await target.exists()) {
        await target.delete();
      }
      await tmp.rename(target.path);
    }
  } finally {
    if (await tmp.exists()) {
      try {
        await tmp.delete();
      } catch (_) {
        // 临时文件清理失败不影响主结果；下次初始化使用新的唯一 token。
      }
    }
  }
}
