import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kniephos/models/tv_assist_contract.dart';
import 'package:kniephos/services/danmaku/danmaku.dart';
import 'package:kniephos/services/tv_assist/tv_assist_danmaku.dart';
import 'package:kniephos/services/tv_assist/tv_assist_types.dart';

import 'test_support.dart';

void main() {
  for (final mode in ['成功', '切集', '断开', '换机', '超时', '权限关闭']) {
    test('手机协助弹幕 $mode：真实本机 HTTP，慢请求不阻塞按键，旧操作不生效', () async {
      var allowed = true;
      final host = await startAssist(
        allowsActionProvider: (action) =>
            action != TvAssistAction.danmaku || allowed,
        limits: TvAssistLimits(
          maxDanmakuTimeout: Duration(milliseconds: mode == '超时' ? 250 : 5000),
        ),
      );
      final phone = PhoneClient(host.port);
      addServiceTearDown(host, [phone]);
      final session = await pairAndApprove(host, phone);
      final settings = DanmakuSettings.defaults().copyWith(
        endpoints: const [
          DanmakuEndpoint(name: '弹幕甲', url: 'https://dm.test/private-path'),
        ],
      );
      final started = Completer<void>();
      final release = Completer<void>();
      final service = DanmakuService(
        settingsJson: () => {'danmaku': settings.toJsonString()},
        client: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/comment/42')) {
            started.complete();
            await release.future;
            return http.Response('<i><d p="1,1,25,0">message</d></i>', 200);
          }
          final data = path.endsWith('/search/anime')
              ? {
                  'animes': [
                    {'animeId': 7, 'animeTitle': '测试作品'},
                  ],
                }
              : {
                  'bangumi': {
                    'episodes': [
                      {'episodeId': 42, 'episodeNumber': 3},
                    ],
                  },
                };
          return http.Response(
            jsonEncode(data),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      addTearDown(service.close);
      final picker = TvAssistDanmaku();
      var playing = 1;
      final applied = <int>[];
      final finished = Completer<void>();
      host.setActionHandler((command) async {
        if (command.action == TvAssistAction.pause) {
          return TvAssistActionOutcome.done();
        }
        final episode = playing;
        final outcome = await picker.handle(
          command,
          service: service,
          playback: episode,
          stillPlaying: () => episode == playing,
          apply: (e, items) => applied.add(e.episodeId),
        );
        if (command.requestId == 'apply') finished.complete();
        return outcome;
      });
      Future<ApiResult> send(String id, Map<String, dynamic> params) =>
          phone.action(
            session.token,
            actionBody(
              id,
              'danmaku',
              sessionId: session.sessionId,
              params: params,
            ),
          );
      const query = {'step': 'search', 'query': '测试'};
      expect(
        (await send('bad', {
          ...query,
          'url': 'https://other.test',
        })).map['reason'],
        'invalidParams',
      );
      final titles = await send('titles', query);
      expect(titles.map['payload']['labels'], ['测试作品 · 弹幕甲']);
      expect(titles.body, isNot(contains('private-path')));
      final choose = {
        'step': 'episodes',
        'batch': titles.map['payload']['batch'],
        'index': 0,
      };
      expect(
        (await send('invalid', {...choose, 'index': 99})).map['ok'],
        isFalse,
      );
      final episodes = await send('episodes', choose);
      expect(episodes.map['payload']['labels'], ['第3集']);
      final apply = {
        'step': 'apply',
        'batch': episodes.map['payload']['batch'],
        'index': 0,
      };
      final pending = send('apply', apply);
      await started.future.timeout(const Duration(seconds: 2));
      final pause = await phone.action(
        session.token,
        actionBody('pause', 'pause', sessionId: session.sessionId),
      );
      expect(pause.map['ok'], isTrue);
      expect((await send('busy', query)).map['reason'], 'busy');
      if (mode == '切集') playing++;
      if (mode == '断开') host.notifyContextChanged(reason: 'networkChanged');
      if (mode == '换机') {
        await host.refreshPairing();
        final other = PhoneClient(host.port);
        addTearDown(other.close);
        final next = await pairAndApprove(host, other, requestId: 'pair-2');
        final oldChoice = await other.action(
          next.token,
          actionBody(
            'old-choice',
            'danmaku',
            sessionId: next.sessionId,
            params: apply,
          ),
        );
        expect(oldChoice.map['ok'], isFalse);
      }
      if (mode == '权限关闭') allowed = false;
      if (mode == '超时') await pending;
      release.complete();
      final result = await pending;
      await finished.future.timeout(const Duration(seconds: 2));
      expect(result.map['ok'], mode == '成功');
      expect(applied, mode == '成功' ? [42] : isEmpty);
      if (mode == '成功') {
        expect((await send('apply', apply)).map['ok'], isTrue);
        expect((await send('old', apply)).map['ok'], isFalse);
        expect(applied, [42]);
      }
    });
  }
}
