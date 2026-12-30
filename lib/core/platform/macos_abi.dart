import 'dart:ffi' show Abi;

// 按应用进程架构选择随包组件和更新包，兼容 Rosetta 下的 Intel 进程。
bool get isIntelMac => Abi.current() == Abi.macosX64;
