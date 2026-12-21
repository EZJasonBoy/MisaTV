import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/diagnostics/play_diagnosis.dart';
import 'package:kniephos/services/diagnostics/play_performance.dart';

void main() {
  late PlayPerformance perf;
  setUp(() => perf = PlayPerformance());
  void tick(int ms, {int? position, bool buffering = false}) =>
      perf.update(ms, positionMs: position ?? ms, buffering: buffering);

  test('正常进度按 30 秒汇总，按显示器预算分别判断 Flutter 构建和光栅耗时', () {
    for (var ms = 0; ms <= 30000; ms += 100) {
      tick(ms);
      if (ms != 30000) expect(perf.take(ms), isNull);
    }
    perf.frame(buildUs: 10000, rasterUs: 17000, refreshHz: 60);
    perf.frame(buildUs: 10000, rasterUs: 8000, refreshHz: 120);
    perf.frame(buildUs: 20000, rasterUs: 20000, refreshHz: 0);
    final sample = perf.take(30000)!;
    expect(sample.notable, isFalse);
    final metrics = sample.toJson();
    expect(metrics['playerCallbacks'], 301);
    expect(metrics['maxCallbackGapMs'], 100);
    expect(metrics['flutterFrames'], 2);
    expect(metrics['flutterSlowBuilds'], 1);
    expect(metrics['flutterSlowRasters'], 1);
    expect(metrics['maxRasterUs'], 17000);
    expect(metrics, isNot(contains('droppedFrames')));
  });

  test('回调持续但进度不动，与回调中断、缓冲分别统计', () {
    for (var ms = 0; ms <= 900; ms += 100) {
      tick(ms, position: 0);
    }
    final stalled = perf.take(900)!.toJson();
    expect(stalled['maxUnchangedPositionMs'], 900);
    expect(stalled['maxCallbackGapMs'], 100);
    tick(2000, position: 0);
    tick(2100, buffering: true);
    tick(3800);
    final recovered = perf.take(3800, force: true)!.toJson();
    expect(recovered['maxCallbackGapMs'], 1100);
    expect(recovered['maxBufferingMs'], 1700);
    expect(recovered['maxUnchangedPositionMs'], 0);
  });

  test('回调完全消失仍可发现，连续异常不刷屏', () {
    tick(0);
    expect(perf.take(1000)!.toJson()['maxCallbackGapMs'], 1000);
    expect(perf.take(2000), isNull);
    expect(perf.take(10999), isNull);
    expect(perf.take(11000)!.toJson()['maxCallbackGapMs'], 11000);
  });

  test('暂停、窗口隐藏、拖动后的等待不计入异常', () {
    tick(0);
    perf.interrupt();
    perf.frame(buildUs: 90000, rasterUs: 30000, refreshHz: 60);
    tick(5000);
    perf.interrupt(ignoreUntilMs: 6100);
    tick(5400, buffering: true);
    tick(6100);
    final sample = perf.take(6100, force: true)!;
    expect(sample.notable, isFalse);
    expect(sample.toJson()['maxCallbackGapMs'], 0);
    expect(sample.toJson()['maxBufferingMs'], 0);
    expect(sample.toJson()['flutterFrames'], 0);
  });

  test('诊断保留最近异常，窗口不跨请求、无痕或关闭后不接收数据', () {
    final r = PlayDiagnosisRecorder();
    int open({bool ephemeral = false}) {
      final id = r.beginRequest(
        kind: PlayKind.vod,
        platform: PlayPlatform.windows,
        kernel: PlayKernel.fvpLibmdk,
        startKind: PlayStartKind.cold,
        ephemeral: ephemeral,
      );
      final token = r.beginAttempt(id)!;
      r.endAttempt(id, token, AttemptOutcome.success);
      r.freezeStartup(id);
      return id;
    }

    final id = open();
    tick(0);
    perf.frame(buildUs: 51000, rasterUs: 1000, refreshHz: 60);
    final alert = perf.take(100)!;
    tick(100);
    final normal = perf.take(200, force: true)!;
    r.recordPerformance(id, alert);
    r.recordPerformance(id, normal);
    expect(r.report(id)!.toJson()['performanceWindow'], alert.toJson());
    expect(r.buildPreview(r.report(id)!), contains('maxBuildUs'));
    final next = open();
    r.recordPerformance(id, normal);
    expect(r.report(next)!.performance, isNull);
    r.closePlayback(next);
    r.recordPerformance(next, alert);
    expect(r.report(next)!.performance, isNull);
    final private = open(ephemeral: true);
    r.recordPerformance(private, alert);
    expect(r.report(private)!.performance, isNull);
    expect(
      r.buildPreview(r.report(private)!),
      isNot(contains('performanceWindow')),
    );
  });
}
