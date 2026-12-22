import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/core/app_variant.dart';
import 'package:kniephos/services/backup_data.dart';
import 'package:kniephos/services/tv_backup_store.dart';
import 'package:kniephos/services/tv_file_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const downloads = MethodChannel('com.kniephos.kniephos/tv_backup');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  const backup =
      '{"kind":"kniephos-backup","version":1,"searchHistory":["样片"]}';
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory support;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    support = Directory.systemTemp.createTempSync('tv-backup-test-');
    messenger.setMockMethodCallHandler(paths, (_) async => support.path);
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(paths, null);
    messenger.setMockMethodCallHandler(downloads, null);
    await support.delete(recursive: true);
  });

  test('桌面端沉浸模式保持原来的应用内备份目录', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final saved = await TvBackupStore.save(backup);
    expect(File(saved).parent.path, (await tvExportDirectory()).path);
    final choices = await TvBackupStore.choices();
    expect(await choices.single.read(), backup);
  });

  if (!kMisaTv) {
    test('普通 Android 沉浸模式没有切换到 TV 公共目录', () async {
      expect(TvBackupStore.usesDownloads, isFalse);
      final saved = await TvBackupStore.save(backup);
      expect(await File(saved).readAsString(), backup);
    });
    return;
  }

  test('TV 直接保存到下载目录，同名时显示系统实际文件名，能读回新旧备份', () async {
    final files = <String, String>{};
    messenger.setMockMethodCallHandler(downloads, (call) async {
      switch (call.method) {
        case 'save':
          final name = call.arguments['name'] as String;
          expect(name, matches(RegExp(r'^misatv-backup-\d{8}-\d{6}\.json$')));
          final renamed = name.replaceFirst('.json', ' (1).json');
          files[renamed] = call.arguments['text'] as String;
          return 'Download/MisaTV/$renamed';
        case 'list':
          return files.keys.toList();
        case 'read':
          return files[call.arguments['name']];
        default:
          fail('未知操作 ${call.method}');
      }
    });
    final saved = await TvBackupStore.save(backup);
    expect(saved, 'Download/MisaTV/${files.keys.single}');
    expect(files.values.single, backup);
    expect(support.listSync(), isEmpty);
    await exportTextFile('misatv-backup-20261221-1945.json', '旧备份');
    final choices = await TvBackupStore.choices();
    expect(choices.first.label, contains(files.keys.single));
    expect(BackupData.parse((await choices.first.read())!)['searchHistory'], [
      '样片',
    ]);
    expect(await choices[1].read(), '旧备份');
    expect(choices.last.label, contains('系统文件管理器'));
  });

  test('公共存储拒绝授权时不回退私有保存，仍能恢复应用内备份', () async {
    messenger.setMockMethodCallHandler(downloads, (_) async {
      throw PlatformException(code: 'DENIED', message: '请先授权');
    });
    await expectLater(
      TvBackupStore.save(backup),
      throwsA(isA<PlatformException>()),
    );
    expect(support.listSync(), isEmpty);
    await exportTextFile('misatv-backup-20261221-1945.json', backup);
    expect(await (await TvBackupStore.choices()).first.read(), backup);
  });
}
