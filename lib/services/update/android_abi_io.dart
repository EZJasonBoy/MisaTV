import 'dart:ffi' show Abi;

// 按应用进程选择更新包，兼容使用 32 位系统的 64 位电视芯片。
bool get isAndroidArm32 => Abi.current() == Abi.androidArm;
