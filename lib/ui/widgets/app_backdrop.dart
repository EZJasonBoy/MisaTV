import 'package:material_ui/material_ui.dart';

/// 全窗口共享背景，自绘标题栏与页面共用同一层。
///
/// 性能要点：必须用 `CustomPaint(painter: …)` 直接画在内容**之下**（同一个绘制层），
/// 不能做成 `Stack` 里「内容上方/下方的独立图层」，也不要让绘制几何溢出视口 ——
/// Flutter 在 Windows 上遇到这种情况会保留多张整窗尺寸的离屏缓冲，实测常驻提交内存
/// 会多出约 200 MB（多张 ~34 MB 私有大块）。
class AppBackdropPainter extends CustomPainter {
  const AppBackdropPainter({required this.dark});

  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = dark ? const Color(0xFF101216) : const Color(0xFFF5F6F8),
    );
  }

  @override
  bool shouldRepaint(AppBackdropPainter old) => old.dark != dark;
}
