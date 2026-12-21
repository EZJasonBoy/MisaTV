import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// 只查询 Windows 的 IPv4 路由表，不发送网络请求。VPN、移动网络和
/// 查不到路由时不视作 Wi-Fi。NET_LUID 的高 16 位是接口类型。
String prefetchNetworkType() {
  if (!Platform.isWindows) return 'unknown';
  try {
    final api = DynamicLibrary.open('iphlpapi.dll');
    final route = api
        .lookupFunction<
          Uint32 Function(Uint32, Pointer<Uint32>),
          int Function(int, Pointer<Uint32>)
        >('GetBestInterface');
    final luidFor = api
        .lookupFunction<
          Uint32 Function(Uint32, Pointer<Uint64>),
          int Function(int, Pointer<Uint64>)
        >('ConvertInterfaceIndexToLuid');
    return using((arena) {
      final index = arena<Uint32>();
      final luid = arena<Uint64>();
      if (route(0x01010101, index) != 0 || luidFor(index.value, luid) != 0) {
        return 'unknown';
      }
      return switch (luid.value >>> 48) {
        71 => 'wifi',
        6 => 'ethernet',
        _ => 'unknown',
      };
    });
  } catch (_) {
    return 'unknown';
  }
}
