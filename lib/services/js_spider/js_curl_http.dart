/// ADR 003 阶段 1：可测试的纯 Dart curl HTTP 运行器抽象。
///
/// 本文件把原 `js_spider_worker.dart` 内联的 `_curl`（路径选择 / 参数构造 /
/// 进程执行 / 响应解析 / 失败分类）拆成可注入、可单测的组件，**不改变**
/// `_handleNet` / `_handleModule` 对 JS 的 JSON 契约，也不改变 Windows 与
/// 非 Android 平台的既有 curl 行为：
///
/// - [JsCurlLocator]：纯路径决策，platform / env / 文件存在谓词均可注入；
/// - [buildJsCurlCommand]：纯函数参数构造，默认值与历史 argv 逐一对齐；
/// - [JsProcessRunner] + [ProcessJsProcessRunner]：进程执行抽象，测试放假实现；
/// - [JsCurlHttp]：编排执行、`-k` 证书重试、状态码/header/body 解析与失败分类。
///
/// 诊断字段（[JsCurlResponse.failureKind] 等）只进 Dart 侧日志，**不得**塞进
/// `__net` 对 JS 的返回体（ADR 003 §7.7-3）。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// `--dart-define=MISA_JS_CURL=<路径|0>` 编译期覆盖（调试 / CI / 应急）。
const String kMisaJsCurlDefine = String.fromEnvironment('MISA_JS_CURL');

/// 失败原因码（ADR 003 §7.7-1）。仅用于 Dart 侧诊断与日志，不进 JS 契约。
abstract final class JsCurlFailureKind {
  static const String curlUnavailable = 'curl_unavailable';
  static const String spawnError = 'spawn_error';
  static const String timeout = 'timeout';
  static const String dns = 'dns';
  static const String tls = 'tls';
  static const String connection = 'connection';
  static const String http4xx = 'http_4xx';
  static const String http5xx = 'http_5xx';
  static const String emptyBody = 'empty_body';
  static const String nonzeroExit = 'nonzero_exit';

  /// 临时目录无法创建 / 不可写（ADR 003 §15-2）。仅诊断，不进 JS 契约。
  static const String tempDirError = 'temp_dir_error';
}

/// curl 可执行文件来源标记，便于在日志里区分注入 / 系统回退 / 平台默认。
abstract final class JsCurlSource {
  static const String override = 'override';
  static const String injected = 'injected';
  static const String platform = 'platform';
  static const String system = 'system';
  static const String killSwitch = 'kill_switch';
  static const String unavailable = 'unavailable';
}

/// 进程执行结果（字节保留，避免 stdout 字符串解码破坏 `%{http_code}` 与二进制）。
class JsProcResult {
  const JsProcResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
  });

  final int exitCode;
  final List<int> stdout;
  final List<int> stderr;
}

/// 进程执行抽象：生产用 [ProcessJsProcessRunner] 包 `Process.runSync`，
/// 单元测试注入假实现（禁止访问真实外网）。
abstract interface class JsProcessRunner {
  JsProcResult runSync(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    Directory? workingDirectory,
  });
}

/// 默认进程执行器：与原 worker 一致使用参数数组（不经 shell），
/// `stdoutEncoding/stderrEncoding` 为 null，拿到原始字节。
class ProcessJsProcessRunner implements JsProcessRunner {
  const ProcessJsProcessRunner();

  @override
  JsProcResult runSync(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    Directory? workingDirectory,
  }) {
    final result = Process.runSync(
      executable,
      arguments,
      stdoutEncoding: null,
      stderrEncoding: null,
      environment: environment,
      workingDirectory: workingDirectory?.path,
    );
    return JsProcResult(
      exitCode: result.exitCode,
      stdout: (result.stdout as List?)?.cast<int>() ?? const <int>[],
      stderr: (result.stderr as List?)?.cast<int>() ?? const <int>[],
    );
  }
}

/// 路径解析结果：可执行路径 + 来源（[JsCurlSource]）。
class JsCurlResolution {
  const JsCurlResolution(this.executable, this.source);

  final String executable;
  final String source;

  /// 空路径表示被 kill-switch 显式禁用。
  bool get isDisabled => executable.isEmpty;
}

/// 默认文件存在谓词（真实文件系统）。
bool jsCurlDefaultExists(String path) {
  try {
    return File(path).existsSync();
  } catch (_) {
    return false;
  }
}

/// 纯路径决策（ADR 003 §7.2 顺序）：
///
/// 1. `--dart-define` / 环境变量 `MISA_JS_CURL` 覆盖（值 `0` 为应急 kill-switch）；
/// 2. worker spawn 注入的 [injectedExe]（阶段 2 Android 主路径）；
/// 3. 平台默认：Windows `curl.exe`（走 PATH），macOS/Linux `/usr/bin/curl`；
/// 4. Android 工程回退探测 `/system/bin/curl`（存在谓词命中才用，标记 system）；
/// 5. Android 全部缺失：返回 null（不再尝试 `/usr/bin/curl`）。
class JsCurlLocator {
  const JsCurlLocator();

  JsCurlResolution? resolve({
    required String operatingSystem,
    String? injectedExe,
    Map<String, String> environment = const <String, String>{},
    String? compileTimeDefine = kMisaJsCurlDefine,
    bool Function(String path)? existsAndExecutable,
  }) {
    final exists = existsAndExecutable ?? jsCurlDefaultExists;

    // 1) 编译期覆盖优先于环境变量（构建时显式指定，最确定）。
    final define = (compileTimeDefine ?? '').trim();
    final envOverride = (environment['MISA_JS_CURL'] ?? '').trim();
    final override = define.isNotEmpty ? define : envOverride;
    if (override.isNotEmpty) {
      if (override == '0') {
        return const JsCurlResolution('', JsCurlSource.killSwitch);
      }
      return JsCurlResolution(override, JsCurlSource.override);
    }

    // 2) spawn 注入（Android nativeLibraryDir/libcurl.so 为权威来源）。
    final injected = injectedExe?.trim();
    if (injected != null && injected.isNotEmpty && exists(injected)) {
      return JsCurlResolution(injected, JsCurlSource.injected);
    }

    // 3) 桌面 / 其他 POSIX 平台默认（保持历史行为）。
    if (operatingSystem == 'windows') {
      return const JsCurlResolution('curl.exe', JsCurlSource.platform);
    }
    if (operatingSystem == 'macos' || operatingSystem == 'linux') {
      return const JsCurlResolution('/usr/bin/curl', JsCurlSource.platform);
    }

    // 4) Android 工程机 / 特殊 ROM 的系统 curl 回退探测（不作为支持依赖）。
    if (operatingSystem == 'android') {
      const systemCurl = '/system/bin/curl';
      if (exists(systemCurl)) {
        return const JsCurlResolution(systemCurl, JsCurlSource.system);
      }
      // 5) 不再回退 /usr/bin/curl，避免无意义 ENOENT 与误导日志。
      return null;
    }

    // 未知平台保持历史非 Windows 兜底。
    return const JsCurlResolution('/usr/bin/curl', JsCurlSource.platform);
  }
}

/// URL 规范化：交给 Dart [Uri] 处理中文路径/参数；已存在的 `%XX` 不二次编码。
/// 对应原 `js_spider_worker.dart:548-550`（虎牙中文 URL 404/卡住回归）。
String normalizeJsCurlUrl(String url) => Uri.tryParse(url)?.toString() ?? url;

/// 日志专用 URL 脱敏（ADR 003 §7.7）：只保留 `scheme://host[:port]/path`，
/// 去掉 userinfo（`user:pass@`）、query 与 fragment——JS 源的 query 常携带
/// token / 签名，不能进日志。解析失败时退化为字符串级裁剪，绝不抛异常。
String jsCurlSafeUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri != null && uri.hasScheme && uri.host.isNotEmpty) {
    final authority = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
    return '${uri.scheme}://$authority${uri.path}';
  }
  var s = url;
  final queryAt = s.indexOf('?');
  if (queryAt >= 0) s = s.substring(0, queryAt);
  final fragmentAt = s.indexOf('#');
  if (fragmentAt >= 0) s = s.substring(0, fragmentAt);
  final schemeAt = s.indexOf('://');
  if (schemeAt >= 0) {
    final authorityStart = schemeAt + 3;
    final slashAt = s.indexOf('/', authorityStart);
    final authorityEnd = slashAt < 0 ? s.length : slashAt;
    final at = s.lastIndexOf('@', authorityEnd);
    if (at >= authorityStart) {
      s = s.substring(0, authorityStart) + s.substring(at + 1);
    }
  }
  return s;
}

/// 一次 curl 调用的纯参数构造产物。
class JsCurlCommand {
  const JsCurlCommand({
    required this.arguments,
    required this.requestUrl,
    required this.headPath,
    required this.bodyPath,
    this.payloadPath,
  });

  /// 完整 argv（不含可执行文件本身）。
  final List<String> arguments;

  /// 最终传入 `--url` 的（已规范化）地址。
  final String requestUrl;

  /// `-D` 响应头文件路径。
  final String headPath;

  /// `-o` 二进制 body 文件路径。
  final String bodyPath;

  /// `--data-binary @file` 的请求体文件路径（无 body 时为 null）。
  final String? payloadPath;
}

/// 统一规划 curl 产物文件名（ADR 003 §15-1）。
///
/// [fileToken] 为空时保持历史 `h<seq>.txt` 命名（纯函数默认，兼容旧断言）；
/// 非空时插入实例 token：`h_<token>_<seq>.txt`，使多个 worker isolate 共享
/// 同一临时目录时，各自的头 / body / 请求体文件互不同名、不串读。
String jsCurlArtifactPath(
  String tempDirPath,
  String kind,
  String fileToken,
  int seq,
  String extension,
) {
  final name = fileToken.isEmpty
      ? '$kind$seq$extension'
      : '${kind}_${fileToken}_$seq$extension';
  return p.join(tempDirPath, name);
}

/// 纯函数构造 curl argv（从原 `_curl` 的 `buildArgs` 逐行迁移，不改默认值）。
///
/// 文件路径由调用方按 [seq] 与临时目录规划；请求体仅在此给出路径，
/// 实际字节由 [JsCurlHttp] 在执行前写入（与历史「构造参数时写 d$seq.txt」等价）。
JsCurlCommand buildJsCurlCommand({
  required String requestUrl,
  required String tempDirPath,
  required int seq,
  required String method,
  required Map<String, String> headers,
  required String body,
  required int timeoutMs,
  required bool redirect,
  bool insecure = false,
  // ADR 003 §16.12：模块代码下载通道传 true，为 curl 加 --proto/--proto-redir
  // 仅 https 限制，防止 https 初始 URL 被 30x 降级到明文 http 后仍下载执行。
  // 默认 false：普通业务网络通道的 http/https/重定向行为保持不变。
  bool httpsOnlyRedirects = false,
  String? caBundle,
  String fileToken = '',
}) {
  final headPath = jsCurlArtifactPath(tempDirPath, 'h', fileToken, seq, '.txt');
  final bodyPath = jsCurlArtifactPath(tempDirPath, 'b', fileToken, seq, '.bin');
  final payloadPath = jsCurlArtifactPath(
    tempDirPath,
    'd',
    fileToken,
    seq,
    '.txt',
  );

  // 超时钳制与历史完全一致：整体 3–120s，连接超时再钳到 3–20s。
  final timeoutSec = (timeoutMs / 1000).ceil().clamp(3, 120);
  final effectiveHeaders = <String, String>{
    'User-Agent': 'okhttp/4.12.0',
    'Accept': '*/*',
    'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
    ...headers,
  };

  final args = <String>[
    '-sS',
    '--connect-timeout',
    '${timeoutSec.clamp(3, 20)}',
    '--max-time',
    '$timeoutSec',
    '-D',
    headPath,
    '-o',
    bodyPath,
    '-w',
    '\n%{http_code}',
  ];
  if (redirect) {
    args.addAll(['-L', '--max-redirs', '8']);
  }
  if (httpsOnlyRedirects) {
    // `-all,https`：先禁用全部协议，再仅启用 https（curl 8.24 逗号协议列表
    // 语法，裸协议名等同 +https）。--proto 约束初始请求，--proto-redir 约束
    // 每一跳重定向；https→http 的 30x 会被 curl 以非零退出拒绝（不跟随明文）。
    args.addAll(['--proto', '-all,https', '--proto-redir', '-all,https']);
  }
  final ca = caBundle?.trim();
  if (ca != null && ca.isNotEmpty) {
    args.addAll(['--cacert', ca]);
  }
  if (insecure) args.add('-k');

  final m = method.toLowerCase();
  if (m == 'post') {
    args.addAll(['-X', 'POST']);
  } else if (m == 'head' || m == 'header') {
    args.add('--head');
  }
  effectiveHeaders.forEach((k, v) {
    args.addAll(['-H', '$k: $v']);
  });

  String? plannedPayload;
  if (body.isNotEmpty && m != 'head' && m != 'header') {
    plannedPayload = payloadPath;
    args.addAll(['--data-binary', '@$payloadPath']);
  }
  args.addAll(['--url', requestUrl]);

  return JsCurlCommand(
    arguments: args,
    requestUrl: requestUrl,
    headPath: headPath,
    bodyPath: bodyPath,
    payloadPath: plannedPayload,
  );
}

/// 解析 `-D` 头文件：多段（100/302/200）时取最后一个含 `http/` 的块。
/// 同名 header 以后出现者覆盖（与原 `_parseHeaders` 一致）。
Map<String, String> parseJsCurlHeaders(String raw) {
  final blocks = raw.split(RegExp(r'\r?\n\r?\n'));
  var last = '';
  for (final block in blocks) {
    if (block.trim().isEmpty) continue;
    if (block.toLowerCase().contains('http/')) last = block;
  }
  final out = <String, String>{};
  for (final line in last.split(RegExp(r'\r?\n'))) {
    final idx = line.indexOf(':');
    if (idx <= 0) continue;
    final key = line.substring(0, idx).trim().toLowerCase();
    final value = line.substring(idx + 1).trim();
    if (key.isNotEmpty) out[key] = value;
  }
  return out;
}

/// 从 stdout（`-w '\n%{http_code}'`）解析末尾状态码；无换行尾行时返回 0。
/// 对齐原 `js_spider_worker.dart:636-640` 的 `lastIndexOf('\n')` 口径。
int parseJsCurlStatusCode(List<int> stdoutBytes) {
  final out = utf8.decode(stdoutBytes, allowMalformed: true);
  final idx = out.lastIndexOf('\n');
  if (idx < 0) return 0;
  return int.tryParse(out.substring(idx + 1).trim()) ?? 0;
}

/// stderr 诊断脱敏 + 截断（ADR 003 §7.7-1：≤500 字符，不记 Cookie/Authorization）。
String sanitizeJsCurlDiagnostic(String text) {
  var s = text.trim();
  // 注意：Dart `replaceAll` 的替换串是字面量，不会展开 `$1` 捕获组，
  // 必须用 replaceAllMapped 回调回填命中的关键字（保留原大小写）。
  s = s.replaceAllMapped(
    RegExp(r'(authorization|cookie)\s*:\s*[^\r\n]*', caseSensitive: false),
    (m) => '${m.group(1)}: ***',
  );
  s = s.replaceAllMapped(
    RegExp(r'https?://[^\s]+', caseSensitive: false),
    (m) => jsCurlSafeUrl(m[0]!),
  );
  if (s.length > 500) s = s.substring(0, 500);
  return s;
}

/// spawn 失败的安全摘要（ADR 003 §16.10 安全返工）。
///
/// `ProcessException.toString()` 会拼接完整 Command 与 argv（其中 `-H` 可能
/// 携带 `Cookie:` / `Authorization:` 等敏感头值，URL 也可能带 token），因此
/// 这里**绝不**整体 toString、也不读取 `arguments`：对 [ProcessException] 只
/// 保留运行时类型、受控 `message`、`errorCode` 与可执行文件 basename；其他
/// 对象只给 `runtimeType` 加受控 message 字段（取不到就只有类型）。结果再
/// 统一过 [sanitizeJsCurlDiagnostic]（脱敏 + 500 字截断）。
String summarizeJsCurlSpawnError(Object error, {String? executable}) {
  final String raw;
  if (error is ProcessException) {
    final exe = error.executable.isNotEmpty
        ? error.executable
        : (executable ?? '');
    final exeName = exe.isEmpty ? '-' : p.basename(exe);
    raw =
        'ProcessException: ${error.message} '
        '(exe=$exeName, errorCode=${error.errorCode})';
  } else {
    final message = _safeExceptionMessage(error);
    raw = (message == null || message.isEmpty)
        ? error.runtimeType.toString()
        : '${error.runtimeType}: $message';
  }
  return sanitizeJsCurlDiagnostic('进程启动失败 $raw');
}

/// 只从 Dart 核心异常的受控 `message` 字段取文本；未知类型返回 null，
/// 避免对可能内含 argv 的异常整体 `toString()`。
String? _safeExceptionMessage(Object error) {
  if (error is StateError) return error.message;
  if (error is ArgumentError) return error.message?.toString();
  if (error is FormatException) return error.message;
  if (error is FileSystemException) return error.message;
  return null;
}

/// 按 curl 退出码 / stderr 关键字做粗粒度失败分类（仅诊断，不改变返回语义）。
String classifyJsCurlFailure({
  required int exitCode,
  required String stderr,
  required int status,
  required bool bodyEmpty,
}) {
  final s = stderr.toLowerCase();
  if (exitCode == 28 ||
      s.contains('timeout') ||
      s.contains('timed out') ||
      s.contains('operation timed out')) {
    return JsCurlFailureKind.timeout;
  }
  if (exitCode == 6 ||
      s.contains('could not resolve') ||
      s.contains('resolve host') ||
      s.contains('name or service not known') ||
      s.contains('could not resolve host')) {
    return JsCurlFailureKind.dns;
  }
  if (exitCode == 60 ||
      exitCode == 51 ||
      s.contains('ssl') ||
      s.contains('certificate')) {
    return JsCurlFailureKind.tls;
  }
  if (exitCode == 7 ||
      s.contains('failed to connect') ||
      s.contains('connection refused') ||
      s.contains('could not connect') ||
      s.contains('connection timed out')) {
    return JsCurlFailureKind.connection;
  }
  if (status >= 500 && status < 600) return JsCurlFailureKind.http5xx;
  if (status >= 400 && status < 500) return JsCurlFailureKind.http4xx;
  if (bodyEmpty && status >= 200 && status < 400) {
    return JsCurlFailureKind.emptyBody;
  }
  if (exitCode != 0) return JsCurlFailureKind.nonzeroExit;
  return JsCurlFailureKind.emptyBody;
}

/// 一次 curl HTTP 调用的结果（字段与原 `_CurlResult` 对齐，另带诊断字段）。
class JsCurlResponse {
  const JsCurlResponse({
    required this.status,
    required this.headers,
    required this.bodyBytes,
    this.failureKind,
    this.stderrTail,
    this.insecureFallbackUsed = false,
    this.insecureFallbackBlocked = false,
    this.exitCode = -1,
    this.executable,
    this.executableSource,
    this.attempts = 0,
  });

  /// 0 表示无有效 HTTP 状态（进程 / TLS / DNS / 执行器不可用）。
  final int status;
  final Map<String, String> headers;
  final Uint8List bodyBytes;

  /// [JsCurlFailureKind] 之一；成功且无诊断时为 null。仅诊断，不进 JS 契约。
  final String? failureKind;
  final String? stderrTail;

  /// 是否发生过 SSL 证书错误后的 `-k` 重试（不得静默，ADR 003 决策 4）。
  final bool insecureFallbackUsed;

  /// 首次 TLS 失败本可 `-k` 重试，但被通道策略禁止（模块代码下载 fail-closed，
  /// ADR 003 §16.10）；此时 [insecureFallbackUsed] 必为 false、[attempts]==1。
  /// 仅诊断，不进 JS JSON 契约。
  final bool insecureFallbackBlocked;

  /// 末次进程退出码；未启动进程时为 -1。
  final int exitCode;
  final String? executable;
  final String? executableSource;

  /// 实际启动进程次数（1 正常；2 发生 `-k` 重试；0 执行器不可用）。
  final int attempts;

  /// 与原 worker 日志条件 `result == null || exitCode != 0 || status == 0` 对齐。
  bool get transportFailed => attempts == 0 || exitCode != 0 || status == 0;
}

/// curl 运行器：负责临时目录、路径解析、参数构造、进程执行、重试与响应解析。
///
/// 一个 worker isolate 持有一个实例（复用临时目录与自增序号）；测试可注入
/// [runner] / [operatingSystem] / [environment] / 文件谓词 / 临时目录。
class JsCurlHttp {
  JsCurlHttp({
    JsProcessRunner? runner,
    JsCurlLocator? locator,
    this.curlExe,
    this.caBundle,
    this.tempDirPath,
    String? fileToken,
    String? operatingSystem,
    Map<String, String>? environment,
    bool Function(String path)? existsAndExecutable,
    String? compileTimeDefine,
  }) : fileToken = (fileToken == null || fileToken.isEmpty)
           ? _generateFileToken()
           : fileToken,
       runner = runner ?? const ProcessJsProcessRunner(),
       locator = locator ?? const JsCurlLocator(),
       operatingSystem = operatingSystem ?? Platform.operatingSystem,
       environment = environment ?? Platform.environment,
       existsAndExecutable = existsAndExecutable ?? jsCurlDefaultExists,
       compileTimeDefine = compileTimeDefine ?? kMisaJsCurlDefine;

  /// 本实例产物文件名中的隔离 token（ADR 003 §15-1）。
  final String fileToken;

  /// 生成文件系统安全的实例 token：微秒时间戳 base36 + 非加密随机数 base36。
  /// 不依赖 pid；共享目录内只需极低碰撞概率，调用序号仍在文件名尾部递增。
  static String _generateFileToken() {
    final us = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final rnd = Random().nextInt(0x3fffffff).toRadixString(36);
    return '$us$rnd';
  }

  final JsProcessRunner runner;
  final JsCurlLocator locator;

  /// spawn 注入的 curl 绝对路径（阶段 2 Android 主路径）；null 走解析顺序。
  final String? curlExe;

  /// 注入的 CA bundle 绝对路径；非空时加 `--cacert` 与 `SSL_CERT_FILE`。
  final String? caBundle;

  /// 注入的 worker 可写临时目录；null 回退 `Directory.systemTemp/kniephos_js_*`。
  final String? tempDirPath;

  final String operatingSystem;
  final Map<String, String> environment;
  final bool Function(String path) existsAndExecutable;
  final String? compileTimeDefine;

  int _tempSeq = 0;
  Directory? _tempDir;

  Directory _ensureTempDir() {
    final cached = _tempDir;
    if (cached != null && cached.existsSync()) return cached;
    final injected = tempDirPath?.trim();
    final dir = (injected != null && injected.isNotEmpty)
        ? Directory(injected)
        : Directory(
            p.join(
              Directory.systemTemp.path,
              'kniephos_js_${DateTime.now().microsecondsSinceEpoch}',
            ),
          );
    dir.createSync(recursive: true);
    _tempDir = dir;
    return dir;
  }

  /// 发起一次同步 HTTP 调用。命名参数与原 `_JsWorker._curl` 完全一致，
  /// 便于 worker 薄委托与逐行语义比对。
  JsCurlResponse call({
    required String url,
    required String method,
    required Map<String, String> headers,
    required String body,
    required int timeoutMs,
    required bool redirect,
    // ADR 003 §16.10：普通业务网络通道允许证书失败后 -k 兼容重试一次（默认，
    // 保持历史行为）；JS 模块/ESM 代码下载通道必须传 false，TLS 失败 fail-closed，
    // 避免 MITM 注入会被 QuickJS 执行的代码。
    bool allowInsecureFallback = true,
    // ADR 003 §16.12：模块代码下载通道传 true，argv 增加 --proto/--proto-redir
    // 仅 https，封堵 https→http 重定向降级；普通 net 默认 false 不受影响。
    bool httpsOnlyRedirects = false,
  }) {
    final requestUrl = normalizeJsCurlUrl(url);

    final resolution = locator.resolve(
      operatingSystem: operatingSystem,
      injectedExe: curlExe,
      environment: environment,
      compileTimeDefine: compileTimeDefine,
      existsAndExecutable: existsAndExecutable,
    );
    if (resolution == null || resolution.isDisabled) {
      return JsCurlResponse(
        status: 0,
        headers: const <String, String>{},
        bodyBytes: Uint8List(0),
        failureKind: JsCurlFailureKind.curlUnavailable,
        stderrTail: sanitizeJsCurlDiagnostic(
          'curl 可执行文件不可用（os=$operatingSystem'
          '${resolution?.source == JsCurlSource.killSwitch ? ', kill-switch=MISA_JS_CURL=0' : ''}）',
        ),
        executable: resolution?.executable,
        executableSource: resolution?.source ?? JsCurlSource.unavailable,
      );
    }
    final curl = resolution.executable;

    final Directory temp;
    try {
      temp = _ensureTempDir();
    } catch (e) {
      // 临时目录无法创建 / 不可写不得穿透同步桥（ADR 003 §15-2）：
      // 返回 status=0 失败结果，worker 既有逻辑会转成 ok:false 的 JS 契约。
      return JsCurlResponse(
        status: 0,
        headers: const <String, String>{},
        bodyBytes: Uint8List(0),
        failureKind: JsCurlFailureKind.tempDirError,
        stderrTail: sanitizeJsCurlDiagnostic('curl 临时目录不可用: $e'),
        executable: curl,
        executableSource: resolution.source,
      );
    }
    final seq = ++_tempSeq;
    final effectiveCa = caBundle?.trim();
    final procEnvironment = (effectiveCa != null && effectiveCa.isNotEmpty)
        ? <String, String>{'SSL_CERT_FILE': effectiveCa}
        : null;

    JsCurlCommand buildPlan(bool insecure) {
      final plan = buildJsCurlCommand(
        requestUrl: requestUrl,
        tempDirPath: temp.path,
        fileToken: fileToken,
        seq: seq,
        method: method,
        headers: headers,
        body: body,
        timeoutMs: timeoutMs,
        redirect: redirect,
        insecure: insecure,
        caBundle: effectiveCa,
        httpsOnlyRedirects: httpsOnlyRedirects,
      );
      // 与历史实现一致：构造参数时把请求体以原始字符串（UTF-8）写入 d$seq.txt。
      final payloadPath = plan.payloadPath;
      if (payloadPath != null) {
        try {
          File(payloadPath).writeAsStringSync(body);
        } catch (_) {
          // 写 body 文件失败交给随后的 curl 非零退出 / 空 body 表达。
        }
      }
      return plan;
    }

    JsProcResult? proc;
    Object? spawnError;
    var attempts = 0;
    var insecureUsed = false;
    var insecureBlocked = false;
    try {
      var plan = buildPlan(false);
      attempts += 1;
      proc = runner.runSync(curl, plan.arguments, environment: procEnvironment);

      final firstStderr = utf8.decode(proc.stderr, allowMalformed: true);
      final sslFailed =
          proc.exitCode != 0 &&
          (firstStderr.contains('SSL') || firstStderr.contains('certificate'));
      if (sslFailed && allowInsecureFallback) {
        // 保留历史兼容行为：证书错误后自动加 -k 重试一次；但必须留痕。
        insecureUsed = true;
        plan = buildPlan(true);
        attempts += 1;
        proc = runner.runSync(
          curl,
          plan.arguments,
          environment: procEnvironment,
        );
      } else if (sslFailed) {
        // 模块代码下载通道：禁止 -k 降级，不启动第二次进程，保留首次 TLS 失败
        // 响应（exit 60 等会被分类为 tls），由上层转成 {ok:false}。
        insecureBlocked = true;
      }
    } catch (e) {
      // ENOENT / ProcessException / 假 runner 抛错都不向上冒泡，
      // 与原 `catch (_) { result = null; }` 一致，由 status=0 表达失败。
      spawnError = e;
      proc = null;
    }

    var status = 0;
    var exitCode = -1;
    var stderrText = '';
    if (proc != null) {
      exitCode = proc.exitCode;
      stderrText = utf8.decode(proc.stderr, allowMalformed: true);
      status = parseJsCurlStatusCode(proc.stdout);
    } else if (spawnError != null) {
      // ADR 003 §16.10：不得直接 '$spawnError'——ProcessException.toString()
      // 会拼接完整 argv（含 -H 的 Cookie/Authorization）。只取安全摘要。
      stderrText = summarizeJsCurlSpawnError(spawnError, executable: curl);
    }

    Uint8List bytes = Uint8List(0);
    final bodyFile = File(
      jsCurlArtifactPath(temp.path, 'b', fileToken, seq, '.bin'),
    );
    final headFile = File(
      jsCurlArtifactPath(temp.path, 'h', fileToken, seq, '.txt'),
    );
    final payloadFile = File(
      jsCurlArtifactPath(temp.path, 'd', fileToken, seq, '.txt'),
    );
    try {
      if (bodyFile.existsSync()) bytes = bodyFile.readAsBytesSync();
    } catch (_) {
      bytes = Uint8List(0);
    }
    var headerText = '';
    try {
      if (headFile.existsSync()) {
        headerText = utf8.decode(
          headFile.readAsBytesSync(),
          allowMalformed: true,
        );
      }
    } catch (_) {
      headerText = '';
    }

    try {
      if (headFile.existsSync()) headFile.deleteSync();
      if (bodyFile.existsSync()) bodyFile.deleteSync();
      if (payloadFile.existsSync()) payloadFile.deleteSync();
    } catch (_) {
      // 临时文件清理失败忽略（与历史一致）。
    }

    final headersMap = parseJsCurlHeaders(headerText);
    final sanitizedStderr = sanitizeJsCurlDiagnostic(stderrText);

    String? failureKind;
    final bool noProcess = proc == null;
    if (noProcess) {
      failureKind = JsCurlFailureKind.spawnError;
    } else if (exitCode != 0 || status == 0 || status >= 400) {
      failureKind = classifyJsCurlFailure(
        exitCode: exitCode,
        stderr: stderrText,
        status: status,
        bodyEmpty: bytes.isEmpty,
      );
    } else if (bytes.isEmpty &&
        method.toLowerCase() != 'head' &&
        method.toLowerCase() != 'header') {
      failureKind = JsCurlFailureKind.emptyBody;
    }

    return JsCurlResponse(
      status: status,
      headers: headersMap,
      bodyBytes: bytes,
      failureKind: failureKind,
      stderrTail: sanitizedStderr,
      insecureFallbackUsed: insecureUsed,
      insecureFallbackBlocked: insecureBlocked,
      exitCode: exitCode,
      executable: curl,
      executableSource: resolution.source,
      attempts: attempts,
    );
  }
}
