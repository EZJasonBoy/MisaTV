import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/parse/web_media_candidate.dart';

void main() {
  const stream = 'https://cdn.test/play/42?token=abc%2B123&poster=1';
  test('无扩展名时用实际响应或已加载的视频判断', () {
    expect(classifyWebMedia(stream), isNull);
    expect(
      classifyWebMedia(stream, mime: 'application/dash+xml'),
      WebMediaKind.dash,
    );
    const play = PlayResult(url: stream, webMediaKind: WebMediaKind.hls);
    expect(PlayResult.fromJson(play.toJson()).webMediaKind, WebMediaKind.hls);
    for (final type in [
      'application/vnd.apple.mpegurl; charset=UTF-8',
      'Application/X-MPEGURL',
      'audio/mpegurl',
    ]) {
      expect(classifyWebMedia(stream, mime: type), WebMediaKind.hls);
    }
    expect(classifyWebMedia(stream, mime: 'video/mp4'), WebMediaKind.video);
    expect(classifyWebMedia(stream, loadedVideo: true), WebMediaKind.video);
  });

  test('保留带签名和锚点的常规媒体，忽略参数内嵌的文件名', () {
    expect(
      classifyWebMedia('https://cdn.test/a.M3U8?sig=poster#t=3'),
      WebMediaKind.hls,
    );
    for (final ext in ['mp4', 'flv', 'webm', 'mov', 'mkv', 'm4v']) {
      expect(
        classifyWebMedia('https://cdn.test/a.$ext?sig=1'),
        WebMediaKind.video,
      );
    }
    expect(
      classifyWebMedia('https://site.test/jx?url=https://cdn.test/a.m3u8'),
      isNull,
    );
    expect(classifyWebMedia('https://site.test/x.mp4.js'), isNull);
  });

  test('不返回网页占位、广告、错误视频、临时地址或单个分片', () {
    for (final path in [
      'ads/intro.mp4',
      'adposter.mp4',
      'error.mp4',
      'loading.mp4',
      'a.ts',
      'a.m4s',
      'init.mp4',
      'segment-013.mp4',
      '1.m4a',
      'sub.vtt',
    ]) {
      expect(
        classifyWebMedia('https://cdn.test/$path?sign=1', mime: 'video/mp4'),
        isNull,
        reason: path,
      );
    }
    for (final url in [
      'blob:https://site.test/movie.mp4',
      'data:video/mp4;base64,abc',
      'file:///clip.mp4',
      '/relative.mp4',
      'https:///clip.mp4',
    ]) {
      expect(classifyWebMedia(url, loadedVideo: true), isNull, reason: url);
    }
    for (final type in [
      'text/html',
      'application/json',
      'image/png',
      'video/mp2t',
    ]) {
      expect(classifyWebMedia('https://cdn.test/a.m3u8', mime: type), isNull);
    }
  });
}
