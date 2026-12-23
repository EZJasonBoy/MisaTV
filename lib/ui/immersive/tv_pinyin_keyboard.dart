import 'package:material_ui/material_ui.dart';

import 'immersive_remote_scope.dart';
import 'immersive_widgets.dart';
import 'tv_pinyin_data.dart';

/// 只给当前可见的片名建立索引，保留多音字，不枚举整部片名的读音组合。
class TvTitleIndex {
  TvTitleIndex(Iterable<String> titles) {
    final ascii = RegExp(r'[a-z0-9]');
    final characters = <String, List<String>>{};
    for (final title in titles.toSet()) {
      final parts = <List<String>>[];
      for (final c in title.toLowerCase().split('')) {
        if (ascii.hasMatch(c)) {
          parts.add([c]);
        } else if (c.codeUnitAt(0) >= 0x4e00) {
          parts.add(characters.putIfAbsent(c, () => []));
        }
      }
      if (parts.isNotEmpty) _titles[title] = parts;
    }
    for (final entry in tvSyllables.entries) {
      final chars = entry.value;
      for (var i = 0; i < chars.length; i++) {
        characters[chars[i]]?.add(entry.key);
      }
    }
  }

  final _titles = <String, List<List<String>>>{};

  Iterable<String> matches(String query, {String prefix = ''}) sync* {
    final text = query.toLowerCase();
    if (text.isEmpty) return;
    final skip = prefix
        .replaceAll(RegExp(r'[^a-zA-Z0-9\u4e00-\uffff]'), '')
        .length;
    for (final entry in _titles.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      var offsets = <int>{0};
      for (final syllables in entry.value.skip(skip)) {
        final next = <int>{};
        for (final offset in offsets) {
          final rest = text.substring(offset);
          for (final py in syllables) {
            if (py.startsWith(rest)) next.add(text.length);
            if (rest.startsWith(py)) next.add(offset + py.length);
            if (rest.startsWith(py[0])) next.add(offset + 1);
          }
        }
        if (next.contains(text.length)) {
          yield entry.key;
          break;
        }
        if (next.isEmpty) break;
        offsets = next;
      }
    }
  }
}

class TvPinyinKeyboard extends StatefulWidget {
  const TvPinyinKeyboard({super.key, required this.titles, this.initial = ''});
  final Iterable<String> titles;
  final String initial;

  @override
  State<TvPinyinKeyboard> createState() => _TvPinyinKeyboardState();
}

class _TvPinyinKeyboardState extends State<TvPinyinKeyboard> {
  late final _index = TvTitleIndex(widget.titles);
  late String _text = widget.initial;
  String _input = '';
  int _page = 0;
  final _first = FocusNode(debugLabel: 'tv-key-A');
  @override
  void dispose() {
    _first.dispose();
    super.dispose();
  }

  static const _keys = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890';
  static const _count = 7;

  void _edit(VoidCallback change) => setState(() {
    change();
    _page = 0;
  });

  Widget _key(
    String label,
    VoidCallback tap, {
    bool first = false,
    int flex = 1,
  }) => Expanded(
    flex: flex,
    child: Padding(
      padding: const EdgeInsets.all(3),
      child: ImmersiveFocusable(
        autofocus: first,
        focusNode: first ? _first : null,
        onTap: tap,
        builder: (context, active) => Container(
          height: 46,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? Colors.white : const Color(0xff29313e),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 20,
              color: active ? Colors.black : Colors.white,
            ),
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final query = _text + _input;
    final matches = _input.isEmpty
        ? const <String>[]
        : _index.matches(_input, prefix: _text).take(4).toList();
    var prefix = _input.toLowerCase();
    while (prefix.isNotEmpty && !tvSyllables.containsKey(prefix)) {
      prefix = prefix.substring(0, prefix.length - 1);
    }
    final chars = tvSyllables[prefix] ?? '';
    final start = _page * _count;
    final pages = (chars.length / _count).ceil();
    void submit(String value) {
      if (value.trim().isNotEmpty) Navigator.of(context).pop(value.trim());
    }

    return Dialog(
      backgroundColor: const Color(0xff10151f),
      insetPadding: const EdgeInsets.all(10),
      child: ImmersiveRemoteScope(
        onBack: () {
          Navigator.of(context).pop();
          return true;
        },
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: SizedBox(
            width: 734,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    query.isEmpty ? '拼音 / 首字母搜索' : '$_text  $_input',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 26),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    '输入首字母或全拼选片名，也可逐字选汉字。用 V 代替 Ü',
                    style: TextStyle(color: Colors.white70, fontSize: 16),
                  ),
                  SizedBox(
                    height: 52,
                    child: matches.isEmpty
                        ? Center(
                            child: Text(
                              _input.isEmpty
                                  ? '例如 XYJ 或 XIYOUJI'
                                  : '可直接搜索「$query」',
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 16,
                              ),
                            ),
                          )
                        : Row(
                            children: [
                              for (final title in matches)
                                _key(title, () => submit(title)),
                            ],
                          ),
                  ),
                  SizedBox(
                    height: 52,
                    child: Row(
                      children: [
                        if (chars.isNotEmpty) ...[
                          _key(
                            '‹',
                            () => setState(() => _page = (_page - 1) % pages),
                          ),
                          for (var i = start; i < start + _count; i++)
                            if (i < chars.length)
                              _key(
                                chars[i],
                                () => _edit(() {
                                  _text += chars[i];
                                  _input = _input.substring(prefix.length);
                                  _first.requestFocus();
                                }),
                              )
                            else
                              const Spacer(),
                          _key(
                            '›',
                            () => setState(() => _page = (_page + 1) % pages),
                          ),
                        ] else
                          const Expanded(
                            child: Center(
                              child: Text(
                                '输入拼音后在此选字',
                                style: TextStyle(
                                  color: Colors.white54,
                                  fontSize: 16,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  for (var row = 0; row < 4; row++)
                    Row(
                      children: [
                        for (var i = row * 9; i < row * 9 + 9; i++)
                          _key(
                            _keys[i],
                            () => _edit(() => _input += _keys[i]),
                            first: i == 0,
                          ),
                      ],
                    ),
                  Row(
                    children: [
                      _key(
                        '清空',
                        () => _edit(() {
                          _text = '';
                          _input = '';
                        }),
                      ),
                      _key(
                        '退格',
                        () => _edit(() {
                          if (_input.isNotEmpty) {
                            _input = _input.substring(0, _input.length - 1);
                          } else if (_text.isNotEmpty) {
                            _text = _text.characters.skipLast(1).toString();
                          }
                        }),
                      ),
                      _key(
                        '空格',
                        () => _edit(() {
                          _text = '$query ';
                          _input = '';
                        }),
                      ),
                      _key('搜索', () => submit(query), flex: 2),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
