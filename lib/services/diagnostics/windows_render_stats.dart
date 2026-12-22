/// 累计值以当前纹理为单位。MDK 的渲染、Flutter 取纹理与显示器呈现是三个不同事件。
class WindowsRenderStats {
  WindowsRenderStats._(
    this.decoder,
    this.counters,
    this.policy,
    this.limit,
    this.reuse,
    this.renderFps,
  );

  final String decoder;
  final Map<String, int> counters;
  final String policy;
  final String limit;
  final bool reuse;
  final double? renderFps;
  int operator [](String key) => counters[key]!;

  static WindowsRenderStats? read(
    Map<Object?, Object?>? raw, {
    required String policy,
    required String limit,
    required bool reuse,
    WindowsRenderStats? previous,
  }) {
    if (raw == null) return null;
    final numbers = <String, int>{};
    for (final key in const [
      'textureWidth',
      'textureHeight',
      'elapsedUs',
      'renders',
      'noFrame',
      'repeatedPts',
      'superseded',
      'copies',
      'reused',
      'renderUs',
      'submitUs',
    ]) {
      final v = raw[key];
      if (v is! int || v < 0) return null;
      numbers[key] = v;
    }
    // 旧版 Windows 插件没有这两个计数。短间隔重叠也可能被补交。
    for (final key in const ['fastOverlaps', 'recovered']) {
      final v = raw[key];
      if (v is int && v >= 0) numbers[key] = v;
    }
    const allowed = {
      'MFT',
      'D3D11',
      'DXVA',
      'CUDA',
      'FFmpeg',
      'dav1d',
      'hap',
      'NVDEC',
      'D3D12',
      'other',
    };
    final name = raw['decoder'];
    double? rate;
    if (previous != null) {
      final elapsed = numbers['elapsedUs']! - previous['elapsedUs'];
      final count = numbers['renders']! - previous['renders'];
      if (elapsed >= 1000000 && count >= 0) rate = count * 1000000 / elapsed;
    }
    return WindowsRenderStats._(
      name is String && allowed.contains(name) ? name : 'unknown',
      Map.unmodifiable(numbers),
      policy,
      limit,
      reuse,
      rate,
    );
  }

  Map<String, Object> toJson() => {
    'api': 'D3D11',
    'decoder': decoder,
    'preference': policy,
    'limit': limit,
    'reuseEnabled': reuse,
    ...counters,
    if (renderFps != null)
      'renderFps': double.parse(renderFps!.toStringAsFixed(2)),
  };
}
