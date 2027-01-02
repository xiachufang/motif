import 'dart:async';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/motif_proto.dart';
import '../../net/desktop_connection.dart';
import '../../state/server/desktop_playback_controller.dart';
import 'desktop_surface.dart';
import 'desktop_keyboard.dart';
import 'desktop_mouse.dart';

class DesktopView extends StatefulWidget {
  const DesktopView({
    super.key,
    required this.target,
    required this.open,
    this.cancelOpen,
  });
  final Future<void> Function()? cancelOpen;
  final CaptureTarget target;
  final DesktopOpener open;
  @override
  State<DesktopView> createState() => _DesktopViewState();
}

class _DesktopViewState extends State<DesktopView> {
  bool _trackpad = false, _keyboard = false;
  bool _expanded = false;
  static const _autoKey = 'desktop.autoKeyboard';
  SharedPreferences? _prefs;
  bool _autoKeyboard = true;
  final _keyboardKey = GlobalKey<DesktopKeyboardState>();
  DesktopConnection? _probe;
  Timer? _timeout, _blur;
  int _generation = 0;

  Future<void> _loadInputSettings() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    _prefs = prefs;
    setState(() => _autoKeyboard = prefs.getBool(_autoKey) ?? true);
  }

  void _cancelProbe() {
    _generation++;
    _timeout?.cancel();
    _blur?.cancel();
    _blur = null;
    final link = _probe;
    _probe = null;
    link?.cursor.removeListener(_focusChanged);
    if (!_keyboard) link?.watchCaret(false);
  }

  // Listen only after a local tap. DesktopCursor filters by stream and input
  // sequence, including taps on an editor that already has focus.
  void _probeTap(DesktopConnection link) {
    _probe = link;
    link.cursor.addListener(_focusChanged);
    link.watchCaret(true);
    _timeout = Timer(const Duration(milliseconds: 1100), _cancelProbe);
  }

  void _focusChanged() {
    final link = _probe;
    if (link == null || !link.cursor.current || link != _link) return;
    if (link.cursor.editable != false) {
      _blur?.cancel();
      _blur = null;
    }
    if (link.cursor.editable == true) {
      if (_keyboard && MediaQuery.viewInsetsOf(context).bottom > 0) {
        _cancelProbe();
      } else {
        link.cursor.removeListener(_focusChanged);
        unawaited(_openForTap(link, _generation));
      }
    } else if (link.cursor.editable == false && _keyboard) {
      // A transient blur between two fields must not collapse the keyboard.
      _blur ??= Timer(const Duration(milliseconds: 220), () {
        if (_probe == link && _link == link && link.cursor.editable == false) {
          _showKeyboard(false);
        }
      });
    }
  }

  Future<void> _openForTap(DesktopConnection link, int generation) async {
    try {
      const channel = MethodChannel('motif/desktop');
      if (await channel.invokeMethod<bool>('hardwareKeyboard') == true) return;
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
    if (mounted &&
        generation == _generation &&
        _link == link &&
        link.cursor.editable == true &&
        ModalRoute.of(context)?.isCurrent == true &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      if (_keyboard) {
        _keyboardKey.currentState?.restoreSystemKeyboard();
        _cancelProbe();
      } else {
        _showKeyboard(true);
      }
    }
  }

  Alignment _dock = const Alignment(1, -.78);
  static const _edges = EventChannel('motif/desktop/edge');
  StreamSubscription<dynamic>? _edgeEvents;
  String? _edge;
  Alignment? _landscapeDock;
  late final DesktopPlaybackController _playback;
  DesktopConnection? get _link => _playback.link;
  int? get _texture => _playback.texture;
  String? get _error => _playback.error;
  double? get _aspect => _playback.aspect;
  @override
  void initState() {
    super.initState();
    if (defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.android) {
      unawaited(_loadInputSettings());
    }
    _playback = DesktopPlaybackController(
      widget.target.id,
      widget.open,
      widget.cancelOpen,
    );
    _playback.addListener(_changed);
    _playback.reconnect();
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      _edgeEvents ??= _edges.receiveBroadcastStream().listen((side) {
        if (mounted && side != _edge) {
          setState(() {
            _edge = side as String;
            _landscapeDock = null;
          });
        }
      });
    }
  }

  void _changed() {
    if (_probe != _link) _cancelProbe();
    setState(() {
      if (_aspect == null) {
        _keyboard = false;
        _expanded = false;
      }
    });
  }

  @override
  void dispose() {
    unawaited(_edgeEvents?.cancel());
    _cancelProbe();
    _playback.dispose();
    super.dispose();
  }

  void _send(String op, [Map<String, Object?> args = const {}]) {
    final link = _link;
    if (args.containsKey('x')) _cancelProbe();
    _playback.send(op, args);
    if (op == 'tap' &&
        _prefs != null &&
        _autoKeyboard &&
        link != null &&
        link.supportsKeyboardFocus) {
      _probeTap(link);
    }
  }

  void _showKeyboard(bool show) {
    setState(() {
      _keyboard = show;
      _expanded = false;
    });
    _cancelProbe();
    _link?.watchCaret(show);
  }

  void _help() {
    _cancelProbe();
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Desktop gestures'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_prefs != null && _link?.supportsKeyboardFocus == true)
                StatefulBuilder(
                  builder: (_, refresh) => SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Auto-show keyboard'),
                    subtitle: const Text(
                      'Show the system keyboard when you tap an editable field.',
                    ),
                    value: _autoKeyboard,
                    onChanged: (value) {
                      refresh(() => _autoKeyboard = value);
                      unawaited(_prefs!.setBool(_autoKey, value));
                    },
                  ),
                ),
              const Text(
                'Touch · Tap a target to click. Swipe to scroll.\n\n'
                'Trackpad · Swipe anywhere to move the pointer, then tap to click. Swipe slowly for precision.\n\n'
                'Tap twice to double-click. Hold until the ring lights up, then drag. Hold and release or tap with two fingers to right-click.\n\n'
                'Pinch to zoom. Slide two fingers to pan when zoomed or when the keyboard is open. Otherwise, slide two fingers to scroll. Tap Fit to reset.',
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  List<Widget> _actions(bool enhanced, {required bool rail}) => [
    IconButton(
      color: _keyboard && rail ? Colors.lightBlueAccent : null,
      tooltip: _keyboard ? 'Hide keyboard' : 'Show keyboard',
      onPressed: () => _showKeyboard(!_keyboard),
      icon: Icon(
        _keyboard ? Icons.keyboard_hide_outlined : Icons.keyboard_outlined,
      ),
    ),
    if (enhanced)
      IconButton(
        color: _trackpad && rail ? Colors.lightBlueAccent : null,
        tooltip: _trackpad ? 'Switch to touch' : 'Switch to trackpad',
        onPressed: () => setState(() {
          _trackpad = !_trackpad;
          _expanded = false;
        }),
        icon: Icon(_trackpad ? Icons.mouse_outlined : Icons.touch_app_outlined),
      ),
  ];

  Widget _rail(bool enhanced) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ..._actions(enhanced, rail: true),
        if (enhanced)
          PopupMenuButton<String>(
            tooltip: 'Shortcuts',
            icon: const Icon(
              Icons.keyboard_command_key,
              color: Colors.white,
              size: 26,
            ),
            onSelected: (key) => _send('key', {'key': key}),
            itemBuilder: (_) => [
              for (final item in const {
                'copy': 'Copy    ⌘ C',
                'paste': 'Paste    ⌘ V',
                'undo': 'Undo    ⌘ Z',
                'selectall': 'Select all    ⌘ A',
                'switch': 'Switch app    ⌘ Tab',
              }.entries)
                PopupMenuItem(value: item.key, child: Text(item.value)),
            ],
          ),
        PopupMenuButton<String>(
          tooltip: 'More controls',
          icon: const Icon(Icons.more_horiz, color: Colors.white, size: 26),
          onSelected: (action) {
            if (action == 'help') {
              _help();
            } else {
              Navigator.of(context).maybePop();
            }
          },
          itemBuilder: (_) => [
            if (enhanced)
              const PopupMenuItem(
                value: 'help',
                child: Text('Desktop gestures'),
              ),
            const PopupMenuItem(
              value: 'disconnect',
              child: Text('Disconnect', style: TextStyle(color: Colors.red)),
            ),
          ],
        ),
      ],
    );
  }

  Widget _controls(bool enhanced) {
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final inset = MediaQuery.paddingOf(context);
    final left = _edge == 'left';
    final known = left || _edge == 'right';
    final strip = left ? inset.left : inset.right;
    return Padding(
      padding: EdgeInsets.only(
        top: inset.top,
        bottom: _keyboard ? 0 : inset.bottom,
      ),
      child: IconButtonTheme(
        data: IconButtonThemeData(
          style: IconButton.styleFrom(
            foregroundColor: Colors.white,
            iconSize: 26,
            fixedSize: const Size.square(48),
            padding: EdgeInsets.zero,
          ),
        ),
        child: LayoutBuilder(
          builder: (context, box) {
            if (landscape &&
                known &&
                strip >= 48 &&
                box.maxHeight >= (enhanced ? 192 : 96) + 48) {
              return Align(
                alignment: left ? Alignment.centerLeft : Alignment.centerRight,
                child: SizedBox(width: strip, child: _rail(enhanced)),
              );
            }
            final dock = landscape
                ? _landscapeDock ?? Alignment(left ? -1 : 1, -.78)
                : _dock;
            final right = dock.x > 0;
            final travel = box.maxHeight - 64;
            // Keep the camera-side middle clear. At either end the button
            // can tuck into the margin, even when a full rail would not fit.
            final centerY = 32 + (dock.y + 1) * travel / 2 + inset.top;
            final middle =
                (centerY - MediaQuery.sizeOf(context).height / 2).abs() < 112;
            final allowEdge =
                landscape && (!middle || (known && right != left));

            return Padding(
              padding: EdgeInsets.fromLTRB(
                allowEdge && !right ? 8 : inset.left + 8,
                8,
                allowEdge && right ? 8 : inset.right + 8,
                8,
              ),
              child: Align(
                alignment: dock,
                child: GestureDetector(
                  onPanUpdate: (event) {
                    if (travel <= 0) return;
                    final current = landscape ? _landscapeDock ?? dock : _dock;
                    final position = Alignment(
                      event.globalPosition.dx <
                              MediaQuery.sizeOf(context).width / 2
                          ? -1
                          : 1,
                      (current.y + 2 * event.delta.dy / travel).clamp(
                        -1.0,
                        1.0,
                      ),
                    );
                    setState(() {
                      if (landscape) {
                        _landscapeDock = position;
                      } else {
                        _dock = position;
                      }
                    });
                  },
                  child: Material(
                    color: const Color(0xF512151C),
                    shape: const StadiumBorder(
                      side: BorderSide(color: Colors.white54),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      textDirection: right
                          ? TextDirection.rtl
                          : TextDirection.ltr,
                      children: [
                        IconButton(
                          tooltip: _expanded
                              ? 'Collapse controls'
                              : 'Desktop controls',
                          icon: Icon(
                            _expanded ? Icons.expand_less : Icons.more_horiz,
                          ),
                          onPressed: () =>
                              setState(() => _expanded = !_expanded),
                        ),
                        if (_expanded) ...[
                          ..._actions(enhanced, rail: false),
                          if (enhanced)
                            IconButton(
                              tooltip: 'Desktop gestures',
                              onPressed: _help,
                              icon: const Icon(Icons.help_outline),
                            ),
                          IconButton(
                            tooltip: 'Disconnect',
                            onPressed: () => Navigator.of(context).maybePop(),
                            icon: const Icon(Icons.close),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ratio = _aspect;
    if (ratio == null || _error != null) {
      return Scaffold(
        appBar: AppBar(title: Text(widget.target.name)),
        body: SafeArea(
          child: Center(
            child: _error == null
                ? const CircularProgressIndicator()
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.all(16),
                          child: Text(_error!, textAlign: TextAlign.center),
                        ),
                      ),
                      TextButton(
                        onPressed: _playback.reconnect,
                        child: const Text('Reconnect'),
                      ),
                    ],
                  ),
          ),
        ),
      );
    }
    final enhanced = _link?.enhancedInput == true;
    if (_link?.viewOnly == true) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          child: Column(
            children: [
              Row(
                children: [
                  const BackButton(color: Colors.white),
                  const Expanded(
                    child: Text(
                      'View only · Enable Accessibility for Motif on the Mac, then reconnect.',
                      style: TextStyle(color: Colors.white),
                    ),
                  ),
                  TextButton(
                    onPressed: _playback.reconnect,
                    child: const Text('Reconnect'),
                  ),
                ],
              ),
              Expanded(
                child: DesktopSurface(
                  aspect: ratio,
                  trackpad: false,
                  enhanced: true,
                  send: (_, _) {},
                  child: Texture(textureId: _texture!),
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      return Scaffold(
        appBar: AppBar(title: Text(widget.target.name)),
        backgroundColor: Colors.black,
        body: Center(
          child: AspectRatio(
            aspectRatio: ratio,
            child: DesktopKeyboard(
              send: _send,
              enhanced: enhanced,
              chords: _link!.supportsChords,
              desktopChild: DesktopMouse(
                send: _send,
                child: Texture(textureId: _texture!),
              ),
            ),
          ),
        ),
      );
    }
    // Scaffold insets and the keyboard accessory change the visible clip only.
    // Use the original safe canvas through the system keyboard's hide animation.
    final media = MediaQuery.of(context);
    final avoiding = _keyboard || media.viewInsets.bottom > 0;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Column(
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  SafeArea(
                    bottom: !_keyboard,
                    child: DesktopSurface(
                      key: ValueKey(ratio),
                      canvasHeight: avoiding
                          ? media.size.height - media.viewPadding.vertical
                          : null,
                      aspect: ratio,
                      trackpad: enhanced && _trackpad,
                      enhanced: enhanced,
                      cursor: _link?.cursor,
                      send: _send,
                      child: Texture(textureId: _texture!),
                    ),
                  ),
                  _controls(enhanced),
                ],
              ),
            ),
            if (_keyboard)
              DesktopKeyboard(
                key: _keyboardKey,
                send: _send,
                enhanced: enhanced,
                chords: _link?.supportsChords == true,
                onClose: () => _showKeyboard(false),
              ),
          ],
        ),
      ),
    );
  }
}
