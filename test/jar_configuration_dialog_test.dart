import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/jar_spider/jar_spider.dart';
import 'package:kniephos/services/jar_spider/spider_host.dart';

import 'package:kniephos/models/spider_dialog.dart';
import 'package:kniephos/ui/widgets/spider_dialog_view.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('configuration dialog survives a blank action result', () async {
    const script = r'''
[Console]::WriteLine('{"ev":"dialog","id":"qr","title":"Scan"}')
[Console]::WriteLine('')
Start-Sleep -Seconds 1
[Console]::WriteLine('{"ev":"dialogTextChanged","nodes":["status"],"text":"Signed in"}')
[Console]::WriteLine('{"ev":"dialogDismissed","id":"qr"}')
Start-Sleep -Seconds 3
''';
    final encoded = base64Encode([
      for (final code in script.codeUnits) ...[code, 0],
    ]);
    final host = await JarSpiderHost.start(
      java: 'powershell.exe',
      argv: ['-NoProfile', '-NonInteractive', '-EncodedCommand', encoded],
      timeout: const Duration(seconds: 10),
      allowEmptyResult: true,
    );
    addTearDown(host.close);
    final result = await host.firstResult(const Duration(seconds: 10));
    expect(result, isEmpty);

    final session = JarDialogSession(host, result)..start();
    addTearDown(session.close);
    final dialog = await session.dialogs.first.timeout(
      const Duration(seconds: 5),
      onTimeout: () => throw StateError('No dialog event: '),
    );
    expect(dialog.event.title, 'Scan');
    await dialog.dismissed.timeout(
      const Duration(seconds: 5),
      onTimeout: () => throw StateError('No dismissal: '),
    );
    expect(session.nodeTexts.value['status'], 'Signed in');
    expect(host.alive, isTrue);
  }, skip: !Platform.isWindows);

  test('QR dismissal reloads LoginShow without a text notification', () async {
    Future<JarDialogSession> openList({required bool refreshed}) async {
      final row = jsonEncode({
        'ev': 'dialog',
        'id': 'settings',
        'tree': {
          'type': 'Button',
          'id': refreshed ? 'new' : 'old',
          'text': refreshed ? 'Signed in' : 'Signed out',
        },
      });
      final script = [
        "[Console]::WriteLine('$row')",
        "[Console]::WriteLine('')",
        if (!refreshed) ...[
          r"""[Console]::WriteLine('{"ev":"dialog","id":"qr","image":"png"}')""",
          r"""[Console]::WriteLine('{"ev":"dialogDismissed","id":"qr"}')""",
          r"""[Console]::WriteLine('{"ev":"dialog","id":"success","title":"Done"}')""",
          r"""[Console]::WriteLine('{"ev":"dialogDismissed","id":"success"}')""",
        ],
        '[void][Console]::ReadLine()',
      ].join('\n');
      final encoded = base64Encode([
        for (final code in script.codeUnits) ...[code, 0],
      ]);
      final host = await JarSpiderHost.start(
        java: 'powershell.exe',
        argv: ['-NoProfile', '-NonInteractive', '-EncodedCommand', encoded],
        timeout: const Duration(seconds: 10),
        allowEmptyResult: true,
      );
      addTearDown(host.close);
      final result = await host.firstResult(const Duration(seconds: 10));
      return JarDialogSession(
        host,
        result,
        reloadLoginList: refreshed ? null : () => openList(refreshed: true),
      )..start();
    }

    final session = await openList(refreshed: false);
    addTearDown(session.close);
    final updated = Completer<void>();
    session.nodeTexts.addListener(() => updated.complete());
    await updated.future.timeout(const Duration(seconds: 10));
    expect(session.nodeTexts.value, {'old': 'Signed in'});
  }, skip: !Platform.isWindows);

  test('cancel also closes dialogs on a dismiss-only host', () async {
    const script = r'''
[Console]::WriteLine('{"ev":"dialog","id":"settings"}')
[Console]::WriteLine('')
while (($line = [Console]::ReadLine()) -ne 'quit') {
  if (($line | ConvertFrom-Json).cmd -eq 'dismiss') {
    [Console]::WriteLine('{"ev":"dialogDismissed","id":"settings"}')
  }
}
''';
    final host = await JarSpiderHost.start(
      java: 'powershell.exe',
      argv: [
        '-NoProfile',
        '-NonInteractive',
        '-EncodedCommand',
        base64Encode([
          for (final code in script.codeUnits) ...[code, 0],
        ]),
      ],
      timeout: const Duration(seconds: 10),
      allowEmptyResult: true,
    );
    addTearDown(host.close);
    final result = await host.firstResult(const Duration(seconds: 10));
    final session = JarDialogSession(host, result)..start();
    addTearDown(session.close);
    final dialog = await session.dialogs.first;
    await dialog.host.cancel(dialog.event.id);
    await dialog.dismissed.timeout(const Duration(seconds: 3));
  }, skip: !Platform.isWindows);

  testWidgets('child scan can close while its settings dialog stays open', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Builder(
          builder: (value) {
            context = value;
            return const SizedBox();
          },
        ),
      ),
    );
    final nodeTexts = ValueNotifier<Map<String, String>>(const {});
    addTearDown(nodeTexts.dispose);
    final settingsClosed = Completer<void>();
    final scanClosed = Completer<void>();
    final host = _DialogHost();
    final settings = showSpiderDialog(
      context,
      const SpiderDialogEvent(
        id: 'settings',
        title: 'Settings',
        tree: SpiderDialogNode(
          id: 'status',
          type: 'TextView',
          text: 'Signed out',
          color: 0xFF000000,
        ),
      ),
      host,
      settingsClosed.future,
      nodeTexts: nodeTexts,
    );
    await tester.pumpAndSettle();

    final heading = tester.widget<Text>(find.text('Signed out'));
    final headingContext = tester.element(find.text('Signed out'));
    expect(
      heading.style?.color,
      Theme.of(headingContext).colorScheme.onSurface,
    );

    final scan = showSpiderDialog(
      context,
      const SpiderDialogEvent(id: 'scan', title: 'Scan'),
      host,
      scanClosed.future,
    );
    await tester.pumpAndSettle();
    expect(find.text('Scan'), findsOneWidget);

    nodeTexts.value = const {'status': 'Signed in'};
    scanClosed.complete();
    await tester.pumpAndSettle();
    expect(await scan, isTrue);
    expect(find.text('Scan'), findsNothing);
    expect(find.text('Settings'), findsOneWidget);
    expect(find.text('Signed out'), findsNothing);
    expect(find.text('Signed in'), findsOneWidget);

    settingsClosed.complete();
    await tester.pumpAndSettle();
    expect(await settings, isTrue);
    expect(find.text('Settings'), findsNothing);
  });
}

class _DialogHost implements SpiderDialogHost {
  @override
  Future<void> button(int which) async {}

  @override
  Future<void> cancel(String dialogId) async {}

  @override
  Future<void> check(String nodeId, bool checked) async {}

  @override
  Future<void> click(String nodeId) async {}

  @override
  Future<void> dismiss(String dialogId) async {}

  @override
  Future<void> input(String nodeId, String text) async {}
}
