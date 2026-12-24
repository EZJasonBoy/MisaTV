import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/core/app_variant.dart';
import 'package:kniephos/core/net/app_http.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/models/viewer_identity.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/cms_source.dart';
import 'package:kniephos/services/download/download_settings.dart';
import 'package:kniephos/services/drive/baidu_native.dart';
import 'package:kniephos/services/drive/drive_guest.dart';
import 'package:kniephos/services/drive/quark_native.dart';
import 'package:kniephos/services/drive/uc_native.dart';
import 'package:kniephos/services/jar_spider_service.dart';
import 'package:kniephos/services/js_spider_service.dart';
import 'package:kniephos/services/live_service.dart';
import 'package:kniephos/services/local_store.dart';
import 'package:kniephos/services/py_spider_service.dart';
import 'package:kniephos/services/search_service.dart';
import 'package:kniephos/services/source_service.dart';
import 'package:kniephos/state/app_state.dart';
import 'package:kniephos/ui/pages/features_page.dart';
import 'package:kniephos/ui/pages/home_page.dart';
import 'package:kniephos/ui/pages/player_page.dart';
import 'package:kniephos/ui/raw_play.dart';
import 'package:kniephos/ui/widgets/glass.dart';
import 'package:kniephos/ui/widgets/drive_share_push.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

/// 只替换视频平台，输入、剪贴板、路由和 PlayerPage 均走应用本身。
class _PushPlatform extends VideoPlayerPlatform {
  final opened = <String?>[];
  final headers = <Map<String, String>>[];
  final played = <int>[];

  @override
  Future<void> init() async {}
  @override
  Future<int> createWithOptions(VideoCreationOptions options) async {
    opened.add(options.dataSource.uri);
    headers.add(options.dataSource.httpHeaders);
    return opened.length;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    // 和真实平台一样持续订阅，换集时由播放器取消。让取消在测试时钟内完成。
    final events = StreamController<VideoEvent>(onCancel: () async {});
    events.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: const Duration(minutes: 2),
        size: const Size(640, 360),
      ),
    );
    return events.stream;
  }

  @override
  Future<void> dispose(int playerId) async {}
  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<void> play(int playerId) async => played.add(playerId);
  @override
  Future<void> pause(int playerId) async {}
  @override
  Future<void> seekTo(int playerId, Duration position) async {}
  @override
  Future<Duration> getPosition(int playerId) async =>
      const Duration(milliseconds: 125);
  @override
  Widget buildViewWithOptions(VideoViewOptions options) => const SizedBox();
}

Future<AppState> _app() async {
  final http = AppHttp();
  final source = SourceService(
    CmsSource(http),
    JsSpiderService(),
    PySpiderService(),
    JarSpiderService(http: http),
  );
  return AppState(
    store: await LocalStore.create(),
    http: http,
    sourceService: source,
    searchService: SearchService(source),
    liveService: LiveService(http, source),
    driveTokens: <String, String>{},
  );
}

/// 生产环境里功能页始终挂在 AppShell / ImmersiveShell 的 Scaffold 下，
/// ListTile 依赖它提供 Material 祖先；测试里补一个同样的外壳。
Widget _wrap(AppState app, Widget home) => AppScope(
  state: app,
  child: MaterialApp(
    theme: ThemeData.dark(useMaterial3: true),
    home: Scaffold(body: home),
  ),
);

void main() {
  test('推送区分签名直链、网盘分享、网页和无效输入', () {
    const signed = 'https://cdn.example.org/stream?token=a%2Bb&part=2';
    expect(directPushUrl('  $signed '), signed);
    expect(directPushUrl('http://example.org/电影.m3u8'), isNotNull);
    for (final value in [
      'file:///tmp/a.mp4',
      'https://',
      'https://a:b@example.org/v',
      'https://pan.quark.cn/s/abcdef',
      'https://v.qq.com/x/cover/id.html',
      '随便一段文字',
    ]) {
      expect(directPushUrl(value), isNull, reason: value);
    }
  });

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('预取快捷开关与下载页共享设置，保留限制且不影响其他成员', () async {
    final app = await _app();
    final owner = app.activeViewerId;
    const other = ViewerId('other');
    final store = DownloadSettingsStore();
    await store.save(
      owner.value,
      const DownloadSettings(
        cacheQuotaMb: 768,
        prefetch: PrefetchSettings(
          mode: PrefetchMode.nextTwo,
          trafficLimitMb: 128,
        ),
      ),
    );
    expect(app.preloadEnabled, isTrue);
    await app.setPreloadEnabled(true);
    expect((await store.load(owner.value)).prefetch.mode, PrefetchMode.nextTwo);
    expect(app.downloadSettingsFor(other).prefetch.enabled, isFalse);
    await app.setPreloadEnabled(false);
    expect(app.preloadEnabled, isFalse);
    await app.setPreloadEnabled(true);
    final saved = await store.load(owner.value);
    expect(saved.prefetch.wifiOnly, isTrue);
    expect(saved.prefetch.trafficLimitMb, 128);
    expect(saved.cacheQuotaMb, 768);
  });

  test('媒体服务器历史只保留可重新取源的条目路径', () async {
    final app = await _app();
    const entry = 'https://media.example.test/Videos/16/stream';
    await app.recordHistory(
      detail: const VodDetail(id: '16', name: 'movie', sourceKey: 'media:srv'),
      site: null,
      flag: 'direct',
      episodeName: '正片',
      episodeIndex: 0,
      url: '$entry.mp4?PlaySessionId=transient',
      rawUrl: '$entry?api_key=transient',
      headers: const {'Authorization': 'secret', 'Referer': 'transient'},
    );
    final saved = app.historyFor('media:srv', '16')!;
    expect(saved.url, entry);
    expect(saved.rawUrl, entry);
    expect(saved.headers, isEmpty);
  });

  test('推送只提取一条链接，保留签名和分享文案中的提取码', () {
    const signed = 'https://cdn.example.org/file.mp4?sign=aa%2Bb&part=1';
    expect(parsePushInput('视频地址：\u200b$signed\n请用播放器打开')?.link, signed);
    expect(parsePushInput('视频 $signed\n$signed'), isNull);
    expect(parsePushInput('链接 https://a:b@example.org/test.mp4'), isNull);
    expect(parsePushInput('链接 https://v.qq.com/x/cover/test.html'), isNull);
    final quark = parsePushInput(
      '夸克网盘分享\nhttps://pan.quark.cn/s/testabc\n提取码：Ab12',
    );
    expect(quark?.provider, 'quark');
    expect(extractQuarkShare(quark!.link)?.passcode, 'Ab12');
    final uc = parsePushInput(
      '链接：https://drive.uc.cn/s/testabc?x=1#folder\n密码 ab12',
    );
    expect(uc?.provider, 'uc');
    expect(extractUcShare(uc!.link)?.passcode, 'ab12');
    final baidu = parsePushInput(
      '百度网盘链接：https://pan.baidu.com/s/1testabcdef?pwd=0012 提取码 9999',
    );
    expect(baidu?.provider, 'baidu');
    expect(extractBaiduShare(baidu!.link)?.pwd, '0012');
  });

  testWidgets('空订阅时首页即可推送，出错可原地改正，光鸭分享可进入详情', (tester) async {
    final app = await _app();
    await tester.pumpWidget(_wrap(app, const HomePage()));
    await tester.ensureVisible(find.text('推送播放'));
    await tester.tap(find.text('推送播放'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '无效');
    await tester.tap(find.text('播放'));
    await tester.pumpAndSettle();
    expect(find.textContaining('请提供一条 HTTP(S)'), findsOneWidget);
    await tester.enterText(
      find.byType(TextFormField),
      '链接：https://www.guangyapan.com/s/sample_test#/share',
    );
    await tester.tap(find.text('播放'));
    await tester.pumpAndSettle();
    expect(find.text('播放详情'), findsOneWidget);
    expect(find.byType(PlayerPage), findsNothing);
  });

  for (final (drive, domain) in [
    ('夸克', 'pan.quark.cn'),
    ('UC', 'drive.uc.cn'),
  ]) {
    testWidgets('$drive单文件未登录时先征得本次同意，不改变免登录开关', (tester) async {
      final app = await _app();
      // 仅验证授权及取链失败流程，测试环境不加载原生解码库。
      app.playerSettings = app.playerSettings.copyWith(useFfmpeg: false);
      final calls = <String>[];
      await tester.pumpWidget(_wrap(app, const Text('推送入口')));
      playDriveShare(
        tester.element(find.text('推送入口')),
        app,
        'https://$domain/s/testabc123456',
        shareTransport: (request) async {
          final action = request.uri.pathSegments.last;
          calls.add(action);
          // 第二次申请模拟分享失效，确认不会继续访问真实网盘。
          final data = calls.length > 2
              ? <String, dynamic>{}
              : action == 'token'
              ? {'stoken': 'session'}
              : {
                  'list': [
                    {
                      'file_type': 1,
                      'file_name': '正片.mp4',
                      'fid': 'one',
                      'share_fid_token': 'key',
                    },
                  ],
                };
          return GuestResponse(
            status: 200,
            text: jsonEncode({'code': 0, 'data': data}),
          );
        },
      );
      await tester.pumpAndSettle();
      expect(calls, ['token', 'detail']);
      expect(find.byType(PlayerPage), findsNothing);
      await tester.tap(find.text('仅本次免登录播放'));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(calls, ['token', 'detail', 'token']);
      expect(app.playerSettings.driveGuestLinks, isFalse);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 26));
    });

    testWidgets('$drive未绑定且免登录直链关闭时仍能展开分享详情，不自动取链', (tester) async {
      final app = await _app();
      final calls = <String>[];
      await tester.pumpWidget(_wrap(app, const Text('推送入口')));
      playDriveShare(
        tester.element(find.text('推送入口')),
        app,
        'https://$domain/s/testabc123456#/list/share',
        shareTransport: (request) async {
          final action = request.uri.pathSegments.last;
          calls.add(action);
          expect(
            request.headers.keys.map((key) => key.toLowerCase()),
            isNot(contains('cookie')),
          );
          return GuestResponse(
            status: 200,
            text: jsonEncode({
              'code': 0,
              'data': action == 'token'
                  ? {'stoken': 'session'}
                  : {
                      'share': {'title': '示例合集'},
                      'list': [
                        for (final i in [10, 2, 1])
                          {
                            'file_type': 1,
                            'file_name': '第$i集.mp4',
                            'fid': '$i',
                            'share_fid_token': 'file$i',
                          },
                      ],
                    },
            }),
          );
        },
      );
      await tester.pumpAndSettle();
      expect(find.text('播放详情'), findsOneWidget);
      expect(find.text('示例合集'), findsOneWidget);
      expect(find.text('$drive网盘 · 共 3 个视频'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('第2集.mp4')).dy,
        lessThan(tester.getTopLeft(find.text('第10集.mp4')).dy),
      );
      expect(find.byType(PlayerPage), findsNothing);
      await tester.tap(find.text('第2集.mp4'));
      await tester.pumpAndSettle();
      expect(find.textContaining('播放时请绑定$drive账号'), findsOneWidget);
      expect(calls, ['token', 'detail']);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('单视频分享自动取原文件的无扩展名地址，直接进入播放器', (tester) async {
    final app = await _app();
    final previous = VideoPlayerPlatform.instance;
    final platform = _PushPlatform();
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    final messenger = tester.binding.defaultBinaryMessenger;
    const window = MethodChannel('window_manager');
    messenger.setMockMethodCallHandler(window, (call) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(window, null));
    await tester.pumpWidget(_wrap(app, const Text('推送入口')));
    const stream =
        'https://cdn.example.test/stream/once?part=1&part=2&sig=a%2Bb';
    final selected = <String>[];
    playDriveShare(
      tester.element(find.text('推送入口')),
      app,
      'https://www.guangyapan.com/s/sample_test',
      shareTransport: (request) async {
        final action = request.uri.pathSegments.last;
        if (action == 'get_share_download_url') {
          selected.add(jsonDecode(request.body!)['fileId'] as String);
        }
        final data = switch (action) {
          'get_share_summary' => {'title': '单集', 'totalFileNum': 1},
          'get_share_access_token' => {'accessToken': 'session'},
          'get_share_page_files_list' => {
            'list': [
              {'fileName': '正片.mp4', 'fileId': 'video'},
              {'fileName': '字幕.srt', 'fileId': 'subtitle'},
            ],
          },
          'get_share_download_url' => {'downloadUrl': stream},
          _ => throw StateError('未预期的调用'),
        };
        return GuestResponse(
          status: 200,
          text: jsonEncode({'code': 0, 'data': data}),
        );
      },
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(selected, ['video']);
    expect(find.byType(PlayerPage), findsOneWidget);
    expect(platform.opened, [stream]);
    expect(platform.played, contains(1));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 26));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('临时分享按选择的索引取链，播放器下一集再次取链', (tester) async {
    final app = await _app();
    final previous = VideoPlayerPlatform.instance;
    final platform = _PushPlatform();
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    final messenger = tester.binding.defaultBinaryMessenger;
    const window = MethodChannel('window_manager');
    messenger.setMockMethodCallHandler(window, (call) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(window, null));
    await tester.pumpWidget(_wrap(app, const Text('播放详情')));
    final selected = <int>[];
    openRawPlayback(
      tester.element(find.text('播放详情')),
      title: '示例合集',
      subtitle: '夸克网盘分享',
      sourceKey: 'drive-push',
      flag: '夸克',
      initialIndex: 1,
      episodes: [
        for (var i = 0; i < 3; i++)
          Episode(name: '第${i + 1}集', url: 'drive-push:quark/$i'),
      ],
      resolveEpisode: (i) async {
        selected.add(i);
        return PlayResult(url: 'http://127.0.0.1:8127/$i.mp4');
      },
    );
    Future<void> pumpPlayer() async {
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await pumpPlayer();
    expect(selected, [1]);
    expect(
      tester.widget<PlayerPage>(find.byType(PlayerPage)).session.ephemeral,
      isTrue,
    );
    // TV 在画面中央显示切集按钮，桌面版通过底栏的提示定位。
    await tester.tap(
      kMisaTv
          ? find.byIcon(Icons.skip_next_rounded).first
          : find.byTooltip('下一集').first,
    );
    await pumpPlayer();
    expect(selected, [1, 2]);
    expect(platform.opened, [
      'http://127.0.0.1:8127/1.mp4',
      'http://127.0.0.1:8127/2.mp4',
    ]);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 26));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  for (final quotes in [true, false]) {
    testWidgets('首页台词开关 $quotes 时推送入口在订阅加号左边', (tester) async {
      final app = await _app();
      app.showMovieQuotes = quotes;
      app.debugSetConfig(
        const SiteConfig(
          sites: [
            SourceBean(
              key: 'fixture',
              name: '测试',
              type: 1,
              api: 'https://site.invalid/cms',
            ),
          ],
        ),
      );
      await tester.pumpWidget(_wrap(app, const HomePage()));
      await tester.pump();
      final push = find.byTooltip('推送播放');
      final add = find.byTooltip('导入配置');
      expect(tester.getCenter(push).dx, lessThan(tester.getCenter(add).dx));
      expect(tester.getCenter(push).dy, tester.getCenter(add).dy);
      await tester.tap(push);
      await tester.pumpAndSettle();
      expect(find.text('粘贴并播放'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 30));
    });
  }

  /// 点开某张卡片的标题栏（功能区默认折叠）。
  Future<void> expandCard(WidgetTester tester, String cardTitle) async {
    final title = find.text(cardTitle);
    await tester.scrollUntilVisible(
      title,
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    await tester.tap(title);
    await tester.pumpAndSettle();
  }

  for (final (paste, url, suffix) in [
    for (final paste in [false, true])
      (paste, 'http://127.0.0.1:8127/test.mp4?x=a%2Bb&part=1', ''),
    (
      true,
      'https://cdn.example.test/video.m3u8?sig=a%2Bb',
      '@Referer=https://ref.example.test/@UA=Demo Player',
    ),
    (
      false,
      'https://cdn.example.test/play/once?sig=a%2Bb&part=1&part=2',
      '\nReferer: https://ref.example.test/\nUser-Agent: Demo Player',
    ),
  ]) {
    testWidgets(
      'Windows 推送：${paste ? '粘贴' : '手输'}${suffix.isEmpty ? ' MP4' : '带请求头的直链'}进入播放器并发出播放指令',
      (tester) async {
        final input = '$url$suffix';
        final app = await _app();
        final previous = VideoPlayerPlatform.instance;
        final platform = _PushPlatform();
        VideoPlayerPlatform.instance = platform;
        addTearDown(() => VideoPlayerPlatform.instance = previous);
        final messenger = tester.binding.defaultBinaryMessenger;
        const window = MethodChannel('window_manager');
        messenger.setMockMethodCallHandler(window, (call) async => false);
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.getData') return {'text': input};
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(window, null);
          messenger.setMockMethodCallHandler(SystemChannels.platform, null);
        });
        await tester.pumpWidget(_wrap(app, const FeaturesPage()));
        await expandCard(tester, '推送');
        await tester.tap(find.text('推送播放'));
        await tester.pumpAndSettle();
        if (!paste) await tester.enterText(find.byType(TextFormField), input);
        await tester.tap(find.text(paste ? '粘贴并播放' : '播放'));
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.byType(PlayerPage), findsOneWidget);
        expect(platform.opened, [url]);
        if (suffix.isNotEmpty) {
          expect(platform.headers.single, {
            'Referer': 'https://ref.example.test/',
            'User-Agent': 'Demo Player',
          });
          final session = tester
              .widget<PlayerPage>(find.byType(PlayerPage))
              .session;
          expect(session.ephemeral, isTrue);
          expect(session.episodes.single.url, 'direct-push:0');
          final retry = await session.resolveEpisode!(0);
          expect(retry.url, url);
          expect(retry.headers, platform.headers.single);
          expect(retry.webMediaKind, isNotNull);
        }
        expect(platform.played, contains(1));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 26));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );
  }

  /// 展开某张卡片再按标题定位它里面的开关。
  ///
  /// 功能页有 3 张卡片、上千像素高，视口外的卡片根本不在树的可命中区域，
  /// 必须先 scrollUntilVisible；按 index 取 first 也会随卡片顺序变化而
  /// 静默指错控件（加卡片时正是这样失效的）。
  Future<SwitchListTile> switchInCard(
    WidgetTester tester,
    String cardTitle,
  ) async {
    await expandCard(tester, cardTitle);
    final card = find
        .ancestor(of: find.text(cardTitle), matching: find.byType(GlassPanel))
        .first;
    return tester.widget<SwitchListTile>(
      find.descendant(of: card, matching: find.byType(SwitchListTile)),
    );
  }

  testWidgets('卡片默认折叠，点标题栏才展开', (tester) async {
    final app = await _app();
    await tester.pumpWidget(_wrap(app, const FeaturesPage()));
    await tester.pump();

    // 折叠时内容不在树里，只留标题与状态摘要。
    expect(find.text('一起看'), findsOneWidget);
    expect(find.text('创建房间'), findsNothing);
    expect(find.text('允许其他设备推送到本机'), findsNothing);

    await expandCard(tester, '一起看');
    expect(find.text('创建房间'), findsOneWidget);
    expect(find.text('加入房间'), findsOneWidget);
  });

  testWidgets('推送入口：默认折叠，展开后可打开输入弹窗', (tester) async {
    final app = await _app();
    await tester.pumpWidget(_wrap(app, const FeaturesPage()));
    await tester.pump();

    expect(find.text('推送'), findsOneWidget);
    // 没绑定任何网盘账号时，卡片右侧直接说明。
    expect(find.text('未绑定账号'), findsOneWidget);

    await expandCard(tester, '推送');
    expect(find.text('推送播放'), findsOneWidget);

    await tester.tap(find.text('推送播放'));
    await tester.pumpAndSettle();
    expect(find.text('视频直链或网盘分享链接'), findsOneWidget);
    expect(find.text('粘贴并播放'), findsOneWidget);
    // 弹窗里逐家标出绑定状态，并说明绑定入口。
    expect(find.text('夸克 未绑定'), findsOneWidget);
    expect(find.text('UC 未绑定'), findsOneWidget);
    expect(find.text('百度 未绑定'), findsOneWidget);
    expect(find.textContaining('可先查看分享目录'), findsWidgets);
  });

  testWidgets('推送弹窗：已绑定的网盘标为已绑定', (tester) async {
    final app = await _app();
    app.driveTokens['quark'] = '__puus=test';
    await tester.pumpWidget(_wrap(app, const FeaturesPage()));
    await tester.pump();

    // 卡片右侧摘要同步反映绑定情况。
    expect(find.text('已绑定 夸克'), findsOneWidget);

    await expandCard(tester, '推送');
    await tester.tap(find.text('推送播放'));
    await tester.pumpAndSettle();
    expect(find.text('夸克 已绑定'), findsOneWidget);
    expect(find.text('UC 未绑定'), findsOneWidget);
    expect(find.textContaining('可先查看分享目录'), findsWidgets);
  });

  testWidgets('功能页承载接收流转与内容过滤，默认状态正确', (tester) async {
    final app = await _app();
    await tester.pumpWidget(_wrap(app, const FeaturesPage()));
    await tester.pump();

    expect(find.text('功能'), findsOneWidget);
    // 三张卡片的标题都在（折叠态也显示）。
    expect(find.text('一起看'), findsOneWidget);
    expect(find.text('接收设备流转'), findsOneWidget);
    expect(find.text('内容过滤'), findsOneWidget);

    // 接收设备流转：默认不开启，避免应用一启动就在局域网里可见。
    expect((await switchInCard(tester, '接收设备流转')).value, isFalse);
    expect(find.text('允许其他设备推送到本机'), findsOneWidget);

    // 内容过滤：默认关闭。
    expect((await switchInCard(tester, '内容过滤')).value, isFalse);
    expect(find.text('屏蔽 R18 / 成人内容'), findsOneWidget);
  });

  testWidgets('内容过滤开启后开关与状态同步', (tester) async {
    final app = await _app();
    // 直接写入已开启且带密码的配置，绕过密码弹窗（弹窗本身由人工流程覆盖）。
    await app.setContentFilter(
      app.contentFilter.copyWith(enabled: true, passwordHash: 'scrypt\$x\$y'),
    );
    await tester.pumpWidget(_wrap(app, const FeaturesPage()));
    await tester.pump();

    expect((await switchInCard(tester, '内容过滤')).value, isTrue);
  });

  // 真实的 HTTP 服务不能在 testWidgets 的 fake_async 里启动（会留下
  // _HttpServer 的 idleTimeout 定时器，测试结束时被判为 pending timer）。
  // 这里用 test() 走真实 IO，只验证状态机本身。
  test('接收流转开关切换状态且可关闭', () async {
    final app = await _app();
    addTearDown(app.stopLanSyncServer);

    expect(app.flowReceiveEnabled, isFalse);
    await app.setFlowReceiveEnabled(true);
    expect(app.flowReceiveEnabled, isTrue);

    await app.setFlowReceiveEnabled(false);
    expect(app.flowReceiveEnabled, isFalse);
  });

  testWidgets('Windows 功能页可开关预加载下一集', (tester) async {
    final app = await _app();
    await tester.pumpWidget(_wrap(app, const FeaturesPage()));
    final tile = await switchInCard(tester, '预加载下一集');
    expect(tile.value, isFalse);
    final label = find.text('提前缓存下一集首个分片');
    await tester.ensureVisible(label);
    await tester.pumpAndSettle();
    for (final enabled in [true, false]) {
      await tester.tap(label);
      await tester.pumpAndSettle();
      expect(app.playerSettings.preloadNext, enabled);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('网盘免登录直链：默认关闭，开启后开关同步', (tester) async {
    final app = await _app();
    await tester.pumpWidget(_wrap(app, const FeaturesPage()));
    await tester.pump();

    expect(find.text('网盘免登录直链'), findsOneWidget);
    await expandCard(tester, '网盘免登录直链');
    final card = find
        .ancestor(of: find.text('网盘免登录直链'), matching: find.byType(GlassPanel))
        .first;
    SwitchListTile tile() => tester.widget<SwitchListTile>(
      find.descendant(of: card, matching: find.byType(SwitchListTile)),
    );

    // 默认关闭：游客接口无保障，必须由用户显式开启。
    expect(tile().value, isFalse);

    await app.setPlayerSettings(
      app.playerSettings.copyWith(driveGuestLinks: true),
    );
    await tester.pumpAndSettle();
    expect(tile().value, isTrue);
    expect(find.text('已开启'), findsWidgets);
  });

  testWidgets('窄屏与宽屏都不溢出', (tester) async {
    final app = await _app();
    await tester.pumpWidget(_wrap(app, const FeaturesPage()));
    await tester.pump();

    for (final size in const [
      Size(1920, 1080),
      Size(800, 600),
      Size(390, 844),
    ]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(tester.takeException(), isNull, reason: 'size=$size');
    }
    await tester.binding.setSurfaceSize(null);
  });
}
