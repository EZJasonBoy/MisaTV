/// 轻量 ESM→CJS 正则级转换器（TVBox JS 蜘蛛脚本常见的模块形态）。
///
/// 设计约束：
/// - 只覆盖蜘蛛脚本常见写法，不追求完整 ESM 语义；
/// - 无法安全处理的语法（`export * from`）抛出 [EsmTransformException]，由上层降级；
/// - 不做完整词法分析，字符串/注释里的 `import` 可能被误改（现实极罕见）。
class EsmTransformException implements Exception {
  EsmTransformException(this.message);
  final String message;

  @override
  String toString() => message;
}

const _idSrc = r'[A-Za-z_$\u0080-\uFFFF][A-Za-z0-9_$\u0080-\uFFFF]*';
const _hasModuleSyntax = r'(^|[\n;])\s*(import|export)\b';

final _reImportDefaultNamed = RegExp(
  'import\\s+($_idSrc)\\s*,\\s*\\{([\\s\\S]*?)\\}\\s*from\\s*[\'"]([^\'"]+)[\'"]\\s*;?',
  unicode: true,
);
final _reImportNs = RegExp(
  'import\\s*\\*\\s*as\\s+($_idSrc)\\s+from\\s*[\'"]([^\'"]+)[\'"]\\s*;?',
  unicode: true,
);
final _reImportNamed = RegExp(
  'import\\s*\\{([\\s\\S]*?)\\}\\s*from\\s*[\'"]([^\'"]+)[\'"]\\s*;?',
  unicode: true,
);
final _reImportDefault = RegExp(
  'import\\s+($_idSrc)\\s+from\\s*[\'"]([^\'"]+)[\'"]\\s*;?',
  unicode: true,
);
final _reExportFunc = RegExp(
  'export\\s+(async\\s+)?function\\s+($_idSrc)',
  unicode: true,
);
final _reExportVar = RegExp(
  'export\\s+(const|let|var)\\s+($_idSrc)',
  unicode: true,
);
final _reExportDefault = RegExp(r'\bexport\s+default\b');
// 只改写语句本身，保留掩膜中被替换为空格的前置注释。
// 类名允许 Unicode 和 $，不能用 ASCII 单词边界截断。
final _reExportClassDecl = RegExp(
  r'(^|[;}])([ \t]*)export\s+(?:(default)\s+)?class\b'
  '(?:\\s+(?!extends\\b)($_idSrc))?',
  multiLine: true,
  unicode: true,
);
final _reExportFrom = RegExp(
  'export\\s*\\{([\\s\\S]*?)\\}\\s*from\\s*[\'"]([^\'"]+)[\'"]\\s*;?',
  unicode: true,
);
final _reExportLocal = RegExp(r'export\s*\{([\s\S]*?)\}\s*;?');
final _reImportSideEffect = RegExp('import\\s*[\'"]([^\'"]+)[\'"]\\s*;?');
final _reSpecifier = RegExp(
  '^($_idSrc)(?:\\s+as\\s+($_idSrc))?\$',
  unicode: true,
);

class _SpecPair {
  const _SpecPair(this.prop, this.name);
  final String prop;
  final String name;
}

List<_SpecPair> _splitSpecifiers(String raw) {
  final out = <_SpecPair>[];
  for (final piece in raw.split(',')) {
    final s = piece.trim();
    if (s.isEmpty) continue;
    final m = _reSpecifier.firstMatch(s);
    if (m != null) out.add(_SpecPair(m.group(1)!, m.group(2) ?? m.group(1)!));
  }
  return out;
}

String _jsonStr(String s) {
  final escaped = s
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll('\n', r'\n');
  return '"$escaped"';
}

/// 把字符串 / 模板串 / 注释里的字符逐个替换为空格（保留换行与总长度），
/// 得到与源码等长、偏移一一对应的“可匹配代码掩膜”。
///
/// 仅用于 [_applyExportClasses] 的行首锚定：避免把字符串或注释中出现的
/// `export class` 文本误当成语句转换。这不是完整 JS 词法分析器——模板串
/// `${...}` 内若再嵌套含反引号的模板属于极端写法，蜘蛛代码中不存在，按整段
/// 模板掩掉处理（不会误伤真实导出）。
String _maskNonCode(String source) {
  final buf = StringBuffer();
  final n = source.length;
  var i = 0;
  while (i < n) {
    final c = source[i];
    final c2 = (i + 1 < n) ? source[i + 1] : '';
    if (c == '/' && c2 == '/') {
      // 行注释：掩到行尾，保留 '\n'。
      buf.write('  ');
      i += 2;
      while (i < n && source[i] != '\n') {
        buf.write(' ');
        i++;
      }
    } else if (c == '/' && c2 == '*') {
      // 块注释：掩到 */，内部换行保留以维持 ^ 行锚点。
      buf.write('  ');
      i += 2;
      while (i < n) {
        if (source[i] == '*' && i + 1 < n && source[i + 1] == '/') {
          buf.write('  ');
          i += 2;
          break;
        }
        buf.write(source[i] == '\n' ? '\n' : ' ');
        i++;
      }
    } else if (c == "'" || c == '"' || c == '`') {
      // 引号字符串 / 模板串：处理反斜杠转义，整段掩掉。
      buf.write(' ');
      i++;
      while (i < n) {
        final ch = source[i];
        if (ch == '\\') {
          buf.write(' ');
          i++;
          if (i < n) {
            buf.write(source[i] == '\n' ? '\n' : ' ');
            i++;
          }
          continue;
        }
        if (ch == c) {
          buf.write(' ');
          i++;
          break;
        }
        buf.write(ch == '\n' ? '\n' : ' ');
        i++;
      }
    } else {
      buf.write(c);
      i++;
    }
  }
  return buf.toString();
}

/// 转换 `export class Name [extends X] {}` 与
/// `export default class Name [extends X] {}`（ADR 003 §5.3）。
///
/// 做法：在 [_maskNonCode] 掩膜上跑行首锚定正则，再按匹配区间自后向前改写
/// 原始源码（掩膜与原文等长，偏移一致）：
/// - 具名（含 default 具名）：去掉 export 前缀保留类声明，末尾追加
///   `module.exports["Name"] = Name;`（default 挂 `["default"]`）；
/// - `export default class { ... }`（匿名）：就地改成
///   `module.exports.default = class { ... }` 类表达式（历史可用形态）。
String _applyExportClasses(String code, List<String> tail) {
  final masked = _maskNonCode(code);
  final matches = _reExportClassDecl.allMatches(masked).toList();
  for (final m in matches.reversed) {
    final start = m.start + m.group(1)!.length + m.group(2)!.length;
    final isDefault = m.group(3) != null;
    final name = m.group(4);
    final String replacement;
    if (name != null) {
      replacement = 'class $name';
      tail.add(
        'module.exports[${_jsonStr(isDefault ? 'default' : name)}] = $name;',
      );
    } else if (isDefault) {
      // 匿名 default class：保留为赋值表达式。
      replacement = 'module.exports.default = class';
    } else {
      // 非法 ESM（非 default 的匿名 class 导出），仅去 export 避免残留关键字。
      replacement = 'class';
    }
    code = code.replaceRange(start, m.end, replacement);
  }
  return code;
}

/// 把 ESM 源码转换为可在
/// `(function(module, exports, require, __filename){ ... })` 里执行的 CJS 代码。
String transformToCjs(String source, String moduleName) {
  try {
    if (!RegExp(_hasModuleSyntax).hasMatch(source) &&
        !source.contains('export default') &&
        !(source.contains('export') &&
            _reExportClassDecl.hasMatch(_maskNonCode(source)))) {
      return source;
    }
    var code = source;
    final tail = <String>[];
    var seq = 0;

    // 1) re-export：export { A, B as C } from 'p'
    code = code.replaceAllMapped(_reExportFrom, (m) {
      final names = m.group(1)!;
      final spec = m.group(2)!;
      final tmp = '_m${seq++}';
      final lines = ['const $tmp = require(${_jsonStr(spec)});'];
      for (final it in _splitSpecifiers(names)) {
        lines.add(
          'module.exports[${_jsonStr(it.name)}] = $tmp[${_jsonStr(it.prop)}];',
        );
      }
      return lines.join('\n');
    });

    // 2) export * from —— 无法安全展开
    if (RegExp(r'export\s*\*\s*from').hasMatch(code)) {
      throw EsmTransformException('不支持的语法 export * from（$moduleName）');
    }

    // 3) import
    code = code.replaceAllMapped(_reImportDefaultNamed, (m) {
      final def = m.group(1)!;
      final names = m.group(2)!;
      final spec = m.group(3)!;
      final tmp = '_m${seq++}';
      final lines = [
        'const $tmp = require(${_jsonStr(spec)});',
        'const $def = $tmp != null && $tmp.default !== undefined ? $tmp.default : $tmp;',
      ];
      for (final it in _splitSpecifiers(names)) {
        lines.add('const ${it.name} = $tmp[${_jsonStr(it.prop)}];');
      }
      return lines.join('\n');
    });
    code = code.replaceAllMapped(
      _reImportNs,
      (m) => 'const ${m.group(1)} = require(${_jsonStr(m.group(2)!)});',
    );
    code = code.replaceAllMapped(_reImportNamed, (m) {
      final names = m.group(1)!;
      final spec = m.group(2)!;
      final tmp = '_m${seq++}';
      final lines = ['const $tmp = require(${_jsonStr(spec)});'];
      for (final it in _splitSpecifiers(names)) {
        lines.add('const ${it.name} = $tmp[${_jsonStr(it.prop)}];');
      }
      return lines.join('\n');
    });
    code = code.replaceAllMapped(_reImportDefault, (m) {
      final def = m.group(1)!;
      final spec = m.group(2)!;
      final tmp = '_m${seq++}';
      return 'const $tmp = require(${_jsonStr(spec)});\n'
          'const $def = $tmp != null && $tmp.default !== undefined ? $tmp.default : $tmp;';
    });
    code = code.replaceAllMapped(
      _reImportSideEffect,
      (m) => 'require(${_jsonStr(m.group(1)!)});',
    );

    // 4) export class Name / export default class Name（ADR 003 §5.3）。
    // 必须先于下面的通用 `export default` 替换，否则具名 default class 会被
    // 转成不向外暴露类名的类表达式。字符串/注释中的同名文本由掩膜保护。
    code = _applyExportClasses(code, tail);

    // 5) export default（函数/对象/匿名 class 等剩余形态）
    if (code.contains('default')) {
      for (final m
          in _reExportDefault
              .allMatches(_maskNonCode(code))
              .toList()
              .reversed) {
        code = code.replaceRange(m.start, m.end, 'module.exports.default =');
      }
    }

    // 6) export function / export async function
    code = code.replaceAllMapped(_reExportFunc, (m) {
      final aw = m.group(1) ?? '';
      final name = m.group(2)!;
      tail.add('module.exports[${_jsonStr(name)}] = $name;');
      return '${aw}function $name';
    });

    // 7) export const|let|var
    code = code.replaceAllMapped(_reExportVar, (m) {
      final kw = m.group(1)!;
      final name = m.group(2)!;
      tail.add('module.exports[${_jsonStr(name)}] = $name;');
      return '$kw $name';
    });

    // 8) export { A, B as C }（本地导出）
    code = code.replaceAllMapped(_reExportLocal, (m) {
      for (final it in _splitSpecifiers(m.group(1)!)) {
        tail.add('module.exports[${_jsonStr(it.name)}] = ${it.prop};');
      }
      return '';
    });

    return tail.isEmpty ? code : '$code\n${tail.join('\n')}';
  } on EsmTransformException {
    rethrow;
  } catch (e) {
    throw EsmTransformException('ESM→CJS 转换失败（$moduleName）: $e');
  }
}
