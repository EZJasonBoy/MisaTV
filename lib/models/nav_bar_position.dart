import 'package:flutter/foundation.dart';

/// 常规桌面布局的导航位置。移动端始终使用底栏，但保留备份中的桌面偏好。
enum NavBarPosition {
  bottom('底部'),
  left('左侧'),
  right('右侧');

  const NavBarPosition(this.label);
  final String label;

  static bool get configurable =>
      !kIsWeb &&
      const {
        TargetPlatform.windows,
        TargetPlatform.macOS,
        TargetPlatform.linux,
      }.contains(defaultTargetPlatform);

  static NavBarPosition parse(Object? value) => switch (value) {
    'left' => left,
    'right' => right,
    _ => bottom,
  };

  NavBarPosition get effective => configurable ? this : bottom;
}
