import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/update/update_download_io.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.kniephos.kniephos/update_install');

  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('安卓下载完成后调用原生安装器', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return 'opened';
        });

    expect(UpdateDownloader.openDownloadedLabel, '安装更新');
    await UpdateDownloader.openDownloaded(
      '/downloads/MisaTV-android-arm64.apk',
    );

    expect(calls, hasLength(1));
    expect(calls.single.method, 'installApk');
    expect(calls.single.arguments, {
      'path': '/downloads/MisaTV-android-arm64.apk',
    });
  });

  test('TV32 和 TV64 从授权页返回后重试同一文件，不再次跳转授权', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return call.arguments['afterPermission'] == true
              ? 'opened'
              : 'permission_required';
        });
    for (final name in ['TV32-armeabi-v7a', 'TV-arm64']) {
      final path = '/cache/updates/MisaTV-$name.apk';
      await expectLater(
        UpdateDownloader.openDownloaded(path),
        throwsA(isA<UpdateInstallPermissionRequired>()),
      );
      await UpdateDownloader.openDownloaded(path, afterPermission: true);
      expect(calls.last.arguments, {'path': path, 'afterPermission': true});
    }
    expect(calls, hasLength(4));
  });

  test('拒绝把非 APK 文件交给安装器', () async {
    var called = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async {
          called = true;
          return 'opened';
        });

    await expectLater(
      UpdateDownloader.openDownloaded('/downloads/MisaTV-windows-x64.zip'),
      throwsStateError,
    );
    expect(called, isFalse);
  });

  test('未知来源权限不足时返回明确提示', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => 'permission_required');

    await expectLater(
      UpdateDownloader.openDownloaded('/downloads/MisaTV-TV-arm64.apk'),
      throwsA(isA<UpdateInstallPermissionRequired>()),
    );
  });
}
