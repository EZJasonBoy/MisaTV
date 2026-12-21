import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

// GBK/GB2312/GB18030 用 charset 的常量映射字节解码器（与字幕解码同一已验证方案）；
// 不使用 gbk_codec：其顶层 gbk 是合并码模型，gbk_bytes 又在首次使用时惰性构造大表。
import 'package:charset/charset.dart' show gbk;
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter_js/flutter_js.dart';
import 'package:path/path.dart' as p;

import '../../core/utils/file_url.dart';
import 'esm_transform.dart';
import 'js_bootstrap.dart';
import 'js_curl_http.dart';

/// 后台 JS 蜘蛛执行器：一个独立 isolate，内部为每个站点维护一个 QuickJS 运行时。
///
/// 之所以放到后台 isolate：`req()` 是同步的（内部用 curl 子进程），在 UI isolate
/// 里执行会卡住界面。isolate 里串行处理请求，互不干扰。
void jsSpiderWorkerMain(Map<String, dynamic> args) {
  final ready = ReadyPort(args['ready'] as SendPort);
  final worker = _JsWorker(
    libs: (args['libs'] as Map).map(
      (k, v) => MapEntry(k.toString(), v.toString()),
    ),
    storagePath: (args['storage'] as String?) ?? '',
    // ADR 003 §9.2：阶段 2 由主 isolate 解析后注入；缺省 null 时行为同现状。
    curlExe: args['curlExe'] as String?,
    caBundle: args['caBundle'] as String?,
    tempDirPath: args['tempDir'] as String?,
    // ADR 003 §9.2：worker→host 结构化 curl 日志端口，缺省 null（测试/旧宿主）。
    logPort: args['logPort'] as SendPort?,
  );
  final receive = ReceivePort();
  ready.send(receive.sendPort);
  worker.bind(receive);
}

class ReadyPort {
  ReadyPort(this.port);
  final SendPort port;
  void send(SendPort workerPort) =>
      port.send({'op': 'ready', 'port': workerPort});
}

class _SiteRuntime {
  _SiteRuntime({
    required this.api,
    required this.hash,
    required this.ext,
    required this.js,
  });

  final String api;
  final String hash;
  final String ext;
  final QuickJsRuntime2 js;
}

class _JsWorker {
  _JsWorker({
    required this.libs,
    required this.storagePath,
    String? curlExe,
    String? caBundle,
    String? tempDirPath,
    this.logPort,
    JsProcessRunner? processRunner,
    String? operatingSystem,
    Map<String, String>? environment,
  }) : _curlHttp = JsCurlHttp(
         curlExe: curlExe,
         caBundle: caBundle,
         tempDirPath: tempDirPath,
         runner: processRunner,
         operatingSystem: operatingSystem,
         environment: environment,
       );

  final Map<String, String> libs;
  final String storagePath;

  /// worker→主 isolate 的结构化 curl 诊断端口（ADR 003 §9.2）；null 时仅 debugPrint。
  final SendPort? logPort;
  final Map<String, _SiteRuntime> _runtimes = {};
  final Map<String, String> _moduleCache = {};
  final Map<String, String> _localStore = {};
  final Map<String, SendPort> _replyPorts = {};
  bool _localLoaded = false;

  /// 同步 HTTP 运行器（ADR 003 阶段 1）。生产为真实 curl 子进程，
  /// 测试可经构造参数注入假 [JsProcessRunner] / 平台 / 临时目录。
  final JsCurlHttp _curlHttp;

  Future<void> _tail = Future.value();

  void bind(ReceivePort port) {
    port.listen((msg) {
      if (msg is! Map) return;
      _tail = _tail.then((_) => _handle(Map<String, dynamic>.from(msg)));
    });
  }

  Future<void> _handle(Map<String, dynamic> msg) async {
    final id = (msg['id'] as num?)?.toInt() ?? 0;
    final reply = msg['reply'] as SendPort?;
    if (reply != null) _replyPorts['$id'] = reply;
    try {
      final op = (msg['op'] ?? '').toString();
      if (op == 'invoke') {
        final data = await _invoke(msg);
        _send(reply, {'id': id, 'ok': true, 'data': data});
      } else if (op == 'dispose') {
        final key = (msg['key'] ?? '').toString();
        if (key.isEmpty) {
          for (final rt in _runtimes.values) {
            _safeDispose(rt.js);
          }
          _runtimes.clear();
        } else {
          final rt = _runtimes.remove(key);
          if (rt != null) _safeDispose(rt.js);
        }
        _send(reply, {'id': id, 'ok': true, 'data': ''});
      } else if (op == 'ping') {
        _send(reply, {'id': id, 'ok': true, 'data': 'pong'});
      } else {
        _send(reply, {'id': id, 'ok': false, 'error': '未知操作 $op'});
      }
    } catch (e) {
      _send(reply, {'id': id, 'ok': false, 'error': '$e'});
    } finally {
      _replyPorts.remove('$id');
    }
  }

  void _send(SendPort? port, Map<String, dynamic> msg) => port?.send(msg);

  void _safeDispose(QuickJsRuntime2 js) {
    try {
      js.dispose();
    } catch (_) {
      // isolate 内引擎释放失败不影响后续请求
    }
  }

  Future<String> _invoke(Map<String, dynamic> msg) async {
    final key = (msg['key'] ?? '').toString();
    final api = (msg['api'] ?? '').toString();
    final ext = (msg['ext'] ?? '').toString();
    final script = msg['script'] as String?;
    final scriptHash = (msg['hash'] ?? '').toString();
    final action = (msg['action'] ?? '').toString();
    final args = msg['args'];
    _applySeed(msg['seed']);

    var rt = _runtimes[key];
    if (rt == null ||
        rt.api != api ||
        rt.hash != scriptHash ||
        rt.ext != ext ||
        script != null) {
      if (script == null) {
        throw StateError('蜘蛛脚本未就绪');
      }
      if (rt != null) _safeDispose(rt.js);
      final cjs = transformToCjs(script, api);
      rt = _createRuntime(key, api, scriptHash, ext);
      _runtimes[key] = rt;
      final initArg = jsonEncode(ext);
      final isModule = RegExp(r'(^|[\n;])\s*(import|export)\b')
          .hasMatch(script);
      final res = rt.js.evaluate(
        '__kniephosInitSpider(${jsonEncode(cjs)}, ${jsonEncode(api)}, ${jsonEncode(initArg)}, $isModule)',
        name: 'kniephos:init',
      );
      final raw = _unwrap(res);
      final decoded = jsonDecode(raw is String ? raw : '$raw');
      if (decoded is Map) {
        // ok 与否都回显装载告警 / init 错误，避免「方法缺失 / 空列表」这类次要症状
        // 把真正的根因（模块下载失败、init 抛错）盖住。抛错路径保持原样。
        _logInitDiagnostics(decoded);
        if (decoded['ok'] != true) {
          throw StateError('JS 蜘蛛加载失败：${decoded['error'] ?? raw}');
        }
      }
    }

    final js = rt.js;
    final argLiteral = jsonEncode(args is List ? args : const []);
    final result = js.evaluate(
      '__kniephosInvoke(${jsonEncode(action)}, $argLiteral)',
      name: 'kniephos:$action',
    );
    var value = await _awaitResult(js, result);
    if (value is! String) {
      try {
        value = jsonEncode(value);
      } catch (_) {
        value = '$value';
      }
    }
    return value;
  }

  void _logInitDiagnostics(Map<dynamic, dynamic> decoded) {
    final warnings = decoded['warnings'];
    if (warnings is List && warnings.isNotEmpty) {
      final head = warnings.take(3).join(' | ');
      final more = warnings.length > 3 ? ' …(+${warnings.length - 3})' : '';
      debugPrint('[js_spider] 装载告警 ${warnings.length} 条：$head$more');
    }
    final initError = decoded['initError'];
    if (initError is String && initError.isNotEmpty) {
      debugPrint('[js_spider] init 阶段错误：$initError');
    }
  }

  _SiteRuntime _createRuntime(
    String key,
    String api,
    String scriptHash,
    String ext,
  ) {
    // QuickJS 的解释器栈要和宿主线程栈留出余量：Windows 默认两者都是 1MB，
    // drpy2 这类深递归脚本会先撞穿线程栈，在 quickjs_c_bridge.dll 里触发
    // c0000409 / 栈溢出，整个 App 直接闪退。缩到 512KB 后 QuickJS 会在
    // 自己的栈检查里抛出可捕获的 `stack overflow`，不再拖垮进程。
    final js = QuickJsRuntime2(
      stackSize: Platform.isWindows ? 512 * 1024 : 1024 * 1024,
    );
    js.enableHandlePromises();
    final channels =
        JavascriptRuntime.channelFunctionsRegistered[js.getEngineInstanceId()]!;
    channels['__net'] = (dynamic payload) => _handleNet(payload);
    channels['__module'] = (dynamic payload) => _handleModule(payload);
    channels['__local'] = (dynamic payload) => _handleLocal(payload);
    channels['__md5'] = (dynamic payload) =>
        _hash((payload as Map)['s'], crypto.md5);
    channels['__sha1'] = (dynamic payload) =>
        _hash((payload as Map)['s'], crypto.sha1);
    channels['__sha256'] = (dynamic payload) =>
        _hash((payload as Map)['s'], crypto.sha256);
    channels['__b64e'] = (dynamic payload) =>
        base64.encode(utf8.encode(((payload as Map)['s'] ?? '').toString()));
    channels['__b64d'] = (dynamic payload) =>
        _b64Decode(((payload as Map)['s'] ?? '').toString());
    js.evaluate(spiderJsBootstrap, name: 'kniephos:bootstrap');
    js.evaluate(
      "if (typeof globalThis.SpiderDebug === 'undefined') { "
      "globalThis.SpiderDebug = { "
      "log: function() { try { if (typeof console !== 'undefined' && console.log) console.log.apply(console, arguments); } catch (_) {} }, "
      "info: function() { try { if (typeof console !== 'undefined' && (console.info || console.log)) (console.info || console.log).apply(console, arguments); } catch (_) {} }, "
      "warn: function() { try { if (typeof console !== 'undefined' && (console.warn || console.log)) (console.warn || console.log).apply(console, arguments); } catch (_) {} }, "
      "error: function() { try { if (typeof console !== 'undefined' && (console.error || console.log)) (console.error || console.log).apply(console, arguments); } catch (_) {} } "
      "}; }",
      name: 'kniephos:spider_debug',
    );
    return _SiteRuntime(api: api, hash: scriptHash, ext: ext, js: js);
  }

  String _hash(dynamic raw, crypto.Hash hash) =>
      hash.convert(utf8.encode(raw == null ? '' : raw.toString())).toString();

  String _b64Decode(String text) {
    try {
      return utf8.decode(base64.decode(text), allowMalformed: true);
    } catch (_) {
      return '';
    }
  }

  Future<dynamic> _awaitResult(QuickJsRuntime2 js, JsEvalResult result) async {
    if (result.isError) throw StateError(result.stringResult);
    final raw = result.rawResult;
    if (raw is Future) {
      try {
        js.dispatch();
        final value = await raw.timeout(const Duration(seconds: 60));
        return value;
      } catch (e) {
        throw StateError('$e');
      }
    }
    return result.stringResult;
  }

  dynamic _unwrap(JsEvalResult res) {
    if (res.isError) throw StateError(res.stringResult);
    return res.rawResult ?? res.stringResult;
  }

  // ---------------------------------------------------------------------------
  // 宿主桥：HTTP
  // ---------------------------------------------------------------------------
  /// 把 `file://` 地址解析成本地文件；不是本地地址或文件不存在时返回 null。
  ///
  /// 兼容本地包常见的两种尾缀：`?name=X` 查询串与 `$线路名` 自定义参数，
  /// 它们都属于脚本自己消费的附加信息，不该出现在文件路径里。
  File? _localFileOf(String url) {
    final raw = url.trim();
    if (!raw.toLowerCase().startsWith('file://')) return null;
    var path = raw;
    final query = path.indexOf('?');
    if (query >= 0) path = path.substring(0, query);
    final dollar = path.indexOf(r'$');
    if (dollar > 0) path = path.substring(0, dollar);
    try {
      final file = File(filePathOf(path));
      return file.existsSync() ? file : null;
    } catch (_) {
      return null;
    }
  }

  String _handleNet(dynamic payload) {
    final map = payload is Map
        ? Map<String, dynamic>.from(payload)
        : <String, dynamic>{};
    final url = (map['url'] ?? '').toString();
    if (url.isEmpty) {
      return jsonEncode({'headers': <String, String>{}, 'content': ''});
    }
    final headersRaw = map['headers'];
    final headers = <String, String>{};
    if (headersRaw is Map) {
      headersRaw.forEach((k, v) {
        if (v != null) headers[k.toString()] = v.toString();
      });
    }
    final method = (map['method'] ?? 'get').toString().toLowerCase();
    final body = (map['body'] ?? '').toString();
    final timeoutMs = (map['timeout'] as num?)?.toInt() ?? 10000;
    final charset = (map['charset'] ?? '').toString();
    final buffer = (map['buffer'] as num?)?.toInt() ?? 0;
    final redirect = (map['redirect'] as num?)?.toInt() ?? 1;

    // 本地包里的配置（`./config/env.json` 这类 ext）会被改写成 `file://`。
    // curl 不认这个 scheme，直接丢给它会得到一个空响应，脚本拿不到配置就
    // 只能回退到默认值 —— 表现为「源能打开、但网盘线路全空」。
    // 这里先把 `$` 自定义参数拆掉再按本地文件读。
    final localFile = _localFileOf(url);
    if (localFile != null) {
      try {
        final bytes = localFile.readAsBytesSync();
        return jsonEncode({
          'headers': <String, String>{},
          'content': _decodeContent(bytes, charset, const {}, buffer),
          'status': 200,
          'ok': true,
          'url': url,
        });
      } catch (_) {
        return jsonEncode({
          'headers': <String, String>{},
          'content': '',
          'status': 404,
          'ok': false,
          'url': url,
        });
      }
    }

    final res = _curl(
      url: url,
      method: method,
      headers: headers,
      body: body,
      timeoutMs: timeoutMs,
      redirect: redirect != 0,
      // 普通业务网络通道：保留证书失败后 -k 兼容重试一次（ADR 003 §16.10）。
      allowInsecureFallback: true,
    );
    final content = _decodeContent(res.bodyBytes, charset, res.headers, buffer);
    return jsonEncode({
      'headers': res.headers,
      'content': content,
      'status': res.status,
      'ok': res.status >= 200 && res.status < 400,
      'url': url,
    });
  }

  dynamic _decodeContent(
    Uint8List bytes,
    String charset,
    Map<String, String> headers,
    int buffer,
  ) {
    if (buffer == 1) return bytes.toList();
    if (buffer == 2) return base64.encode(bytes);
    final cs = charset.isNotEmpty
        ? charset.toLowerCase()
        : _charsetFromContentType(headers['content-type'] ?? '');
    if (cs == 'gbk' || cs == 'gb2312' || cs == 'gb18030') {
      try {
        // charset 的 gbk 是字节版解码器，直接消费 curl 落盘的原始双字节
        // （0xD6,0xD0 → “中”）；方案与 subtitle_text.dart 的字幕 GBK 解码一致
        // （ADR 003 §15-3 / TC-CURL-20）。
        return gbk.decode(bytes);
      } catch (_) {
        // 落到 UTF-8
      }
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  String _charsetFromContentType(String contentType) {
    final m = RegExp(
      r'charset\s*=\s*([\w-]+)',
      caseSensitive: false,
    ).firstMatch(contentType);
    return m?.group(1)?.toLowerCase() ?? '';
  }

  // ---------------------------------------------------------------------------
  // 宿主桥：模块源码
  // ---------------------------------------------------------------------------
  String _handleModule(dynamic payload) {
    final map = payload is Map
        ? Map<String, dynamic>.from(payload)
        : <String, dynamic>{};
    final spec = (map['spec'] ?? '').toString().trim();
    final baseUrl = (map['baseUrl'] ?? '').toString();
    if (spec.isEmpty) return jsonEncode({'ok': false});

    final resolved = _resolveModule(spec, baseUrl);
    if (resolved == null) return jsonEncode({'ok': false});
    // ADR 003 §16.11：模块代码通道强制拒绝明文 HTTP 远程代码且不设应急开关
    // （明文链路上的 JS 会被 QuickJS 执行，存在 MITM 注入风险）。闸门放在
    // 读/写 _moduleCache、_curl 与转换之前；内置 libs/assets 与本地 file://
    // 命中时 resolved.url 为 null（source 非空），不会被误拦。显式 http 与
    // 相对说明符经 baseUrl 继承 http 都在此统一覆盖。
    final moduleUrl = resolved.url;
    if (moduleUrl != null && _isPlainHttpModuleUrl(moduleUrl)) {
      _emitModuleHttpBlocked(moduleUrl);
      return jsonEncode({'ok': false});
    }
    final cacheKey = resolved.key;
    final cached = _moduleCache[cacheKey];
    if (cached != null) {
      return jsonEncode({'ok': true, 'key': cacheKey, 'source': cached});
    }
    String source;
    if (resolved.source != null) {
      source = resolved.source!;
    } else {
      final res = _curl(
        url: resolved.url!,
        method: 'get',
        headers: const {'User-Agent': 'okhttp/4.12.0'},
        body: '',
        timeoutMs: 20000,
        redirect: true,
        // 模块代码下载通道：TLS 证书失败禁止 -k 降级重试，fail-closed，
        // 防止 MITM 注入会被 QuickJS 执行的代码（ADR 003 §16.10）。
        allowInsecureFallback: false,
        // ADR 003 §16.12：初始与重定向都只允许 https，封堵 30x 降级到明文。
        httpsOnlyRedirects: true,
      );
      source = utf8.decode(res.bodyBytes, allowMalformed: true);
      final trimmed = source.replaceFirst('\uFEFF', '').trim();
      if (trimmed.isEmpty ||
          trimmed.startsWith('<') ||
          trimmed.startsWith('{"code":404')) {
        return jsonEncode({'ok': false});
      }
    }
    try {
      final cjs = transformToCjs(source, cacheKey);
      _moduleCache[cacheKey] = cjs;
      return jsonEncode({'ok': true, 'key': cacheKey, 'source': cjs});
    } on EsmTransformException {
      return jsonEncode({'ok': false});
    }
  }

  _ResolvedModule? _resolveModule(String spec, String baseUrl) {
    final clean = spec.split('?').first.split('#').first;
    final base = p.basename(clean);
    // 任何 .js 说明符先按文件名命中内置库（对齐安卓 assets://js/lib 语义）
    final bundled = libs[base];
    if (bundled != null) {
      return _ResolvedModule(key: 'lib:$base', source: bundled);
    }

    if (clean.startsWith('assets://js/lib/')) {
      final name = clean.substring('assets://js/lib/'.length);
      final lib = libs[name];
      if (lib != null) return _ResolvedModule(key: 'lib:$name', source: lib);
      return _ResolvedModule(
        key: 'https://raw.githubusercontent.com/hjdhnx/dr_py/main/libs/$name',
        url: 'https://raw.githubusercontent.com/hjdhnx/dr_py/main/libs/$name',
      );
    }
    if (clean.startsWith('http://') || clean.startsWith('https://')) {
      return _ResolvedModule(key: clean, url: clean);
    }
    if (clean.startsWith('//')) {
      return _ResolvedModule(key: 'https:$clean', url: 'https:$clean');
    }

    String target;
    try {
      target = Uri.parse(baseUrl).resolve(clean).toString();
    } catch (_) {
      return null;
    }
    if (target.startsWith('file://')) {
      final file = File(filePathOf(target));
      if (!file.existsSync()) return null;
      return _ResolvedModule(key: target, source: file.readAsStringSync());
    }
    if (!target.startsWith('http')) return null;
    return _ResolvedModule(key: target, url: target);
  }

  // ---------------------------------------------------------------------------
  // 宿主桥：本地存储
  // ---------------------------------------------------------------------------
  /// 把宿主凭据写入 `local`（宿主凭据优先，保证重新授权后立即生效）。
  void _applySeed(dynamic raw) {
    if (raw is! Map || raw.isEmpty) return;
    _loadLocal();
    for (final entry in raw.entries) {
      final key = entry.key.toString();
      if (key.isEmpty) continue;
      final value = entry.value?.toString() ?? '';
      if (value.isEmpty) continue;
      _localStore[key] = value;
    }
  }

  String _handleLocal(dynamic payload) {
    final map = payload is Map
        ? Map<String, dynamic>.from(payload)
        : <String, dynamic>{};
    final op = (map['op'] ?? '').toString();
    final key = (map['key'] ?? '').toString();
    _loadLocal();
    if (op == 'get') return _localStore[key] ?? '';
    if (op == 'set') {
      _localStore[key] = (map['value'] ?? '').toString();
      _saveLocal();
      return '1';
    }
    if (op == 'del') {
      _localStore.remove(key);
      _saveLocal();
      return '1';
    }
    return '';
  }

  void _loadLocal() {
    if (_localLoaded) return;
    _localLoaded = true;
    if (storagePath.isEmpty) return;
    try {
      final file = File(storagePath);
      if (!file.existsSync()) return;
      final raw = file.readAsStringSync();
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        decoded.forEach((k, v) {
          _localStore[k.toString()] = v?.toString() ?? '';
        });
      }
    } catch (_) {
      _localStore.clear();
    }
  }

  void _saveLocal() {
    if (storagePath.isEmpty) return;
    try {
      final file = File(storagePath);
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(jsonEncode(_localStore));
    } catch (_) {
      // 存储失败不影响本次请求
    }
  }

  // ---------------------------------------------------------------------------
  // 同步 HTTP（curl 子进程）
  // ---------------------------------------------------------------------------
  _CurlResult _curl({
    required String url,
    required String method,
    required Map<String, String> headers,
    required String body,
    required int timeoutMs,
    required bool redirect,
    // ADR 003 §16.10：模块代码下载传 false（TLS 失败 fail-closed）；
    // 普通业务网络默认 true，保留证书失败后 -k 兼容重试一次。
    bool allowInsecureFallback = true,
    // ADR 003 §16.12：模块代码下载传 true（--proto/--proto-redir 仅 https）；
    // 普通业务网络默认 false，保持 http/https 与重定向历史行为。
    bool httpsOnlyRedirects = false,
  }) {
    // ADR 003 阶段 1：路径解析 / 参数构造 / 进程执行 / 响应解析 / 失败分类
    // 全部委托给可注入的 [JsCurlHttp]；此处仅保留原有日志口径与 [_CurlResult]
    // 形状，`_handleNet` / `_handleModule` 的调用与 JSON 契约不变。
    final res = _curlHttp(
      url: url,
      method: method,
      headers: headers,
      body: body,
      timeoutMs: timeoutMs,
      redirect: redirect,
      allowInsecureFallback: allowInsecureFallback,
      httpsOnlyRedirects: httpsOnlyRedirects,
    );
    // 日志/端口里的 URL 一律先脱敏（去 query/fragment/userinfo）。
    final safeUrl = jsCurlSafeUrl(url);
    if (res.transportFailed) {
      // 与历史失败行保持同一前缀（exit/status/url/stderr），并补充结构化原因、
      // 执行器来源与 -k 降级标记，便于阶段 2 在真机日志定位。
      final message =
          'JS curl 失败 exit=${res.exitCode} status=${res.status} '
          'kind=${res.failureKind ?? "-"} source=${res.executableSource ?? "-"} '
          'insecure=${res.insecureFallbackUsed} '
          'blocked=${res.insecureFallbackBlocked} url=$safeUrl '
          'stderr=${res.stderrTail ?? ""}';
      debugPrint(message);
      _emitCurlLog(
        level: 'w',
        event: 'failure',
        res: res,
        safeUrl: safeUrl,
        message: message,
      );
    } else {
      // 证书错误后 -k 重试成功也必须可见，不允许静默降级（ADR 003 决策 4）。
      if (res.insecureFallbackUsed) {
        final message =
            'JS curl 证书错误后以 -k 重试成功 status=${res.status} url=$safeUrl';
        debugPrint(message);
        _emitCurlLog(
          level: 'i',
          event: 'insecure_retry_ok',
          res: res,
          safeUrl: safeUrl,
          message: message,
        );
      }
      // HTTP 成功但 body 为空（模块源常见的 200 空白 / 拦截页前兆），留痕。
      if (res.failureKind == JsCurlFailureKind.emptyBody) {
        final message = 'JS curl 空 body status=${res.status} url=$safeUrl';
        debugPrint(message);
        _emitCurlLog(
          level: 'w',
          event: 'empty_body',
          res: res,
          safeUrl: safeUrl,
          message: message,
        );
      }
    }
    return _CurlResult(
      status: res.status,
      headers: res.headers,
      bodyBytes: res.bodyBytes,
    );
  }

  /// 把结构化 curl 诊断事件发给主 isolate（ADR 003 §9.2）。
  ///
  /// 消息键固定为 `op='jsCurlLog'` + level/event/kind/status/exitCode/source/
  /// insecure/url/message；[message] 再经一次脱敏截断。端口失效不得影响请求主流程。
  void _emitCurlLog({
    required String level,
    required String event,
    required JsCurlResponse res,
    required String safeUrl,
    required String message,
  }) {
    final port = logPort;
    if (port == null) return;
    try {
      port.send(<String, Object?>{
        'op': 'jsCurlLog',
        'level': level,
        'event': event,
        'kind': res.failureKind,
        'status': res.status,
        'exitCode': res.exitCode,
        'source': res.executableSource,
        'insecure': res.insecureFallbackUsed,
        // ADR 003 §16.10：true 表示 TLS 失败被通道策略禁止 -k 降级（模块通道）。
        'blocked': res.insecureFallbackBlocked,
        'url': safeUrl,
        'message': sanitizeJsCurlDiagnostic(message),
      });
    } catch (_) {
      // ReceivePort 已关闭（worker 被回收）：忽略，诊断是旁路能力。
    }
  }

  /// ADR 003 §16.12：模块初始 URL 是否为明文 HTTP 的 fail-closed 判定。
  ///
  /// 两道独立判断取或：①大小写不敏感的字符串硬前缀（`trim` 后），兜住大写
  /// `HTTP://` 与 `Uri.tryParse` 返回 null 的畸形串（如 `http://[::1/a.js`），
  /// 避免解析失败时漏判（fail-open）；②`Uri` 解析后的 scheme 精确等于 `http`，
  /// 覆盖前导空白等字符串边界。内置库 / assets / file:// 命中时 `resolved.url`
  /// 为 null，不会进入本判定。
  bool _isPlainHttpModuleUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.toLowerCase().startsWith('http://')) return true;
    return Uri.tryParse(trimmed)?.scheme.toLowerCase() == 'http';
  }

  /// ADR 003 §16.11：模块通道明文 HTTP 拦截诊断。复用同一个 [logPort] 与
  /// `op='jsCurlLog'` 事件通道（不新增对外通道）；URL 必须经 [jsCurlSafeUrl]
  /// 脱敏，去掉 userinfo（`user:secret@`）与 query/fragment（可能含 token）。
  void _emitModuleHttpBlocked(String rawUrl) {
    final safeUrl = jsCurlSafeUrl(rawUrl);
    final host = Uri.tryParse(rawUrl)?.host ?? '';
    final message = 'JS 模块通道拒绝明文 HTTP 代码下载 scheme=http url=$safeUrl';
    debugPrint(message);
    final port = logPort;
    if (port == null) return;
    try {
      port.send(<String, Object?>{
        'op': 'jsCurlLog',
        'level': 'w',
        'event': 'module_http_blocked',
        'scheme': 'http',
        'host': host,
        'url': safeUrl,
        'message': sanitizeJsCurlDiagnostic(message),
      });
    } catch (_) {
      // ReceivePort 已关闭（worker 被回收）：忽略，诊断是旁路能力。
    }
  }
}

/// 测试专用入口：在当前 isolate 直接驱动 worker 的 `__net` / `__module`
/// 同步通道，允许注入假 [JsProcessRunner] 与平台 / 临时目录。
///
/// 生产路径仍为 [jsSpiderWorkerMain] 经 `Isolate.spawn` 启动；Dart isolate
/// spawn 参数只能传递可序列化对象，无法携带函数实例，因此复杂 runner 不经过
/// spawn args，只在同 isolate 的单元测试里经此 harness 注入。
@visibleForTesting
class JsSpiderWorkerHarness {
  JsSpiderWorkerHarness({
    Map<String, String> libs = const <String, String>{},
    String storagePath = '',
    String? curlExe,
    String? caBundle,
    String? tempDirPath,
    SendPort? logPort,
    JsProcessRunner? processRunner,
    String? operatingSystem,
    Map<String, String>? environment,
  }) : _worker = _JsWorker(
         libs: libs,
         storagePath: storagePath,
         curlExe: curlExe,
         caBundle: caBundle,
         tempDirPath: tempDirPath,
         logPort: logPort,
         processRunner: processRunner,
         operatingSystem: operatingSystem,
         environment: environment,
       );

  final _JsWorker _worker;

  /// 直接调用 `__net` 处理逻辑，返回与通道一致的 JSON 字符串。
  String handleNet(Map<String, dynamic> payload) => _worker._handleNet(payload);

  /// 直接调用 `__module` 处理逻辑，返回与通道一致的 JSON 字符串。
  String handleModule(Map<String, dynamic> payload) =>
      _worker._handleModule(payload);
}

class _ResolvedModule {
  _ResolvedModule({required this.key, this.source, this.url});
  final String key;
  final String? source;
  final String? url;
}

class _CurlResult {
  _CurlResult({
    required this.status,
    required this.headers,
    required this.bodyBytes,
  });
  final int status;
  final Map<String, String> headers;
  final Uint8List bodyBytes;
}
