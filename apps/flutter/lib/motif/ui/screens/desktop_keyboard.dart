import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

class DesktopKeyboard extends StatefulWidget {
  const DesktopKeyboard({
    super.key,
    required this.send,
    required this.enhanced,
    this.chords = false,
    this.onClose,
    this.desktopChild,
  });
  final void Function(String, Map<String, Object?>) send;
  final bool enhanced;
  final bool chords;
  final VoidCallback? onClose;
  final Widget? desktopChild;
  @override
  State<DesktopKeyboard> createState() => DesktopKeyboardState();
}

class DesktopKeyboardState extends State<DesktopKeyboard> {
  // The sentinel lets iOS report Backspace even after a committed edit.
  static const _placeholder = '\u200b';
  static const _empty = TextEditingValue(
    text: _placeholder,
    selection: TextSelection.collapsed(offset: 1),
  );
  final _controller = TextEditingController.fromValue(_empty);
  final _focus = FocusNode();
  final _input = GlobalKey<EditableTextState>();
  bool _computer = false, _composing = false;
  bool _sticky = false;
  int _modifiers = 0;
  int _page = 0;
  final _pages = PageController(keepPage: false);
  static const _blue = Color(0xff8abaff);
  static const _panel = Color(0xff25262d);
  static const _keys = {
    'esc': 'Esc',
    'tab': 'Tab',
    'left': '←',
    'up': '↑',
    'down': '↓',
    'right': '→',
    'copy': '⌘ C',
    'paste': '⌘ V',
    'undo': '⌘ Z',
    'selectall': '⌘ A',
    'cut': '⌘ X',
    'find': '⌘ F',
    'save': '⌘ S',
    'switch': '⌘ Tab',
  };

  @override
  void initState() {
    super.initState();
    _controller.addListener(_changed);
    if (widget.desktopChild != null) _focus.onKeyEvent = _hardwareKey;
  }

  KeyEventResult _hardwareKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent || _composing) return KeyEventResult.ignored;
    final kb = HardwareKeyboard.instance;
    final modifiers =
        (kb.isMetaPressed ? 1 : 0) |
        (kb.isShiftPressed ? 2 : 0) |
        (kb.isAltPressed ? 4 : 0) |
        (kb.isControlPressed ? 8 : 0);
    final logical = event.logicalKey;
    final special = {
      LogicalKeyboardKey.escape: 'esc',
      LogicalKeyboardKey.tab: 'tab',
      LogicalKeyboardKey.arrowLeft: 'left',
      LogicalKeyboardKey.arrowRight: 'right',
      LogicalKeyboardKey.arrowUp: 'up',
      LogicalKeyboardKey.arrowDown: 'down',
      LogicalKeyboardKey.enter: 'enter',
      LogicalKeyboardKey.numpadEnter: 'enter',
      LogicalKeyboardKey.backspace: 'backspace',
      LogicalKeyboardKey.delete: 'delete',
      LogicalKeyboardKey.home: 'home',
      LogicalKeyboardKey.end: 'end',
      LogicalKeyboardKey.pageUp: 'pageup',
      LogicalKeyboardKey.pageDown: 'pagedown',
    }[logical];
    // Let the local input method handle printable keys and marked text.
    if (special == null && (modifiers & ~2) == 0) return KeyEventResult.ignored;
    final key =
        special ??
        (logical == LogicalKeyboardKey.space
            ? 'space'
            : logical.keyLabel.toLowerCase());
    if (special == null &&
        key != 'space' &&
        !RegExp(r'^[a-z0-9]$').hasMatch(key)) {
      return KeyEventResult.ignored;
    }
    if (modifiers == 0 && (key == 'enter' || key == 'backspace')) {
      widget.send(key, {});
    } else if (widget.chords ||
        (widget.enhanced && modifiers == 0 && _keys.containsKey(key))) {
      widget.send('key', {
        'key': key,
        if (modifiers != 0) 'modifiers': modifiers,
      });
    }
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    _pages.dispose();
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _changed() {
    if (_computer) return;
    final v = _controller.value;
    // Leave the marked range entirely under the system IME's control.
    if (!v.composing.isCollapsed) {
      _composing = true;
      return;
    }
    final cancelled = _composing && v.text.isEmpty;
    _composing = false;
    if (v.text == _placeholder) return;
    if (v.text.isEmpty) {
      if (!cancelled) widget.send('backspace', {});
    } else {
      _text(v.text.startsWith(_placeholder) ? v.text.substring(1) : v.text);
    }
    _controller.value = _empty;
  }

  void _text(String value) {
    // CGEvent accepts at most 20 UTF-16 units per event.
    var chunk = '';
    for (final rune in value.runes) {
      final part = String.fromCharCode(rune);
      if (chunk.length + part.length > 20) {
        widget.send('text', {'text': chunk});
        chunk = '';
      }
      chunk += part;
    }
    if (chunk.isNotEmpty) widget.send('text', {'text': chunk});
  }

  // Android Back can dismiss the IME while the accessory still has focus.
  // A later tap should restore it without changing the selected keyboard tab.
  void restoreSystemKeyboard() {
    if (!_computer) _input.currentState?.requestKeyboard();
  }

  void _mode(bool computer) {
    if (computer == _computer) {
      restoreSystemKeyboard();
      return;
    }
    // Do not force the IME to commit pending pinyin when hiding the field.
    setState(() {
      _computer = computer;
      _modifiers = 0;
      _page = 0;
      _sticky = false;
      _composing = false;
      if (computer) {
        _controller.value = _empty;
        _focus.unfocus();
      }
    });
  }

  void _press(String key) {
    final shortcut =
        _keys.containsKey(key) &&
        !['esc', 'tab', 'up', 'down', 'left', 'right'].contains(key);
    widget.send('key', {
      'key': key,
      if (_modifiers != 0 && !shortcut) 'modifiers': _modifiers,
    });
    if (!_sticky && _modifiers != 0) setState(() => _modifiers = 0);
  }

  Widget _tab(String title, bool computer) {
    final active = computer == _computer;
    return Expanded(
      child: Semantics(
        selected: active,
        button: true,
        child: InkWell(
          onTap: () => _mode(computer),
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 6),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(
                    width: 2,
                    color: active ? _blue : Colors.transparent,
                  ),
                ),
              ),
              child: Text(
                title,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: active ? _blue : Colors.white70,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // Keep a real iOS text input connection for marked text, dictation and
  // candidate selection. It takes no space and cannot intercept tab taps.
  Widget _system() => Positioned.fill(
    child: IgnorePointer(
      child: Opacity(
        opacity: 0,
        child: EditableText(
          key: _input,
          controller: _controller,
          focusNode: _focus,
          autofocus: true,
          keyboardAppearance: Brightness.dark,
          style: const TextStyle(fontSize: 16),
          cursorColor: Colors.transparent,
          backgroundCursorColor: Colors.transparent,
          showCursor: false,
          enableInteractiveSelection: false,
          autocorrect: false,
          enableSuggestions: true,
          smartDashesType: SmartDashesType.disabled,
          smartQuotesType: SmartQuotesType.disabled,
          textInputAction: TextInputAction.done,
          onEditingComplete: () {},
          onSubmitted: (_) {
            if (!_computer && !_composing) widget.send('enter', {});
          },
        ),
      ),
    ),
  );

  Widget _key(
    String title,
    VoidCallback action, {
    bool active = false,
    int flex = 1,
  }) => Expanded(
    flex: flex,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
      child: Material(
        color: active ? _blue : _panel,
        borderRadius: BorderRadius.circular(6),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: action,
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3),
                child: Text(
                  title,
                  style: TextStyle(
                    color: active ? Colors.black : Colors.white,
                    fontSize: 17,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _row(List<Widget> children) => Expanded(
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    ),
  );
  Widget _letters(String keys, {List<Widget> after = const []}) => _row([
    for (final key in keys.split(''))
      _key(key, () => _press(key.toLowerCase())),
    ...after,
  ]);
  Widget _computerPanel() {
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final height = landscape ? 164.0 : 248.0;
    return SizedBox(
      height: height,
      child: Column(
        children: [
          if (widget.chords)
            _row([
              _key(
                _sticky ? '☑ 锁定' : '☐ 锁定',
                () => setState(() {
                  _sticky = !_sticky;
                  if (!_sticky) _modifiers = 0;
                }),
                active: _sticky,
              ),
              for (final entry in const {
                8: 'Control',
                2: 'Shift',
                4: 'Option',
                1: '⌘',
              }.entries)
                _key(
                  entry.value,
                  () => setState(() => _modifiers ^= entry.key),
                  active: (_modifiers & entry.key) != 0,
                ),
            ]),
          Expanded(
            flex: 4,
            child: PageView(
              controller: _pages,
              onPageChanged: (page) => setState(() => _page = page),
              children: [
                if (widget.chords)
                  Column(
                    children: [
                      _letters('1234567890'),
                      _letters('QWERTYUIOP'),
                      _letters(
                        'ASDFGHJKL',
                        after: [_key('⌫', () => _press('backspace'))],
                      ),
                      _letters(
                        'ZXCVBNM',
                        after: [
                          _key('Space', () => _press('space'), flex: 2),
                          _key('Enter', () => _press('enter'), flex: 2),
                        ],
                      ),
                    ],
                  ),
                Column(
                  children: [
                    _row([
                      for (final k in [
                        'esc',
                        'tab',
                        'left',
                        'up',
                        'down',
                        'right',
                      ])
                        _key(_keys[k]!, () => _press(k)),
                    ]),
                    if (widget.chords)
                      _row([
                        for (final entry in const {
                          'home': 'Home',
                          'end': 'End',
                          'pageup': 'PgUp',
                          'pagedown': 'PgDn',
                          'delete': 'Del',
                        }.entries)
                          _key(entry.value, () => _press(entry.key)),
                      ]),
                    for (final row in [
                      ['copy', 'paste', 'cut', 'undo'],
                      ['selectall', 'find', 'save', 'switch'],
                    ])
                      _row([
                        for (final k in row) _key(_keys[k]!, () => _press(k)),
                      ]),
                  ],
                ),
              ],
            ),
          ),
          if (widget.chords)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _pages.animateToPage(
                1 - _page,
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOut,
              ),
              child: SizedBox(
                height: 16,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (int i = 0; i < 2; i++)
                      Container(
                        width: 20,
                        height: 4,
                        margin: const EdgeInsets.symmetric(horizontal: 3),
                        decoration: BoxDecoration(
                          color: _page == i ? Colors.white : Colors.white38,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final child = widget.desktopChild;
    if (child != null) {
      return TextFieldTapRegion(
        child: Listener(
          onPointerDown: (_) => _focus.requestFocus(),
          child: Stack(fit: StackFit.expand, children: [_system(), child]),
        ),
      );
    }
    final mq = MediaQuery.of(context);
    // iOS animates the software keyboard out after switching tabs.
    final available =
        (mq.size.height - mq.viewInsets.vertical - mq.viewPadding.vertical - 80)
            .clamp(44.0, 310.0);
    return Material(
      color: _computer ? const Color(0xff111216) : _panel,
      // Paint to the screen edges. Only the interactive content is inset.
      child: SafeArea(
        top: false,
        left: false,
        right: false,
        child: SizedBox(
          height:
              (_computer
                      ? (mq.orientation == Orientation.landscape
                            ? 208.0
                            : 292.0)
                      : 44.0)
                  .clamp(44.0, available),
          child: Column(
            children: [
              Material(
                color: _panel,
                child: SafeArea(
                  top: false,
                  bottom: false,
                  child: SizedBox(
                    height: 44,
                    child: Stack(
                      children: [
                        if (!_computer) _system(),
                        Row(
                          children: [
                            _tab('输入法', false),
                            if (widget.enhanced) _tab('电脑键盘', true),
                            if (widget.onClose != null)
                              IconButton(
                                tooltip: '关闭键盘',
                                onPressed: widget.onClose,
                                icon: const Icon(
                                  Icons.cancel,
                                  color: Colors.white,
                                  size: 23,
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (_computer)
                Expanded(
                  child: SafeArea(
                    top: false,
                    bottom: false,
                    child: ClipRect(
                      child: OverflowBox(
                        alignment: Alignment.topCenter,
                        minHeight: 0,
                        maxHeight: double.infinity,
                        child: _computerPanel(),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
