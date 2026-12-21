// ADR 003 阶段 1 / §10.1 TC-CURL-01～24：纯 Dart curl 运行器抽象与 worker 薄委托测试。
//
// 全部用例注入假 [JsProcessRunner]，只在本地临时目录读写伪 curl 产物文件，
// 不启动真实 curl、不访问外网、不依赖 QuickJS 原生库（worker harness 只走
// `__net` / `__module` 通道，不创建 JS 运行时）。
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/services.dart'
    show AssetBundle, ByteData, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/core/utils/file_url.dart';
import 'package:kniephos/services/js_spider/js_android_curl_runtime.dart';
import 'package:kniephos/services/js_spider/js_curl_http.dart';
import 'package:kniephos/services/js_spider/js_spider_worker.dart';
import 'package:path/path.dart' as p;

/// 从 argv 中取某个单值选项（如 `-D` / `-o` / `--cacert`）的后一个参数。
String? _opt(List<String> args, String name) {
  final i = args.indexOf(name);
  if (i < 0 || i + 1 >= args.length) return null;
  return args[i + 1];
}

/// 一次假进程调用的完整记录。
class FakeCall {
  FakeCall(this.executable, this.arguments, this.environment);

  final String executable;
  final List<String> arguments;
  final Map<String, String>? environment;

  /// 假 runner 在执行瞬间从 `--data-binary @file` 读到的请求体字节。
  List<int>? payloadBytes;
}

/// 脚本化进程执行器：把每次调用记录到 [calls]，返回值由 [handler] 决定。
class FakeCurlRunner implements JsProcessRunner {
  FakeCurlRunner(this.handler);

  final JsProcResult Function(FakeCall call) handler;
  final List<FakeCall> calls = <FakeCall>[];

  @override
  JsProcResult runSync(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    Directory? workingDirectory,
  }) {
    final call = FakeCall(
      executable,
      List<String>.from(arguments),
      environment == null ? null : Map<String, String>.from(environment),
    );
    final data = _opt(arguments, '--data-binary');
    if (data != null && data.startsWith('@')) {
      try {
        call.payloadBytes = File(data.substring(1)).readAsBytesSync();
      } catch (_) {
        call.payloadBytes = null;
      }
    }
    calls.add(call);
    return handler(call);
  }
}

/// 模拟真实 curl 把 `-D <head>` / `-o <body>` 产物写到指定路径。
void _writeArtifacts(
  FakeCall call, {
  String head = '',
  List<int> body = const <int>[],
}) {
  final h = _opt(call.arguments, '-D');
  final b = _opt(call.arguments, '-o');
  if (h != null) File(h).writeAsStringSync(head);
  if (b != null) File(b).writeAsBytesSync(body);
}

/// 构造一个 curl 进程结果；stdout 默认模拟 `-w '\n%{http_code}'`。
JsProcResult _proc(int exitCode, {int? httpStatus, String stderr = ''}) {
  final status = httpStatus ?? 0;
  return JsProcResult(
    exitCode: exitCode,
    stdout: utf8.encode('\n$status'),
    stderr: utf8.encode(stderr),
  );
}

void main() {
  // ensureAndroidCurlRuntime 用例需要 mock MethodChannel，必须先初始化 binding。
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('js_curl_runner_test_');
  });

  tearDown(() {
    if (tmp.existsSync()) {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {
        // 个别用例若遗留只读文件，清理失败不影响断言结论。
      }
    }
  });

  JsCurlHttp newHttp({
    required JsProcessRunner runner,
    String operatingSystem = 'windows',
    String? curlExe,
    String? caBundle,
    String? tempDirPath,
    String? fileToken,
    Map<String, String>? environment,
    bool Function(String path)? exists,
  }) {
    return JsCurlHttp(
      runner: runner,
      operatingSystem: operatingSystem,
      curlExe: curlExe,
      caBundle: caBundle,
      tempDirPath: tempDirPath ?? tmp.path,
      fileToken: fileToken,
      environment: environment ?? <String, String>{},
      compileTimeDefine: '',
      existsAndExecutable: exists ?? (_) => true,
    );
  }

  JsSpiderWorkerHarness newHarness({
    required JsProcessRunner runner,
    Map<String, String> libs = const <String, String>{},
    String operatingSystem = 'windows',
    String? curlExe,
    String? caBundle,
    String? tempDirPath,
    SendPort? logPort,
  }) {
    return JsSpiderWorkerHarness(
      libs: libs,
      tempDirPath: tempDirPath ?? tmp.path,
      processRunner: runner,
      operatingSystem: operatingSystem,
      environment: const <String, String>{},
      curlExe: curlExe,
      caBundle: caBundle,
      logPort: logPort,
    );
  }

  JsCurlResponse runGet(
    JsCurlHttp http, {
    String url = 'https://example.com/a',
    String method = 'get',
    Map<String, String> headers = const <String, String>{},
    String body = '',
    int timeoutMs = 10000,
    bool redirect = true,
    bool allowInsecureFallback = true,
  }) {
    return http(
      url: url,
      method: method,
      headers: headers,
      body: body,
      timeoutMs: timeoutMs,
      redirect: redirect,
      allowInsecureFallback: allowInsecureFallback,
    );
  }

  // ---------------------------------------------------------------------------
  // A. 路径选择 JsCurlLocator（TC-CURL-01～06）
  // ---------------------------------------------------------------------------
  group('JsCurlLocator 路径决策', () {
    const locator = JsCurlLocator();

    test('TC-CURL-01 Android 注入 curlExe 存在时优先用注入路径，来源 injected', () {
      const injected = '/data/app/~~abc/lib/arm64/libcurl.so';
      final r = locator.resolve(
        operatingSystem: 'android',
        injectedExe: injected,
        environment: const {},
        compileTimeDefine: '',
        existsAndExecutable: (p) => p == injected,
      );
      expect(r, isNotNull);
      expect(r!.executable, injected);
      expect(r.source, JsCurlSource.injected);
    });

    test('TC-CURL-02 Android 无注入时回退探测 /system/bin/curl，来源 system', () {
      final checked = <String>[];
      final r = locator.resolve(
        operatingSystem: 'android',
        environment: const {},
        compileTimeDefine: '',
        existsAndExecutable: (p) {
          checked.add(p);
          return p == '/system/bin/curl';
        },
      );
      expect(r, isNotNull);
      expect(r!.executable, '/system/bin/curl');
      expect(r.source, JsCurlSource.system);
      expect(checked, contains('/system/bin/curl'));
      // 不得再探测历史的桌面路径 /usr/bin/curl。
      expect(checked, isNot(contains('/usr/bin/curl')));
    });

    test('TC-CURL-03 Android 全部缺失返回 null，且不尝试 /usr/bin/curl', () {
      final checked = <String>[];
      final r = locator.resolve(
        operatingSystem: 'android',
        environment: const {},
        compileTimeDefine: '',
        existsAndExecutable: (p) {
          checked.add(p);
          return false;
        },
      );
      expect(r, isNull);
      expect(checked, contains('/system/bin/curl'));
      expect(checked, isNot(contains('/usr/bin/curl')));
    });

    test('TC-CURL-04 Windows 始终解析 curl.exe（走 PATH），不做文件存在校验', () {
      var existsCalled = false;
      final r = locator.resolve(
        operatingSystem: 'windows',
        environment: const {},
        compileTimeDefine: '',
        existsAndExecutable: (_) {
          existsCalled = true;
          return false;
        },
      );
      expect(r!.executable, 'curl.exe');
      expect(r.source, JsCurlSource.platform);
      expect(existsCalled, isFalse);
    });

    test('TC-CURL-05 macOS/Linux 保持 /usr/bin/curl 平台默认', () {
      for (final os in ['macos', 'linux']) {
        final r = locator.resolve(
          operatingSystem: os,
          environment: const {},
          compileTimeDefine: '',
          existsAndExecutable: (_) => false,
        );
        expect(r!.executable, '/usr/bin/curl', reason: os);
        expect(r.source, JsCurlSource.platform, reason: os);
      }
    });

    test('TC-CURL-06 覆盖优先级：define > 环境变量 > injected；0 为 kill-switch', () {
      final envWins = locator.resolve(
        operatingSystem: 'android',
        injectedExe: '/inj/curl',
        environment: const {'MISA_JS_CURL': '/env/curl'},
        compileTimeDefine: '',
        existsAndExecutable: (_) => true,
      );
      expect(envWins!.executable, '/env/curl');
      expect(envWins.source, JsCurlSource.override);

      final defineWins = locator.resolve(
        operatingSystem: 'windows',
        environment: const {'MISA_JS_CURL': '/env/curl'},
        compileTimeDefine: '/define/curl',
        existsAndExecutable: (_) => true,
      );
      expect(defineWins!.executable, '/define/curl');

      final kill = locator.resolve(
        operatingSystem: 'windows',
        environment: const {},
        compileTimeDefine: '0',
        existsAndExecutable: (_) => true,
      );
      expect(kill, isNotNull);
      expect(kill!.isDisabled, isTrue);
      expect(kill.source, JsCurlSource.killSwitch);
    });

    test('TC-CURL-03b 执行器不可用时运行器不启动进程并给 curl_unavailable', () {
      final runner = FakeCurlRunner((c) => throw StateError('不得启动进程'));
      final http = newHttp(
        runner: runner,
        operatingSystem: 'android',
        exists: (_) => false,
      );
      final res = runGet(http);
      expect(res.status, 0);
      expect(res.attempts, 0);
      expect(res.exitCode, -1);
      expect(res.failureKind, JsCurlFailureKind.curlUnavailable);
      expect(runner.calls, isEmpty);
    });
  });

  // ---------------------------------------------------------------------------
  // B. 纯参数构造 buildJsCurlCommand（TC-CURL-07～13 + CA）
  // ---------------------------------------------------------------------------
  group('buildJsCurlCommand 参数构造', () {
    JsCurlCommand build({
      String url = 'https://example.com/a',
      int seq = 1,
      String method = 'get',
      Map<String, String> headers = const <String, String>{},
      String body = '',
      int timeoutMs = 10000,
      bool redirect = true,
      bool insecure = false,
      bool httpsOnlyRedirects = false,
      String? caBundle,
      String fileToken = '',
    }) {
      return buildJsCurlCommand(
        requestUrl: url,
        tempDirPath: tmp.path,
        seq: seq,
        method: method,
        headers: headers,
        body: body,
        timeoutMs: timeoutMs,
        redirect: redirect,
        insecure: insecure,
        httpsOnlyRedirects: httpsOnlyRedirects,
        caBundle: caBundle,
        fileToken: fileToken,
      );
    }

    test('TC-CURL-07 最小 GET argv 与历史默认参数/产物路径一致', () {
      final c = build();
      final a = c.arguments;
      expect(a.first, '-sS');
      expect(_opt(a, '--connect-timeout'), '10');
      expect(_opt(a, '--max-time'), '10');
      expect(_opt(a, '-D'), p.join(tmp.path, 'h1.txt'));
      expect(_opt(a, '-o'), p.join(tmp.path, 'b1.bin'));
      expect(a[a.indexOf('-w') + 1], '\n%{http_code}');
      expect(c.headPath, p.join(tmp.path, 'h1.txt'));
      expect(c.bodyPath, p.join(tmp.path, 'b1.bin'));
      expect(c.payloadPath, isNull);
      expect(a.last, 'https://example.com/a');
      expect(a, isNot(contains('-k')));
      // 默认头（与原 _curl effectiveHeaders 一致）。
      expect(a, contains('User-Agent: okhttp/4.12.0'));
      expect(a, contains('Accept: */*'));
      expect(a, contains('Accept-Language: zh-CN,zh;q=0.9,en;q=0.8'));
    });

    test('TC-CURL-08 超时钳制：下限 3s，整体上限 120s，连接上限 20s', () {
      final tiny = build(timeoutMs: 1).arguments;
      expect(_opt(tiny, '--max-time'), '3');
      expect(_opt(tiny, '--connect-timeout'), '3');

      final huge = build(timeoutMs: 999999).arguments;
      expect(_opt(huge, '--max-time'), '120');
      expect(_opt(huge, '--connect-timeout'), '20');
    });

    test('TC-CURL-09 重定向：开启带 -L/--max-redirs 8，关闭不带 -L', () {
      final on = build(redirect: true).arguments;
      expect(on, contains('-L'));
      expect(_opt(on, '--max-redirs'), '8');

      final off = build(redirect: false).arguments;
      expect(off, isNot(contains('-L')));
      expect(off, isNot(contains('--max-redirs')));
    });

    test(
      'TC-CURL-31 httpsOnlyRedirects 仅在 true 时加 --proto/--proto-redir 仅 https',
      () {
        // 模块代码下载通道：初始请求与每一跳重定向都限制为 https（ADR §16.12）。
        final secure = build(httpsOnlyRedirects: true).arguments;
        expect(_opt(secure, '--proto'), '-all,https');
        expect(_opt(secure, '--proto-redir'), '-all,https');
        // 两个选项都必须真实存在于 argv，而不只是 helper 能查到值。
        expect(secure, contains('--proto'));
        expect(secure, contains('--proto-redir'));
        expect(secure, contains('-all,https'));
        // 与 -L 共存（模块调用 redirect:true）。
        expect(secure, contains('-L'));

        // 默认（普通 net 路径）与显式 false 都不得出现协议限制，避免破坏 http。
        final byDefault = build().arguments;
        expect(byDefault, isNot(contains('--proto')));
        expect(byDefault, isNot(contains('--proto-redir')));
        expect(byDefault, isNot(contains('-all,https')));

        final explicitOff = build(httpsOnlyRedirects: false).arguments;
        expect(explicitOff, isNot(contains('--proto')));
        expect(explicitOff, isNot(contains('--proto-redir')));

        // 即使 redirect:false，true 也应加初始协议限制（参数语义独立于 -L）。
        final noRedirect = build(
          redirect: false,
          httpsOnlyRedirects: true,
        ).arguments;
        expect(_opt(noRedirect, '--proto'), '-all,https');
        expect(_opt(noRedirect, '--proto-redir'), '-all,https');
        expect(noRedirect, isNot(contains('-L')));
      },
    );

    test('TC-CURL-10 POST 走 --data-binary @file，body 不内联进 argv', () {
      final c = build(method: 'post', body: 'a=1&b=2');
      final a = c.arguments;
      expect(_opt(a, '-X'), 'POST');
      expect(_opt(a, '--data-binary'), '@${p.join(tmp.path, 'd1.txt')}');
      expect(c.payloadPath, p.join(tmp.path, 'd1.txt'));
      expect(a, isNot(contains('a=1&b=2')));
    });

    test('TC-CURL-11 HEAD/HEADER 只加 --head 且不写 body 文件', () {
      final head = build(method: 'head', body: 'ignored').arguments;
      expect(head, contains('--head'));
      expect(head, isNot(contains('--data-binary')));

      final headerAlias = build(method: 'header').arguments;
      expect(headerAlias, contains('--head'));
    });

    test('TC-CURL-12 自定义头合并；同名 User-Agent 覆盖默认值', () {
      final a = build(
        headers: const {'X-Token': 'abc', 'User-Agent': 'custom-ua'},
      ).arguments;
      expect(a, contains('X-Token: abc'));
      final ua = a.where((x) => x.startsWith('User-Agent:')).toList();
      expect(ua.length, 1);
      expect(ua.single, 'User-Agent: custom-ua');
      expect(a, contains('Accept: */*'));
    });

    test('TC-CURL-13 中文 URL 规范化为百分号编码且不二次编码已有 %XX', () {
      final raw = 'https://example.com/搜索?a=中文&b=%E5%B7%B2';
      final url = build(url: normalizeJsCurlUrl(raw)).arguments.last;
      expect(url, contains('%E6%90%9C%E7%B4%A2')); // 搜索
      expect(url, contains('a=%E4%B8%AD%E6%96%87')); // a=中文
      expect(url, contains('b=%E5%B7%B2')); // 已有编码保留
      expect(url, isNot(contains('%25'))); // 未被二次编码
      expect(url, isNot(contains('搜')));
    });

    test('CA 注入时加 --cacert；insecure 时追加 -k', () {
      final ca = p.join(tmp.path, 'cacert.pem');
      final withCa = build(caBundle: ca).arguments;
      expect(_opt(withCa, '--cacert'), ca);

      final insecure = build(insecure: true, caBundle: ca).arguments;
      expect(insecure, contains('-k'));
      expect(_opt(insecure, '--cacert'), ca);
    });

    test('TC-CURL-25 实例 token 进入产物文件名且随 seq 递增（§15-1）', () {
      final first = build(fileToken: 'tokA', seq: 1);
      expect(p.basename(first.headPath), 'h_tokA_1.txt');
      expect(p.basename(first.bodyPath), 'b_tokA_1.bin');
      expect(_opt(first.arguments, '-D'), first.headPath);
      expect(_opt(first.arguments, '-o'), first.bodyPath);
      expect(first.payloadPath, isNull);

      final second = build(
        fileToken: 'tokA',
        seq: 2,
        method: 'post',
        body: 'x=1',
      );
      expect(p.basename(second.headPath), 'h_tokA_2.txt');
      expect(p.basename(second.bodyPath), 'b_tokA_2.bin');
      expect(p.basename(second.payloadPath!), 'd_tokA_2.txt');
      expect(_opt(second.arguments, '--data-binary'), '@${second.payloadPath}');

      // 不同实例 token 在同一 seq 下也不重名（并发共享目录隔离的基础）。
      final other = build(fileToken: 'tokB', seq: 1);
      expect(other.headPath, isNot(first.headPath));
      expect(other.bodyPath, isNot(first.bodyPath));

      // token 为空时保持历史命名，兼容纯函数默认与旧调用。
      final legacy = build(seq: 1);
      expect(p.basename(legacy.headPath), 'h1.txt');
      expect(p.basename(legacy.bodyPath), 'b1.bin');
    });
  });

  // ---------------------------------------------------------------------------
  // C. 运行器编排：重试 / 解析 / 二进制 / 临时文件 / CA（TC-CURL-14～20）
  // ---------------------------------------------------------------------------
  group('JsCurlHttp 编排（假进程）', () {
    test('TC-CURL-14 SSL 证书错误自动 -k 重试一次且标记 insecureFallbackUsed', () {
      final runner = FakeCurlRunner((call) {
        final insecure = call.arguments.contains('-k');
        if (!insecure) {
          _writeArtifacts(call);
          return _proc(
            60,
            httpStatus: 0,
            stderr: 'curl: (60) SSL certificate problem: unable to get local issuer certificate',
          );
        }
        _writeArtifacts(
          call,
          head: 'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n',
          body: utf8.encode('secure-ok'),
        );
        return _proc(0, httpStatus: 200);
      });
      final http = newHttp(runner: runner);

      final res = runGet(http, url: 'https://self-signed.example/');

      expect(runner.calls.length, 2);
      expect(runner.calls[0].arguments, isNot(contains('-k')));
      expect(runner.calls[1].arguments, contains('-k'));
      expect(res.status, 200);
      expect(utf8.decode(res.bodyBytes), 'secure-ok');
      expect(res.insecureFallbackUsed, isTrue);
      expect(res.attempts, 2);
      expect(res.exitCode, 0);
      expect(res.failureKind, isNull);
      expect(res.executable, 'curl.exe');
      expect(res.executableSource, JsCurlSource.platform);
    });

    test('TC-CURL-15 非 SSL 连接失败只调用一次、不追加 -k、分类 connection', () {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(call);
        return _proc(
          7,
          httpStatus: 0,
          stderr: 'curl: (7) Failed to connect to 10.0.0.1 port 443: Connection refused',
        );
      });
      final http = newHttp(runner: runner);

      final res = runGet(http);

      expect(runner.calls.length, 1);
      expect(runner.calls.single.arguments, isNot(contains('-k')));
      expect(res.status, 0);
      expect(res.insecureFallbackUsed, isFalse);
      expect(res.failureKind, JsCurlFailureKind.connection);
      expect(res.stderrTail, contains('Failed to connect'));
    });

    test('TC-CURL-16 进程启动失败（ENOENT/ProcessException）不冒泡，分类 spawn_error', () {
      final runner = FakeCurlRunner(
        (call) => throw ProcessException(
          'curl.exe',
          call.arguments,
          'The system cannot find the file specified.',
          2,
        ),
      );
      final http = newHttp(runner: runner);

      final res = runGet(http);

      expect(res.status, 0);
      expect(res.attempts, 1);
      expect(res.exitCode, -1);
      expect(res.failureKind, JsCurlFailureKind.spawnError);
      expect(res.stderrTail, contains('curl.exe'));
    });

    test('TC-CURL-16b 模块通道 allowInsecureFallback:false 首次 TLS 失败不重试', () {
      final runner = FakeCurlRunner((call) {
        // fail-closed 策略下不应出现第二次（带 -k）调用；若出现直接让用例失败。
        if (call.arguments.contains('-k')) {
          throw StateError('模块通道禁止 -k 降级，却发生了第二次调用');
        }
        _writeArtifacts(call);
        return _proc(
          60,
          httpStatus: 0,
          stderr: 'curl: (60) SSL certificate problem: unable to get local issuer certificate',
        );
      });
      final http = newHttp(runner: runner);

      final res = runGet(
        http,
        url: 'https://module.example/mod.js',
        allowInsecureFallback: false,
      );

      expect(runner.calls.length, 1);
      expect(runner.calls.single.arguments, isNot(contains('-k')));
      expect(res.attempts, 1);
      expect(res.status, 0);
      expect(res.exitCode, 60);
      expect(res.failureKind, JsCurlFailureKind.tls);
      expect(res.insecureFallbackUsed, isFalse);
      expect(res.insecureFallbackBlocked, isTrue);
      expect(res.stderrTail, contains('certificate'));
    });

    test('TC-CURL-16c spawn 异常摘要不泄露完整 argv / 敏感头', () {
      const cookieValue = 'SESSION=topsecret-cookie-value';
      const authValue = 'Bearer secret-token-abcxyz';
      final runner = FakeCurlRunner((call) {
        // 真实 dart:io 抛出的 ProcessException 会携带完整 arguments（含 -H）。
        throw ProcessException(
          'C:\\native\\libcurl.so',
          call.arguments,
          'No such file or directory',
          2,
        );
      });
      final http = newHttp(runner: runner);

      final res = runGet(
        http,
        url: 'https://api.example.com/data?token=url-secret-999',
        headers: const <String, String>{
          'Cookie': cookieValue,
          'Authorization': authValue,
          'X-Trace': 'trace-1',
        },
      );

      final diag = res.stderrTail ?? '';
      // 必须保留错误类型 / errorCode / 可执行文件 basename 供定位。
      expect(diag, contains('ProcessException'));
      expect(diag, contains('errorCode=2'));
      expect(diag, contains('libcurl.so'));
      // 不得包含任何 argv 片段与敏感头/URL token。
      expect(diag, isNot(contains('--url')));
      expect(diag, isNot(contains('-H')));
      expect(diag, isNot(contains('Cookie')));
      expect(diag, isNot(contains('Authorization')));
      expect(diag, isNot(contains(cookieValue)));
      expect(diag, isNot(contains(authValue)));
      expect(diag, isNot(contains('url-secret-999')));
      expect(diag, isNot(contains('topsecret')));
      // 响应仍是不冒泡的 spawn 失败。
      expect(res.status, 0);
      expect(res.failureKind, JsCurlFailureKind.spawnError);
    });

    test('TC-CURL-17 状态码解析对齐 lastIndexOf 换行口径', () {
      expect(parseJsCurlStatusCode(utf8.encode('\n200')), 200);
      expect(parseJsCurlStatusCode(utf8.encode('prefix\n502')), 502);
      expect(parseJsCurlStatusCode(utf8.encode('\n000')), 0);
      // 无换行尾行：历史实现返回 0。
      expect(parseJsCurlStatusCode(utf8.encode('200')), 0);
      expect(parseJsCurlStatusCode(const <int>[]), 0);
    });

    test('TC-CURL-18 多段响应头取最后 http 块，同名头后者覆盖', () {
      const raw =
          'HTTP/1.1 100 Continue\r\n\r\n'
          'HTTP/1.1 302 Found\r\n'
          'Location: https://example.com/next\r\n'
          'Set-Cookie: a=1\r\n\r\n'
          'HTTP/1.1 200 OK\r\n'
          'Content-Type: application/json\r\n'
          'Set-Cookie: b=2\r\n'
          'X-Final: yes\r\n\r\n';
      final h = parseJsCurlHeaders(raw);
      expect(h['content-type'], 'application/json');
      expect(h['x-final'], 'yes');
      expect(h['set-cookie'], 'b=2');
      expect(h.containsKey('location'), isFalse);
    });

    test('TC-CURL-18b 运行器返回最后一块响应头与二进制 body', () {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(
          call,
          head:
              'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n'
              'X-Test: ok\r\n\r\n',
          body: Uint8List.fromList(const <int>[0x7b, 0x7d]),
        );
        return _proc(0, httpStatus: 200);
      });
      final http = newHttp(runner: runner);

      final res = runGet(http);

      expect(res.status, 200);
      expect(res.headers['content-type'], 'application/json');
      expect(res.headers['x-test'], 'ok');
      expect(res.bodyBytes, <int>[0x7b, 0x7d]);
    });

    test('TC-CURL-19 二进制 body（含 NUL/0xFF）原样保留', () {
      final binary = Uint8List.fromList(const <int>[0x00, 0xFF, 0x41, 0x0A]);
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(call, head: 'HTTP/1.1 200 OK\r\n\r\n', body: binary);
        return _proc(0, httpStatus: 200);
      });
      final http = newHttp(runner: runner);

      final res = runGet(http);

      expect(res.bodyBytes.length, 4);
      expect(res.bodyBytes, <int>[0x00, 0xFF, 0x41, 0x0A]);
    });

    test(r'TC-CURL-10b POST 请求体写入 d_<token>_$seq.txt 且执行后临时文件被清理', () {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(
          call,
          head: 'HTTP/1.1 200 OK\r\n\r\n',
          body: utf8.encode('ok'),
        );
        return _proc(0, httpStatus: 200);
      });
      final http = newHttp(runner: runner, fileToken: 't10b');

      final res = runGet(http, method: 'post', body: 'k=v&中文=x');

      final call = runner.calls.single;
      expect(_opt(call.arguments, '-X'), 'POST');
      expect(call.payloadBytes, utf8.encode('k=v&中文=x'));
      expect(res.status, 200);
      final headPath = _opt(call.arguments, '-D')!;
      final bodyPath = _opt(call.arguments, '-o')!;
      final payloadPath = _opt(call.arguments, '--data-binary')!.substring(1);
      expect(p.basename(headPath), 'h_t10b_1.txt');
      expect(p.basename(bodyPath), 'b_t10b_1.bin');
      expect(p.basename(payloadPath), 'd_t10b_1.txt');
      // 头 / body / 请求体三个临时文件在调用结束后按 token 路径删除。
      expect(File(headPath).existsSync(), isFalse);
      expect(File(bodyPath).existsSync(), isFalse);
      expect(File(payloadPath).existsSync(), isFalse);
    });

    test('CA 注入透传到 argv 与子进程 SSL_CERT_FILE 环境变量', () {
      final ca = p.join(tmp.path, 'cacert.pem');
      File(ca).writeAsStringSync('fake-ca');
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(
          call,
          head: 'HTTP/1.1 200 OK\r\n\r\n',
          body: utf8.encode('ok'),
        );
        return _proc(0, httpStatus: 200);
      });
      final http = newHttp(runner: runner, caBundle: ca);

      runGet(http);

      final call = runner.calls.single;
      expect(_opt(call.arguments, '--cacert'), ca);
      expect(call.environment?['SSL_CERT_FILE'], ca);
    });

    test('空 body 的 2xx 标记 emptyBody 诊断但 status 仍成功', () {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(call, head: 'HTTP/1.1 200 OK\r\n\r\n');
        return _proc(0, httpStatus: 200);
      });
      final http = newHttp(runner: runner);

      final res = runGet(http);

      expect(res.status, 200);
      expect(res.failureKind, JsCurlFailureKind.emptyBody);
      expect(res.transportFailed, isFalse);
    });

    test('stderr 诊断脱敏 Authorization/Cookie 并截断到 500', () {
      final sanitized = sanitizeJsCurlDiagnostic(
        'Authorization: Bearer secrettoken\r\nCookie: sid=abc\r\n${'x' * 600}',
      );
      expect(sanitized, isNot(contains('secrettoken')));
      expect(sanitized, isNot(contains('sid=abc')));
      expect(sanitized, contains('Authorization: ***'));
      expect(sanitized.length, lessThanOrEqualTo(500));
    });

    test('TC-CURL-26 两实例共享 tempDir 交替调用：token 路径不相交、响应不串（§15-1）', () {
      // 同一个假 runner + 同一个共享目录，模拟阶段 2 多个 worker isolate 共享 tempDir。
      final runner = FakeCurlRunner((call) {
        final headPath = _opt(call.arguments, '-D')!;
        // marker 直接取本次头文件名（含 token+seq，全局唯一），写进头与 body。
        final marker = p.basename(headPath);
        _writeArtifacts(
          call,
          head: 'HTTP/1.1 200 OK\r\nX-Marker: $marker\r\n\r\n',
          body: utf8.encode(marker),
        );
        return _proc(0, httpStatus: 200);
      });
      final a = newHttp(runner: runner, fileToken: 'instA');
      final b = newHttp(runner: runner, fileToken: 'instB');

      final a1 = runGet(a);
      final b1 = runGet(b);
      final a2 = runGet(a);
      final b2 = runGet(b);

      // 每次响应的 body/header 必须正好是该次调用自己写入的 marker，证明无串读。
      expect(utf8.decode(a1.bodyBytes), 'h_instA_1.txt');
      expect(utf8.decode(b1.bodyBytes), 'h_instB_1.txt');
      expect(utf8.decode(a2.bodyBytes), 'h_instA_2.txt');
      expect(utf8.decode(b2.bodyBytes), 'h_instB_2.txt');
      expect(a1.headers['x-marker'], 'h_instA_1.txt');
      expect(b1.headers['x-marker'], 'h_instB_1.txt');
      expect(a2.headers['x-marker'], 'h_instA_2.txt');
      expect(b2.headers['x-marker'], 'h_instB_2.txt');

      // 所有调用的 h/b 路径两两不相交（实例 token 不同 + 同实例 seq 递增）。
      final headPaths = runner.calls
          .map((c) => _opt(c.arguments, '-D')!)
          .toList();
      final bodyPaths = runner.calls
          .map((c) => _opt(c.arguments, '-o')!)
          .toList();
      expect(headPaths.toSet().length, headPaths.length);
      expect(bodyPaths.toSet().length, bodyPaths.length);
      final aHeads = headPaths.where((x) => x.contains('_instA_')).toSet();
      final bHeads = headPaths.where((x) => x.contains('_instB_')).toSet();
      expect(aHeads.length, 2);
      expect(bHeads.length, 2);
      expect(aHeads.intersection(bHeads), isEmpty);

      // 四次调用结束后，共享目录无遗留 h_/b_/d_ 产物（各自清理自己的 token 文件）。
      final leftovers = tmp
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .where(
            (n) =>
                n.startsWith('h_') || n.startsWith('b_') || n.startsWith('d_'),
          );
      expect(leftovers, isEmpty);
    });

    test('TC-CURL-27 tempDir 无法创建时返回 temp_dir_error 且不启动进程（§15-2）', () {
      // 用一个已存在的普通文件充当目录：Directory(file).createSync(recursive:true)
      // 在 Windows/POSIX 都会因同名非目录实体失败，跨平台稳定。
      final blocker = File(p.join(tmp.path, 'a-regular-file'))
        ..writeAsStringSync('not-a-dir');
      final runner = FakeCurlRunner((c) => throw StateError('不得启动 curl'));
      final http = newHttp(runner: runner, tempDirPath: blocker.path);

      final res = runGet(http);

      expect(res.status, 0);
      expect(res.attempts, 0);
      expect(res.exitCode, -1);
      expect(res.headers, isEmpty);
      expect(res.bodyBytes, isEmpty);
      expect(res.failureKind, JsCurlFailureKind.tempDirError);
      expect(res.stderrTail, contains('临时目录'));
      expect(runner.calls, isEmpty);
      // blocker 文件本身未被删除或破坏。
      expect(blocker.existsSync(), isTrue);
      expect(blocker.readAsStringSync(), 'not-a-dir');
    });
  });

  // ---------------------------------------------------------------------------
  // D. worker __module 空响应失败矩阵与缓存（TC-CURL-21～23）
  // ---------------------------------------------------------------------------
  group('JsSpiderWorkerHarness __module', () {
    test('TC-CURL-21 模块源码成功转换、返回 ok/key/source 且二次命中缓存', () {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(call, body: utf8.encode('export const x = 1;\n'));
        return _proc(0, httpStatus: 200);
      });
      final h = newHarness(runner: runner);

      final first = jsonDecode(
        h.handleModule(<String, dynamic>{'spec': 'https://example.com/a.js'}),
      ) as Map<String, dynamic>;
      expect(first['ok'], isTrue);
      expect(first['key'], 'https://example.com/a.js');
      expect('${first['source']}', contains('module.exports["x"] = x;'));
      expect(runner.calls.length, 1);

      final second = jsonDecode(
        h.handleModule(<String, dynamic>{'spec': 'https://example.com/a.js'}),
      ) as Map<String, dynamic>;
      expect(second['ok'], isTrue);
      expect(second['source'], first['source']);
      expect(runner.calls.length, 1);
    });

    for (final (exit, status) in [
      (28, 200),
      (0, 206),
      (0, 302),
      (0, 404),
      (0, 503),
    ]) {
      test('模块下载 exit=$exit HTTP $status 拒绝残留内容，重试成功后才缓存', () {
        var attempts = 0;
        final runner = FakeCurlRunner((call) {
          attempts++;
          _writeArtifacts(
            call,
            body: utf8.encode('export const n = $attempts;'),
          );
          return attempts == 1
              ? _proc(exit, httpStatus: status)
              : _proc(0, httpStatus: 200);
        });
        final worker = newHarness(runner: runner);
        Map load() => jsonDecode(
          worker.handleModule({'spec': 'https://example.com/m.js'}),
        ) as Map;
        expect(load()['ok'], isFalse);
        final good = load();
        expect(good['ok'], isTrue);
        expect(good['source'], contains('n = 2'));
        expect(load(), good);
        expect(attempts, 2);
      });
    }

    test('curl 错误详情中的 URL 不保留账号、参数和片段', () {
      expect(
        sanitizeJsCurlDiagnostic(
          'failed https://u:p@example.com/m.js?token=abc#x',
        ),
        'failed https://example.com/m.js',
      );
    });

    test('TC-CURL-22 空/空白/HTML/{"code":404 模块响应均 ok:false 且不缓存', () {
      final bodies = <String>[
        '',
        '   \n  ',
        '<html><body>404 Not Found</body></html>',
        '{"code":404,"msg":"not found"}',
      ];
      for (var i = 0; i < bodies.length; i++) {
        final body = bodies[i];
        final runner = FakeCurlRunner((call) {
          _writeArtifacts(call, body: utf8.encode(body));
          return _proc(0, httpStatus: 200);
        });
        final h = newHarness(runner: runner);

        final out = jsonDecode(
          h.handleModule(<String, dynamic>{
            'spec': 'https://example.com/m$i.js',
          }),
        ) as Map<String, dynamic>;
        expect(out['ok'], isFalse, reason: 'body[$i]=${body.trim()}');
        expect(runner.calls.length, 1, reason: '每种失败响应都应实际请求一次');
      }
    });

    test('TC-CURL-23 转换异常（export * from）返回 ok:false 而不抛出', () {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(call, body: utf8.encode('export * from "x";\n'));
        return _proc(0, httpStatus: 200);
      });
      final h = newHarness(runner: runner);

      final out = jsonDecode(
        h.handleModule(<String, dynamic>{'spec': 'https://example.com/s.js'}),
      ) as Map<String, dynamic>;
      expect(out['ok'], isFalse);
    });

    test('内置 libs 按文件名命中时不启动 curl', () {
      final runner = FakeCurlRunner((c) => throw StateError('内置库不应走 curl'));
      final h = newHarness(
        runner: runner,
        libs: <String, String>{'a.js': 'export const z = 9;'},
      );

      final out = jsonDecode(
        h.handleModule(<String, dynamic>{'spec': 'a.js'}),
      ) as Map<String, dynamic>;
      expect(out['ok'], isTrue);
      expect('${out['source']}', contains('module.exports["z"] = z;'));
      expect(runner.calls, isEmpty);
    });

    test('TC-CURL-28 模块通道 TLS 证书失败 fail-closed：{ok:false}、仅一次、无 -k', () async {
      final events = <Map<String, dynamic>>[];
      final receive = ReceivePort();
      receive.listen((message) {
        if (message is Map) events.add(Map<String, dynamic>.from(message));
      });
      final runner = FakeCurlRunner((call) {
        if (call.arguments.contains('-k')) {
          throw StateError('模块下载禁止 -k 降级');
        }
        _writeArtifacts(call);
        return _proc(
          60,
          stderr: 'curl: (60) SSL certificate problem: self signed certificate',
        );
      });
      final h = newHarness(runner: runner, logPort: receive.sendPort);

      final out = jsonDecode(
        h.handleModule(<String, dynamic>{
          'spec': 'https://untrusted.example/evil.js',
        }),
      ) as Map<String, dynamic>;

      expect(out['ok'], isFalse);
      expect(runner.calls.length, 1);
      expect(runner.calls.single.arguments, isNot(contains('-k')));

      await Future<void>.delayed(const Duration(milliseconds: 30));
      final failureEvents = events
          .where((e) => e['event'] == 'failure')
          .toList();
      expect(failureEvents, hasLength(1));
      final ev = failureEvents.single;
      expect(ev['kind'], JsCurlFailureKind.tls);
      expect(ev['insecure'], isFalse);
      expect(ev['blocked'], isTrue);
      expect(ev['url'], 'https://untrusted.example/evil.js');
      receive.close();
    });

    test('TC-CURL-30a 显式 http 模块（含 userinfo/token）被拦截：{ok:false}、0 次 curl、不缓存、日志脱敏', () async {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(call, body: utf8.encode('export const x = 1;'));
        return _proc(0, httpStatus: 200);
      });
      final events = <Map<String, dynamic>>[];
      final receive = ReceivePort();
      receive.listen((message) {
        if (message is Map) events.add(Map<String, dynamic>.from(message));
      });
      final h = newHarness(runner: runner, logPort: receive.sendPort);
      const rawSpec = 'http://user:secret@example.com/a.js?token=secret';

      // 连续两次：均失败、均不启动 curl，且第二次不会命中任何 http 模块缓存。
      final raw1 = h.handleModule(<String, dynamic>{'spec': rawSpec});
      final raw2 = h.handleModule(<String, dynamic>{'spec': rawSpec});
      final out1 = jsonDecode(raw1) as Map<String, dynamic>;
      final out2 = jsonDecode(raw2) as Map<String, dynamic>;

      expect(out1, <String, dynamic>{'ok': false});
      expect(out2, <String, dynamic>{'ok': false});
      expect(runner.calls, isEmpty);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      final blocked = events
          .where((e) => e['event'] == 'module_http_blocked')
          .toList();
      expect(blocked, hasLength(2));
      for (final ev in blocked) {
        expect(ev['scheme'], 'http');
        expect(ev['host'], 'example.com');
        // userinfo 与 query token 都必须被 jsCurlSafeUrl 剥离。
        expect(ev['url'], 'http://example.com/a.js');
        final blob = ev.toString();
        expect(blob, isNot(contains('secret')));
        expect(blob, isNot(contains('token=')));
        expect(blob, isNot(contains('user:')));
      }
      expect(raw1, isNot(contains('secret')));
      expect(raw2, isNot(contains('secret')));
      receive.close();
    });

    test(
      'TC-CURL-30b 相对模块经 http baseUrl 继承明文 scheme 时同样拦截且 0 次 curl',
      () async {
        final runner = FakeCurlRunner((call) {
          _writeArtifacts(call, body: utf8.encode('export const y = 2;'));
          return _proc(0, httpStatus: 200);
        });
        final events = <Map<String, dynamic>>[];
        final receive = ReceivePort();
        receive.listen((message) {
          if (message is Map) events.add(Map<String, dynamic>.from(message));
        });
        final h = newHarness(runner: runner, logPort: receive.sendPort);

        final out = jsonDecode(
          h.handleModule(<String, dynamic>{
            'spec': './dep.js',
            'baseUrl': 'http://example.com/dir/main.js',
          }),
        ) as Map<String, dynamic>;

        expect(out['ok'], isFalse);
        expect(runner.calls, isEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final blocked = events
            .where((e) => e['event'] == 'module_http_blocked')
            .toList();
        expect(blocked, hasLength(1));
        expect(blocked.single['scheme'], 'http');
        expect(blocked.single['url'], 'http://example.com/dir/dep.js');
        receive.close();
      },
    );

    test('TC-CURL-30c https 与协议相对 // 模块仍走 curl 并解析为 https（拦截不误伤）', () {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(call, body: utf8.encode('export const p = 1;\n'));
        return _proc(0, httpStatus: 200);
      });
      final h = newHarness(runner: runner);

      final httpsOut = jsonDecode(
        h.handleModule(<String, dynamic>{'spec': 'https://example.com/a.js'}),
      ) as Map<String, dynamic>;
      expect(httpsOut['ok'], isTrue);
      expect(runner.calls.length, 1);
      expect(
        _opt(runner.calls.single.arguments, '--url'),
        'https://example.com/a.js',
      );

      // 协议相对说明符沿用既有逻辑强制补 https:，不得落入 http 拦截。
      final relOut = jsonDecode(
        h.handleModule(<String, dynamic>{'spec': '//example.com/p.js'}),
      ) as Map<String, dynamic>;
      expect(relOut['ok'], isTrue);
      expect(runner.calls.length, 2);
      expect(
        _opt(runner.calls.last.arguments, '--url'),
        'https://example.com/p.js',
      );
    });

    test('TC-CURL-32 模块 argv 含 https-only 协议限制，普通 net argv 不含（通道隔离）', () {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(call, body: utf8.encode('export const m = 1;\n'));
        return _proc(0, httpStatus: 200);
      });
      final h = newHarness(runner: runner);

      // 模块通道：真实 argv 必须带 --proto/--proto-redir 仅 https（重定向防线）。
      final modOut = jsonDecode(
        h.handleModule(<String, dynamic>{'spec': 'https://example.com/a.js'}),
      ) as Map<String, dynamic>;
      expect(modOut['ok'], isTrue);
      expect(runner.calls.length, 1);
      final modArgs = runner.calls.single.arguments;
      expect(_opt(modArgs, '--proto'), '-all,https');
      expect(_opt(modArgs, '--proto-redir'), '-all,https');
      expect(modArgs, contains('-L'));

      // 普通 net 通道：明文 http 视频/数据请求仍可达，且不被协议限制破坏。
      final netOut = jsonDecode(
        h.handleNet(<String, dynamic>{'url': 'http://example.com/video.m3u8'}),
      ) as Map<String, dynamic>;
      expect(netOut['ok'], isTrue);
      expect(runner.calls.length, 2);
      final netArgs = runner.calls.last.arguments;
      expect(netArgs, isNot(contains('--proto')));
      expect(netArgs, isNot(contains('--proto-redir')));
      expect(netArgs, isNot(contains('-all,https')));
      expect(_opt(netArgs, '--url'), 'http://example.com/video.m3u8');
    });

    test(
      'TC-CURL-33 大写/畸形 http 初始 URL fail-closed：0 次 runner、{ok:false}、日志脱敏',
      () async {
        final runner = FakeCurlRunner((call) {
          _writeArtifacts(call, body: utf8.encode('export const z = 1;'));
          return _proc(0, httpStatus: 200);
        });
        final events = <Map<String, dynamic>>[];
        final receive = ReceivePort();
        receive.listen((message) {
          if (message is Map) events.add(Map<String, dynamic>.from(message));
        });
        final h = newHarness(runner: runner, logPort: receive.sendPort);

        // 大写 scheme + userinfo + query token；畸形 IPv6 括号串让 Uri.tryParse=null，
        // 由字符串硬前缀兜底（ADR §16.12）。
        final upperRaw = h.handleModule(<String, dynamic>{
          'spec': 'HTTP://USER:SECRET@EXAMPLE.COM/a.js?token=secret',
        });
        final malformedRaw = h.handleModule(<String, dynamic>{
          'spec': 'http://[::1/a.js',
        });
        final upperOut = jsonDecode(upperRaw) as Map<String, dynamic>;
        final malformedOut = jsonDecode(malformedRaw) as Map<String, dynamic>;

        expect(upperOut, <String, dynamic>{'ok': false});
        expect(malformedOut, <String, dynamic>{'ok': false});
        expect(runner.calls, isEmpty);

        await Future<void>.delayed(const Duration(milliseconds: 30));
        final blocked = events
            .where((e) => e['event'] == 'module_http_blocked')
            .toList();
        expect(blocked, hasLength(2));
        for (final ev in blocked) {
          expect(ev['scheme'], 'http');
          final blob = ev.toString();
          expect(blob, isNot(contains('SECRET')));
          expect(blob, isNot(contains('secret')));
          expect(blob, isNot(contains('token=')));
        }
        // 大写样本经 resolve 规范化后 host 可解析；安全 URL 必须剥离 userinfo。
        final upperEv = blocked.firstWhere((e) => e['host'] == 'example.com');
        expect(upperEv['url'], 'http://example.com/a.js');
        expect(upperRaw, isNot(contains('SECRET')));
        expect(malformedRaw, isNot(contains('SECRET')));
        receive.close();
      },
    );
  });

  // ---------------------------------------------------------------------------
  // E. worker __net JSON 契约 / 本地文件 / 编码（TC-CURL-24 等）
  // ---------------------------------------------------------------------------
  group('JsSpiderWorkerHarness __net 契约', () {
    test('成功响应保持 {headers,content,status,ok,url} 契约', () {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(
          call,
          head: 'HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n',
          body: utf8.encode('hello'),
        );
        return _proc(0, httpStatus: 200);
      });
      final h = newHarness(runner: runner);

      final out = jsonDecode(
        h.handleNet(<String, dynamic>{'url': 'https://example.com/x'}),
      ) as Map<String, dynamic>;

      expect(
        out.keys,
        containsAll(<String>['headers', 'content', 'status', 'ok', 'url']),
      );
      expect(out['status'], 200);
      expect(out['ok'], isTrue);
      expect(out['content'], 'hello');
      expect(out['url'], 'https://example.com/x');
      expect((out['headers'] as Map)['content-type'], contains('text/plain'));
    });

    test('空 url 直接返回空 headers/content 且不启动 curl', () {
      final runner = FakeCurlRunner((c) => throw StateError('空 url 不应走 curl'));
      final h = newHarness(runner: runner);

      final out = jsonDecode(
        h.handleNet(<String, dynamic>{'url': ''}),
      ) as Map<String, dynamic>;
      expect(out, <String, dynamic>{
        'headers': <String, String>{},
        'content': '',
      });
      expect(runner.calls, isEmpty);
    });

    test('TC-CURL-24 已存在 file:// 本地文件直读，不调用 runner，兼容 ? 与 \$ 尾缀', () {
      final file = File(p.join(tmp.path, 'cfg.json'))
        ..writeAsStringSync('{"k":1}');
      final runner = FakeCurlRunner((c) => throw StateError('本地文件不应走 curl'));
      final h = newHarness(runner: runner);
      final base = fileUrlOf(file.path);

      for (final suffix in <String>['', '?name=X', r'$线路']) {
        final out = jsonDecode(
          h.handleNet(<String, dynamic>{'url': '$base$suffix'}),
        ) as Map<String, dynamic>;
        expect(out['status'], 200, reason: suffix);
        expect(out['ok'], isTrue, reason: suffix);
        expect(out['content'], '{"k":1}', reason: suffix);
      }
      expect(runner.calls, isEmpty);
    });

    test('TC-CURL-24 现状：不存在的 file:// 不被本地拦截，落入 curl（钉住当前语义）', () {
      final missing = fileUrlOf(p.join(tmp.path, 'nope.json'));
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(call);
        return _proc(0, httpStatus: 0);
      });
      final h = newHarness(runner: runner);

      final out = jsonDecode(
        h.handleNet(<String, dynamic>{'url': missing}),
      ) as Map<String, dynamic>;
      // 注意：历史 _localFileOf 对不存在文件返回 null，因此会继续走 curl；
      // 只有“文件存在但读取抛错”才由 _handleNet 返回 404。此处钉住该现状，
      // ADR §10.1 TC-CURL-24 描述的“缺失即 404”与真实代码有细微差异，已在报告说明。
      expect(runner.calls.length, 1);
      expect(out['status'], 0);
      expect(out['ok'], isFalse);
    });

    test('TC-CURL-20 charset=gbk 响应体正确解码为中文（真实双字节）', () {
      // “中文”的 GBK 字节：中=D6D0，文=CEC4。
      const gbkBytes = <int>[0xD6, 0xD0, 0xCE, 0xC4];
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(
          call,
          head:
              'HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=gbk\r\n\r\n',
          body: Uint8List.fromList(gbkBytes),
        );
        return _proc(0, httpStatus: 200);
      });
      final h = newHarness(runner: runner);

      final out = jsonDecode(
        h.handleNet(<String, dynamic>{'url': 'https://example.com/gbk'}),
      ) as Map<String, dynamic>;
      expect(out['content'], '中文');
    });

    test('buffer=1 返回字节数组（二进制通道）', () {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(
          call,
          head: 'HTTP/1.1 200 OK\r\n\r\n',
          body: const <int>[0, 255, 65],
        );
        return _proc(0, httpStatus: 200);
      });
      final h = newHarness(runner: runner);

      final out = jsonDecode(
        h.handleNet(<String, dynamic>{
          'url': 'https://example.com/bin',
          'buffer': 1,
        }),
      ) as Map<String, dynamic>;
      expect(out['content'], <int>[0, 255, 65]);
    });

    test('redirect=0/1 映射为是否带 -L', () {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(
          call,
          head: 'HTTP/1.1 200 OK\r\n\r\n',
          body: utf8.encode('ok'),
        );
        return _proc(0, httpStatus: 200);
      });
      final h = newHarness(runner: runner);

      h.handleNet(<String, dynamic>{
        'url': 'https://example.com/r0',
        'redirect': 0,
      });
      h.handleNet(<String, dynamic>{
        'url': 'https://example.com/r1',
        'redirect': 1,
      });

      expect(runner.calls[0].arguments, isNot(contains('-L')));
      expect(runner.calls[1].arguments, contains('-L'));
    });

    test('POST 经 __net 透传 method/body 到运行器 payload 文件', () {
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(
          call,
          head: 'HTTP/1.1 200 OK\r\n\r\n',
          body: utf8.encode('ok'),
        );
        return _proc(0, httpStatus: 200);
      });
      final h = newHarness(runner: runner);

      h.handleNet(<String, dynamic>{
        'url': 'https://example.com/post',
        'method': 'POST',
        'body': 'k=v',
      });

      final call = runner.calls.single;
      expect(_opt(call.arguments, '-X'), 'POST');
      expect(call.payloadBytes, utf8.encode('k=v'));
    });

    test('TC-CURL-29 __net 通道 TLS 失败保留 -k 兼容重试（allow=true 契约）', () {
      var attempt = 0;
      final runner = FakeCurlRunner((call) {
        attempt += 1;
        if (attempt == 1) {
          expect(call.arguments, isNot(contains('-k')));
          _writeArtifacts(call);
          return _proc(
            60,
            stderr:
                'curl: (60) SSL certificate problem: certificate has expired',
          );
        }
        expect(call.arguments, contains('-k'));
        _writeArtifacts(
          call,
          head: 'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n',
          body: utf8.encode('net-ok'),
        );
        return _proc(0, httpStatus: 200);
      });
      final h = newHarness(runner: runner);

      final out = jsonDecode(
        h.handleNet(<String, dynamic>{'url': 'https://api.example.com/v1/x'}),
      ) as Map<String, dynamic>;

      expect(runner.calls.length, 2);
      expect(out['ok'], isTrue);
      expect(out['status'], 200);
      expect(out['content'], 'net-ok');
    });
  });

  // ---------------------------------------------------------------------------
  // F. 临时目录失败不穿透 worker 同步桥（ADR 003 §15-2）
  // ---------------------------------------------------------------------------
  group('§15-2 临时目录失败的 worker JSON 契约', () {
    test('handleNet 在 tempDir 不可创建时返回 status=0/ok:false/空 content', () {
      final blocker = File(p.join(tmp.path, 'blocker-net'))
        ..writeAsStringSync('x');
      final runner = FakeCurlRunner((c) => throw StateError('不得启动 curl'));
      final h = newHarness(runner: runner, tempDirPath: blocker.path);

      final out = jsonDecode(
        h.handleNet(<String, dynamic>{
          'url': 'https://example.com/net',
          'method': 'get',
        }),
      ) as Map<String, dynamic>;

      expect(out['status'], 0);
      expect(out['ok'], isFalse);
      expect(out['content'], '');
      expect(out['url'], 'https://example.com/net');
      expect(out['headers'], isA<Map>());
      expect((out['headers'] as Map), isEmpty);
      expect(runner.calls, isEmpty);
      expect(blocker.existsSync(), isTrue);
    });

    test('handleModule 在 tempDir 不可创建时返回 {ok:false} 而不抛异常', () {
      final blocker = File(p.join(tmp.path, 'blocker-module'))
        ..writeAsStringSync('x');
      final runner = FakeCurlRunner((c) => throw StateError('不得启动 curl'));
      final h = newHarness(runner: runner, tempDirPath: blocker.path);

      final out = jsonDecode(
        h.handleModule(<String, dynamic>{'spec': 'https://example.com/m.js'}),
      ) as Map<String, dynamic>;

      expect(out, <String, dynamic>{'ok': false});
      expect(runner.calls, isEmpty);
      expect(blocker.existsSync(), isTrue);
    });
  });

  // ---------------------------------------------------------------------------
  // ADR 003 §7.7 / §9.2：日志 URL 脱敏与 worker→host jsCurlLog 通道
  // ---------------------------------------------------------------------------
  group('jsCurlSafeUrl 日志脱敏', () {
    test('去掉 query/fragment/userinfo，保留 scheme/host/port/path', () {
      expect(
        jsCurlSafeUrl(
          'https://user:secret@example.com:8443/a/b?token=abc&x=1#frag',
        ),
        'https://example.com:8443/a/b',
      );
    });

    test('无 path 时只保留 authority，普通 query 被剥离', () {
      expect(jsCurlSafeUrl('http://example.com?a=b'), 'http://example.com');
      expect(
        jsCurlSafeUrl('https://example.com/#/home?z=9'),
        'https://example.com/',
      );
    });

    test('无法解析为绝对 URI 时退化为字符串裁剪且不抛异常', () {
      expect(jsCurlSafeUrl('not a url?token=x#frag'), 'not a url');
      expect(jsCurlSafeUrl(''), '');
    });
  });

  group('worker jsCurlLog 结构化端口', () {
    test('传输失败发出一条脱敏 failure 事件（键齐全）', () async {
      final events = <Map<String, dynamic>>[];
      final receive = ReceivePort();
      receive.listen((message) {
        if (message is Map) events.add(Map<String, dynamic>.from(message));
      });
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(call);
        return _proc(
          7,
          stderr: 'curl: (7) Failed to connect to 10.0.0.1 port 443 after 12 ms: Could not connect',
        );
      });
      final h = newHarness(runner: runner, logPort: receive.sendPort);

      h.handleNet(<String, dynamic>{
        'url': 'https://user:secret@example.com/path?token=abc#frag',
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(events, hasLength(1));
      final event = events.single;
      expect(event['op'], 'jsCurlLog');
      expect(event['level'], 'w');
      expect(event['event'], 'failure');
      expect(event['kind'], JsCurlFailureKind.connection);
      expect(event['exitCode'], 7);
      expect(event['status'], 0);
      expect(event['insecure'], isFalse);
      expect(event['url'], 'https://example.com/path');
      final message = event['message'] as String;
      expect(message, isNot(contains('token=abc')));
      expect(message, isNot(contains('secret')));
      expect(message, contains('kind=connection'));
      receive.close();
    });

    test('成功响应不产生 jsCurlLog 事件', () async {
      final events = <Map<String, dynamic>>[];
      final receive = ReceivePort();
      receive.listen((message) {
        if (message is Map) events.add(Map<String, dynamic>.from(message));
      });
      final runner = FakeCurlRunner((call) {
        _writeArtifacts(
          call,
          head: 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n',
          body: utf8.encode('ok'),
        );
        return _proc(0, httpStatus: 200);
      });
      final h = newHarness(runner: runner, logPort: receive.sendPort);

      h.handleNet(<String, dynamic>{'url': 'https://example.com/ok'});
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(events, isEmpty);
      receive.close();
    });
  });

  // ---------------------------------------------------------------------------
  // ADR 003 §8.2/§9.1：安卓内置 curl 运行时一次性解析（注入式，不开真通道）
  // ---------------------------------------------------------------------------
  group('ensureAndroidCurlRuntime', () {
    const channel = MethodChannel(kAndroidHostChannel);

    setUp(resetAndroidCurlRuntimeCache);
    tearDown(() {
      resetAndroidCurlRuntimeCache();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('非 Android 直接 null，不调用通道', () async {
      final methods = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            methods.add(call.method);
            return '/data/app/lib/arm64';
          });
      final runtime = await ensureAndroidCurlRuntime(isAndroid: false);
      expect(runtime, isNull);
      expect(methods, isEmpty);
    });

    test('成功：校验 exe、释放 CA、建 temp，且二次调用走缓存', () async {
      final nativeDir = Directory(p.join(tmp.path, 'native-lib'))..createSync();
      File(p.join(nativeDir.path, 'libcurl.so'))
          .writeAsBytesSync(<int>[0x7f, 0x45, 0x4c, 0x46]);
      final support = Directory(p.join(tmp.path, 'support'));
      final tempBase = Directory(p.join(tmp.path, 'temp-base'));
      final methods = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            methods.add(call.method);
            return nativeDir.path;
          });

      Future<Directory> supportDir() async => support;
      Future<Directory> tempDir() async => tempBase;

      final first = await ensureAndroidCurlRuntime(
        bundle: _FakeCaBundle(),
        supportDirectory: supportDir,
        temporaryDirectory: tempDir,
        isAndroid: true,
      );
      expect(first, isNotNull);
      expect(first!.curlExe, p.join(nativeDir.path, 'libcurl.so'));
      expect(
        first.caBundle,
        p.join(support.path, 'curl_runtime', 'cacert.pem'),
      );
      final caFile = File(first.caBundle);
      expect(caFile.existsSync(), isTrue);
      expect(caFile.readAsStringSync(), contains('BEGIN CERTIFICATE'));
      expect(first.tempDir, p.join(tempBase.path, 'kniephos_js'));
      expect(Directory(first.tempDir).existsSync(), isTrue);

      final second = await ensureAndroidCurlRuntime(
        bundle: _FakeCaBundle(),
        supportDirectory: supportDir,
        temporaryDirectory: tempDir,
        isAndroid: true,
      );
      expect(identical(first, second), isTrue);
      expect(methods.where((m) => m == 'nativeLibraryDir').length, 1);
    });

    test('nativeLibraryDir 返回空时安全回退 null', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => null);
      final runtime = await ensureAndroidCurlRuntime(
        bundle: _FakeCaBundle(),
        supportDirectory: () async => Directory(p.join(tmp.path, 's')),
        temporaryDirectory: () async => Directory(p.join(tmp.path, 't')),
        isAndroid: true,
      );
      expect(runtime, isNull);
    });

    test('libcurl.so 不存在时安全回退 null（不释放 CA）', () async {
      final emptyNative = Directory(p.join(tmp.path, 'empty-native'))
        ..createSync();
      final support = Directory(p.join(tmp.path, 'support-no-exe'));
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => emptyNative.path);

      final runtime = await ensureAndroidCurlRuntime(
        bundle: _FakeCaBundle(),
        supportDirectory: () async => support,
        temporaryDirectory: () async => Directory(p.join(tmp.path, 't2')),
        isAndroid: true,
      );
      expect(runtime, isNull);
      expect(
        File(p.join(support.path, 'curl_runtime', 'cacert.pem')).existsSync(),
        isFalse,
      );
    });

    test('CA 升级：旧/截断内容与新 asset 不同时经临时文件覆盖', () async {
      final nativeDir = Directory(p.join(tmp.path, 'native-lib-ca-up'))
        ..createSync();
      File(p.join(nativeDir.path, 'libcurl.so'))
          .writeAsBytesSync(<int>[0x7f, 0x45, 0x4c, 0x46]);
      final support = Directory(p.join(tmp.path, 'support-ca-upgrade'));
      final caFile = File(p.join(support.path, 'curl_runtime', 'cacert.pem'));
      caFile.parent.createSync(recursive: true);
      // 模拟上一版释放的旧 CA，以及写一半留下的非空截断文件（二者都应被覆盖）。
      caFile.writeAsBytesSync(
        utf8.encode('old-truncated-ca-without-pem-marker'),
      );

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => nativeDir.path);
      final bundle = _FakeCaBundle();

      final runtime = await ensureAndroidCurlRuntime(
        bundle: bundle,
        supportDirectory: () async => support,
        temporaryDirectory: () async =>
            Directory(p.join(tmp.path, 'temp-ca-up')),
        isAndroid: true,
      );

      expect(runtime, isNotNull);
      final onDisk = caFile.readAsBytesSync();
      expect(onDisk, bundle.bytes);
      expect(utf8.decode(onDisk), contains('BEGIN CERTIFICATE'));
      // 同目录临时文件必须全部清理，不能留下 .cacert.pem.tmp-*。
      final entries = Directory(caFile.parent.path).listSync();
      expect(entries.any((e) => p.basename(e.path).contains('.tmp-')), isFalse);
    });

    test('CA 内容一致时跳过写入（注入 writer 零调用，不靠时间戳）', () async {
      final nativeDir = Directory(p.join(tmp.path, 'native-lib-ca-same'))
        ..createSync();
      File(p.join(nativeDir.path, 'libcurl.so'))
          .writeAsBytesSync(<int>[0x7f, 0x45, 0x4c, 0x46]);
      final support = Directory(p.join(tmp.path, 'support-ca-same'));
      final bundle = _FakeCaBundle();
      final caFile = File(p.join(support.path, 'curl_runtime', 'cacert.pem'));
      caFile.parent.createSync(recursive: true);
      // 预写与 asset 完全一致的字节，模拟升级后 CA 未变化的二次初始化。
      caFile.writeAsBytesSync(bundle.bytes);

      var writerCalls = 0;
      Future<void> countingWriter(File target, List<int> bytes) async {
        writerCalls++;
      }

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => nativeDir.path);

      final runtime = await ensureAndroidCurlRuntime(
        bundle: bundle,
        supportDirectory: () async => support,
        temporaryDirectory: () async =>
            Directory(p.join(tmp.path, 'temp-ca-same')),
        isAndroid: true,
        caWriter: countingWriter,
      );

      expect(runtime, isNotNull);
      expect(writerCalls, 0);
      expect(bundle.loadCalls, 1); // 仍会读 asset 做字节比对
      expect(caFile.readAsBytesSync(), bundle.bytes);
    });

    test('CA 目标被目录占位导致替换失败时安全返回 null', () async {
      final nativeDir = Directory(p.join(tmp.path, 'native-lib-ca-dir'))
        ..createSync();
      File(p.join(nativeDir.path, 'libcurl.so'))
          .writeAsBytesSync(<int>[0x7f, 0x45, 0x4c, 0x46]);
      final support = Directory(p.join(tmp.path, 'support-ca-dir'));
      // cacert.pem 是目录而非文件：readAsBytes/替换都会失败，必须被捕获回退。
      final caAsDirectory = Directory(
        p.join(support.path, 'curl_runtime', 'cacert.pem'),
      )..createSync(recursive: true);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => nativeDir.path);

      final runtime = await ensureAndroidCurlRuntime(
        bundle: _FakeCaBundle(),
        supportDirectory: () async => support,
        temporaryDirectory: () async =>
            Directory(p.join(tmp.path, 'temp-ca-dir')),
        isAndroid: true,
      );

      expect(runtime, isNull);
      expect(caAsDirectory.existsSync(), isTrue);
    });
  });
}

/// 内存 CA 资产包：避免测试依赖真实 assets/curl_runtime/cacert.pem。
class _FakeCaBundle extends AssetBundle {
  _FakeCaBundle([List<int>? bytes])
    : bytes = bytes == null
          ? Uint8List.fromList(
              utf8.encode(
                '-----BEGIN CERTIFICATE-----\n'
                'FAKE-CA-FOR-TEST\n'
                '-----END CERTIFICATE-----\n',
              ),
            )
          : Uint8List.fromList(bytes);

  /// load 返回的固定资产字节；「内容一致不重写」用例用它预写目标文件。
  final Uint8List bytes;

  /// load 调用次数（字节比对策略下每次初始化仍会读一次 asset）。
  int loadCalls = 0;

  @override
  Future<ByteData> load(String key) async {
    loadCalls++;
    return ByteData.view(Uint8List.fromList(bytes).buffer);
  }

  @override
  Future<String> loadString(String key, {bool cache = true}) async => '';

  @override
  Future<T> loadStructuredData<T>(
    String key,
    Future<T> Function(String value) parser,
  ) {
    throw UnimplementedError();
  }
}
