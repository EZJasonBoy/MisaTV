import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/app.dart';
import 'package:kniephos/core/app_variant.dart';
import 'package:kniephos/models/user_data.dart';
import 'package:kniephos/services/tv_assist_host/tv_assist_session_host.dart';
import 'package:kniephos/ui/immersive/immersive_search_page.dart';
import 'package:kniephos/ui/immersive/immersive_settings_page.dart';
import 'package:kniephos/ui/immersive/immersive_shell.dart';
import 'package:kniephos/ui/immersive/tv_assist_page.dart';
import 'package:material_ui/material_ui.dart';

import 'support.dart';

void main() {
  testWidgets(
    '配对手机通过 HTTP 选择分区，左键沿行返回，返回键直达当前分区',
    (tester) async {
      final app = await buildTestApp();
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previous);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 720);
      addTearDown(tester.view.reset);
      final port = await freeLoopbackPort(tester);
      app.history = [
        HistoryItem(
          key: 'site|1',
          sourceKey: testSite.key,
          vodId: '1',
          name: '测试续播',
          updatedAt: 1,
          flag: '主线',
          episodeName: '第一集',
          episodeIndex: 0,
          positionMs: 10000,
          durationMs: 60000,
        ),
      ];
      try {
        await tester.pumpWidget(
          AppScope(
            state: app,
            child: MaterialApp(
              navigatorKey: appNavigatorKey,
              home: const ImmersiveShell(),
              builder: (_, child) => Stack(
                fit: StackFit.expand,
                children: [child!, const TvAssistControlBanner()],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        appNavigatorKey.currentState!.push<void>(
          MaterialPageRoute(
            builder: (_) => TvAssistHostPage(
              bindAddress: InternetAddress.loopbackIPv4,
              port: port,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await pumpUntil(
          tester,
          () => find
              .byKey(const Key('tv-assist-short-code'))
              .evaluate()
              .isNotEmpty,
        );
        final token = await pairPhone(
          tester,
          port: port,
          shortCode: readShortCode(tester),
        );
        var seq = 0;
        Future<void> press(String key) async {
          final direction = const ['left', 'right', 'up', 'down'].contains(key);
          final response = await assistAction(
            tester,
            port: port,
            token: token,
            requestId: 'rail-${++seq}',
            action: direction ? 'direction' : key,
            params: direction ? {'direction': key} : const {},
          );
          expect(
            response['ok'],
            isTrue,
            reason: '$seq $key ${response['message']}',
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
        }

        await press('back');
        await pumpUntil(
          tester,
          () => find.byType(TvAssistHostPage).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        expect(primaryFocus?.debugLabel, 'immersive-tab-0');
        await press('right');
        expect(primaryFocus?.debugLabel, 'immersive-home-play');
        await press('right');
        expect(primaryFocus?.debugLabel, 'immersive-home-details');
        await press('left');
        expect(primaryFocus?.debugLabel, 'immersive-home-play');
        await press('left');
        expect(primaryFocus?.debugLabel, 'immersive-tab-0');

        await press('down');
        await press('confirm');
        await press('right');
        expect(
          primaryFocus?.context
              ?.findAncestorWidgetOfExactType<ImmersiveSearchPage>(),
          isNotNull,
        );
        await press('back');
        expect(primaryFocus?.debugLabel, 'immersive-tab-1');

        for (var i = 2; i <= 5; i++) {
          await press('down');
          expect(primaryFocus?.debugLabel, 'immersive-tab-$i');
        }
        await press('confirm');
        expect(find.byType(ImmersiveSettingsPage), findsOneWidget);
        await press('right');
        expect(
          primaryFocus?.context
              ?.findAncestorWidgetOfExactType<ImmersiveSettingsPage>(),
          isNotNull,
        );
        await press('left');
        expect(primaryFocus?.debugLabel, 'immersive-tab-5');
        await press('right');
        await press('down');
        expect(
          primaryFocus?.context
              ?.findAncestorWidgetOfExactType<ImmersiveSettingsPage>(),
          isNotNull,
        );
        await press('back');
        expect(primaryFocus?.debugLabel, 'immersive-tab-5');
        expect(find.byType(ImmersiveSettingsPage), findsOneWidget);
        expect(TvAssistSessionHost.instance.isConnected, isTrue);
      } finally {
        await shutdownHost(tester, app: app);
        // 回环连接可能在最后一次 pump 后才进入 HTTP 空闲期，推进测试时钟释放它。
        await tester.pump(const Duration(seconds: 16));
      }
    },
    variant: TargetPlatformVariant.only(
      kMisaTv ? TargetPlatform.android : TargetPlatform.windows,
    ),
  );
}
