import 'dart:convert';

import 'package:kniephos/services/relay/vod_transfer.dart';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kniephos/services/diagnostics/play_diagnosis.dart';
import 'package:kniephos/services/diagnostics/windows_render_stats.dart';
import 'package:kniephos/ui/widgets/play_diagnosis_panel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('诊断取流只在查看期间刷新，退出停止轮询', (tester) async {
    final recorder = PlayDiagnosisRecorder();
    final request = recorder.beginRequest(
      kind: PlayKind.vod,
      platform: PlayPlatform.windows,
      kernel: PlayKernel.fvpLibmdk,
      startKind: PlayStartKind.cold,
    );
    final token = recorder.beginAttempt(request, lineRef: 'demo')!;
    recorder.endAttempt(request, token, AttemptOutcome.success);
    recorder.freezeStartup(request);
    final transfer = VodTransfer()
      ..mode = 'HTTP Range 并发预读'
      ..active = 3
      ..peak = 3;
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlayDiagnosisBody(
            recorder: recorder,
            sample: () {
              calls++;
              return (transfer: transfer, ahead: 4.2);
            },
          ),
        ),
      ),
    );
    expect(find.byKey(const Key('vod-transfer-live')), findsOneWidget);
    expect(find.textContaining('在途请求 3 / 3'), findsOneWidget);
    transfer.active = 0;
    transfer.width = 2;
    transfer.remembered = 2;
    transfer.adjustment = 'HTTP 429 限流退避';
    transfer.diskHits = 2;
    await tester.pump(const Duration(seconds: 1));
    expect(find.textContaining('在途请求 0 / 2'), findsOneWidget);
    expect(find.textContaining('并发记忆 2 路'), findsOneWidget);
    expect(find.textContaining('HTTP 429 限流退避'), findsOneWidget);
    expect(find.textContaining('磁盘 2 次'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    final end = calls;
    await tester.pump(const Duration(seconds: 3));
    expect(calls, end);
  });

  testWidgets('诊断面板成功路径：首屏摘要、展开详情、脱敏预览、复制、清空', (tester) async {
    var nowUs = 0;
    final recorder = PlayDiagnosisRecorder(clock: () => nowUs);
    const secret = 'SECRET_QUERY_TOKEN_XYZ?path=/home/user/private';
    final req = recorder.beginRequest(
      kind: PlayKind.vod,
      platform: PlayPlatform.windows,
      kernel: PlayKernel.fvpLibmdk,
      startKind: PlayStartKind.cold,
    );
    final tok = recorder.beginAttempt(req, lineRef: secret)!;
    recorder.markStageStart(req, tok, PlayStage.link);
    nowUs += 800 * 1000;
    recorder.markStageEnd(req, tok, PlayStage.link);
    recorder.markStageStart(req, tok, PlayStage.init);
    nowUs += 1200 * 1000;
    recorder.markStageEnd(req, tok, PlayStage.init);
    recorder.markFirstFrameUnavailable(req, tok);
    recorder.setRelayThroughput(
      req,
      tok,
      ThroughputAvailability.unattributedSharedCounter,
    );
    recorder.setMediaBitrate(req, 6000000);
    recorder.endAttempt(req, tok, AttemptOutcome.success);
    recorder.freezeStartup(req);
    recorder.setPlaybackRates(req, sourceFps: 25, displayRefreshHz: 60);
    recorder.recordWindowsRender(
      req,
      WindowsRenderStats.read(
        {
          'decoder': 'MFT',
          'textureWidth': 1280,
          'textureHeight': 720,
          'elapsedUs': 1000000,
          'renders': 25,
          'noFrame': 0,
          'repeatedPts': 0,
          'superseded': 0,
          'copies': 25,
          'reused': 1,
          'renderUs': 12000,
          'submitUs': 2500,
          'private': secret,
        },
        policy: 'automatic',
        limit: 'hd',
        reuse: true,
      )!,
    );
    recorder.closePlayback(req);

    String? copiedText;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                key: const Key('open-diagnosis'),
                onPressed: () =>
                    showPlayDiagnosisSheet(context, recorder: recorder),
                child: const Text('打开诊断'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open-diagnosis')));
    await tester.pumpAndSettle();

    expect(find.text('本次播放诊断'), findsOneWidget);
    final headline = tester.widget<Text>(
      find.byKey(const Key('play-diagnosis-headline')),
    );
    expect(headline.data, contains('成功起播'));
    expect(find.text('片源 25.00 fps · 屏幕 60.00 Hz'), findsOneWidget);
    expect(find.textContaining('1280×720 · 解码器 MFT'), findsOneWidget);
    expect(find.textContaining('移动镜头可能不均匀'), findsOneWidget);
    expect(find.text('播放中缓冲：未发生'), findsOneWidget);
    final firstFrame = tester.widget<Text>(
      find.byKey(const Key('play-diagnosis-first-frame')),
    );
    expect(firstFrame.data, contains('仅初始化完成'));

    await tester.ensureVisible(find.byKey(const Key('play-diagnosis-expand')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('play-diagnosis-expand')));
    await tester.pumpAndSettle();
    expect(find.textContaining('线路尝试（1 次）'), findsOneWidget);
    expect(find.textContaining('无法归属当前线路'), findsOneWidget);
    expect(find.textContaining('媒体标称'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('play-diagnosis-preview')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('play-diagnosis-preview')));
    await tester.pumpAndSettle();
    final previewText = tester.widget<SelectableText>(
      find.byKey(const Key('play-diagnosis-preview-text')),
    );
    expect(previewText.data, contains('play-diagnosis/v1'));
    expect(previewText.data!.contains(secret), isFalse);
    expect(previewText.data!.contains('SECRET_QUERY_TOKEN'), isFalse);
    expect(previewText.data!.contains('/home/user/private'), isFalse);

    await tester.ensureVisible(find.byKey(const Key('play-diagnosis-copy')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('play-diagnosis-copy')));
    await tester.pumpAndSettle();
    final copied = jsonDecode(copiedText!) as Map<String, dynamic>;
    expect(copied['recorded'], isTrue);
    expect(copied['windowsRender']['decoder'], 'MFT');
    expect(copied['windowsRender']['reused'], 1);
    expect(copiedText!.contains('SECRET_QUERY_TOKEN'), isFalse);
    expect(find.text('已复制脱敏报告'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('play-diagnosis-clear')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('play-diagnosis-clear')));
    await tester.pumpAndSettle();
    expect(find.textContaining('暂无播放记录（无样本）'), findsOneWidget);
  });

  testWidgets('诊断面板失败路径：回答卡在哪一步与可做什么；无痕只给即时提示', (tester) async {
    var nowUs = 0;
    final recorder = PlayDiagnosisRecorder(clock: () => nowUs);
    final req = recorder.beginRequest(
      kind: PlayKind.vod,
      platform: PlayPlatform.windows,
      kernel: PlayKernel.fvpLibmdk,
      startKind: PlayStartKind.cold,
    );
    final tok = recorder.beginAttempt(req, lineRef: 'line-a')!;
    recorder.markStageStart(req, tok, PlayStage.link);
    nowUs += 500 * 1000;
    recorder.markStageEnd(req, tok, PlayStage.link, failed: true);
    recorder.endAttempt(
      req,
      tok,
      AttemptOutcome.failed,
      failure: DiagnoseFailure.authExpired,
    );
    recorder.endRequest(
      req,
      outcome: RequestOutcome.failed,
      failure: DiagnoseFailure.authExpired,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                key: const Key('open-diagnosis'),
                onPressed: () =>
                    showPlayDiagnosisSheet(context, recorder: recorder),
                child: const Text('打开诊断'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open-diagnosis')));
    await tester.pumpAndSettle();
    final headline = tester.widget<Text>(
      find.byKey(const Key('play-diagnosis-headline')),
    );
    expect(headline.data, contains('卡在取链'));
    expect(headline.data, contains('账号登录失效'));
    expect(headline.data, contains('耗时'));
    final advice = tester.widget<Text>(
      find.byKey(const Key('play-diagnosis-advice')),
    );
    expect(advice.data, contains('重新登录'));
    expect(find.textContaining('结果：失败'), findsOneWidget);
    expect(find.textContaining('首帧：未知'), findsOneWidget);

    // 打开无痕会话：只给即时提示，不出现报告与复制内容。
    final eph = recorder.beginRequest(
      kind: PlayKind.vod,
      platform: PlayPlatform.windows,
      kernel: PlayKernel.fvpLibmdk,
      startKind: PlayStartKind.cold,
      ephemeral: true,
    );
    expect(eph, isPositive);
    // 已切到无痕请求：重建面板后只展示即时提示，不出现可复制报告。
    await tester.pumpWidget(
      MaterialApp(
        key: const ValueKey('ephemeral-app'),
        home: Scaffold(
          body: PlayDiagnosisBody(
            key: const ValueKey('ephemeral-body'),
            recorder: recorder,
            memberKey: 'default',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('无痕 / 临时会话只提供即时提示'), findsWidgets);
    expect(find.byKey(const Key('play-diagnosis-preview-text')), findsNothing);
    await tester.ensureVisible(find.text('复制脱敏报告').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制脱敏报告').last);
    await tester.pumpAndSettle();
    expect(find.text('无痕会话不生成可复制报告'), findsWidgets);
  });

  testWidgets('近期线路质量弹窗：本次运行范围、样本量、成功率与清空', (tester) async {
    var nowUs = 0;
    final recorder = PlayDiagnosisRecorder(clock: () => nowUs);
    void record({required bool ok, String member = 'default'}) {
      final req = recorder.beginRequest(
        kind: PlayKind.vod,
        platform: PlayPlatform.windows,
        kernel: PlayKernel.fvpLibmdk,
        startKind: PlayStartKind.cold,
        memberKey: member,
      );
      final tok = recorder.beginAttempt(req, lineRef: 'x')!;
      nowUs += 300 * 1000;
      recorder.endAttempt(
        req,
        tok,
        ok ? AttemptOutcome.success : AttemptOutcome.failed,
        failure: ok ? DiagnoseFailure.none : DiagnoseFailure.linkTimeout,
      );
      recorder.endRequest(
        req,
        outcome: ok ? RequestOutcome.success : RequestOutcome.failed,
        failure: ok ? DiagnoseFailure.none : DiagnoseFailure.linkTimeout,
      );
    }

    record(ok: true);
    record(ok: false);
    record(ok: true, member: 'other-member');

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                key: const Key('open-recent'),
                onPressed: () =>
                    showRecentLineStatsDialog(context, recorder: recorder),
                child: const Text('近期线路质量'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open-recent')));
    await tester.pumpAndSettle();
    final scope = tester.widget<Text>(
      find.byKey(const Key('recent-stats-scope')),
    );
    expect(scope.data, contains('当前窗口本次运行'));
    expect(scope.data, contains('不含其它窗口'));
    final samples = tester.widget<Text>(
      find.byKey(const Key('recent-stats-samples')),
    );
    expect(samples.data, contains('2 / 上限 50'));
    final rate = tester.widget<Text>(
      find.byKey(const Key('recent-stats-rate')),
    );
    expect(rate.data, contains('50.0%'));
    expect(find.textContaining('按平台：'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('recent-stats-clear')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('recent-stats-clear')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('recent-stats-empty')), findsOneWidget);
    expect(recorder.recentStats(memberKey: 'other-member').sampleCount, 1);
  });

  testWidgets('TV/沉浸遥控器：方向键移动、OK 展开预览、返回关闭并回到入口焦点', (tester) async {
    var nowUs = 0;
    final recorder = PlayDiagnosisRecorder(clock: () => nowUs);
    final req = recorder.beginRequest(
      kind: PlayKind.vod,
      platform: PlayPlatform.windows,
      kernel: PlayKernel.fvpLibmdk,
      startKind: PlayStartKind.cold,
    );
    final tok = recorder.beginAttempt(req, lineRef: 'line-a')!;
    nowUs += 300 * 1000;
    recorder.endAttempt(req, tok, AttemptOutcome.success);
    recorder.endRequest(req, outcome: RequestOutcome.success);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                key: const Key('tv-open-diagnosis'),
                autofocus: true,
                onPressed: () =>
                    showPlayDiagnosisSheet(context, recorder: recorder),
                child: const Text('打开诊断'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // OK 打开面板（首项“展开详情”autofocus）。
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('本次播放诊断'), findsOneWidget);

    // 方向键右移到“脱敏预览”，OK 激活。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(
      find.byKey(const Key('play-diagnosis-preview-text')),
      findsOneWidget,
    );

    // 返回键关闭面板；入口按钮仍可再次获得焦点/打开。
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('本次播放诊断'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('本次播放诊断'), findsOneWidget);
  });
}
