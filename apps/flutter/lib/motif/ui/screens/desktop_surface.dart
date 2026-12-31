import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../net/desktop_cursor.dart';

/// All coordinates sent to the host are relative to the full, unzoomed display.
class DesktopSurface extends StatefulWidget {
  const DesktopSurface({
    super.key,
    required this.aspect,
    this.fill = false,
    this.preferredWidth,
    this.cursor,
    this.canvasHeight,
    required this.trackpad,
    required this.enhanced,
    required this.send,
    required this.child,
  });
  final DesktopCursor? cursor;
  final double aspect;
  // Full safe height before the keyboard covered the bottom of the desktop.
  final double? canvasHeight;

  /// Width in phone points needed to render the requested desktop text size.
  final double? preferredWidth;
  final bool trackpad, enhanced, fill;
  final void Function(String, Map<String, Object?>) send;
  final Widget child;
  @override
  State<DesktopSurface> createState() => _DesktopSurfaceState();
}

enum _Gesture { pending, move, hold, drag, pair, scroll, zoom, done }

class _DesktopSurfaceState extends State<DesktopSurface> {
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    widget.cursor?.addListener(_onCursor);
    _syncCursor();
  }

  void _syncCursor() {
    final host = widget.cursor;
    _visible = host?.visible ?? false;
    _cursor = host?.position ?? _cursor;
  }

  void _onCursor() {
    // A local gesture may be one vsync ahead of the most recent sent input.
    if (_touches.isNotEmpty || _motion != null) return;
    setState(_syncCursor);
  }

  final _touches = <int, Offset>{};
  _Gesture _mode = _Gesture.done;
  Timer? _hold;
  Size _viewport = Size.zero;
  double _visibleHeight = 0;
  double get _hidden => _viewport.height - _visibleHeight;
  double get _margin => math.min(32.0, _visibleHeight / 4);
  ({Offset pan, double? scale})? _beforeKeyboard;
  Offset? _lastTap;
  bool _manualPan = false;

  void _layout(Size visible) {
    final resizing =
        visible.height != _visibleHeight || visible.width != _viewport.width;
    _visibleHeight = visible.height;
    _viewport = Size(
      visible.width,
      math.max(visible.height, widget.canvasHeight ?? 0),
    );
    if (widget.canvasHeight == null) {
      if (_beforeKeyboard case final previous?) {
        _pan = previous.pan;
        _manualScale = previous.scale;
        _beforeKeyboard = null;
        _manualPan = false;
      }
      return;
    }
    _beforeKeyboard ??= (pan: _pan, scale: _manualScale);
    if (_manualPan || _touches.isNotEmpty || visible.isEmpty) return;

    // Work in the same transform used for rendering and inverse hit testing.
    // Recompute from the pre-keyboard pose, never add insets cumulatively.
    final caret = widget.cursor?.caret;
    final tap = _lastTap;
    if (caret == null && tap == null) return;
    final size = _fit * _scale;
    final baseline = resizing ? _beforeKeyboard!.pan : _pan;
    final origin = (_viewport.height - size.height) / 2;
    final top = origin + (caret?.top ?? tap!.dy) * size.height;
    final bottom = origin + (caret?.bottom ?? tap!.dy) * size.height;
    final gap = math.min(
      _margin,
      math.max(0.0, (visible.height - (bottom - top)) / 2),
    );
    // Follow only when the line crosses an edge. Stay still as the caret
    // moves inside the visible region, including while typing horizontally.
    final limit = visible.height - gap - bottom;
    final dy = top + baseline.dy < 0
        ? math.min(limit, gap - top)
        : math.min(baseline.dy, limit);
    _pan = _bound(Offset(baseline.dx, dy));
  }

  Offset _cursor = const Offset(.5, .5),
      _pan = Offset.zero,
      _start = Offset.zero;
  double? _manualScale;
  double get _cover => math.max(
    _viewport.aspectRatio / widget.aspect,
    widget.aspect / _viewport.aspectRatio,
  );
  double get _defaultScale {
    final width = widget.preferredWidth;
    if (width != null) return (width / _fit.width).clamp(1.0, 6.0);
    return widget.fill ? _cover : 1;
  }

  double get _scale => _manualScale ?? _defaultScale;
  double _initialScale = 1, _span = 0;
  Offset _anchor = Offset.zero, _previous = Offset.zero;
  Duration _began = Duration.zero;
  String? _motion;
  Offset _wheel = Offset.zero;
  int? _frame;

  Size get _fit {
    final width = math.min(_viewport.width, _viewport.height * widget.aspect);
    return Size(width, width / widget.aspect);
  }

  Offset _bound(Offset pan) {
    final size = _fit * _scale;
    final x = math.max(0.0, (size.width - _viewport.width) / 2);
    // Account for vertical letterboxing before allowing extra keyboard pan.
    final overflow = (size.height - _viewport.height) / 2;
    final upward = overflow + _hidden + math.min(_hidden, _margin);
    return Offset(
      pan.dx.clamp(-x, x),
      pan.dy.clamp(-math.max(0.0, upward), math.max(0.0, overflow)),
    );
  }

  Rect get _rect => Rect.fromCenter(
    center: _viewport.center(Offset.zero) + _bound(_pan),
    width: _fit.width * _scale,
    height: _fit.height * _scale,
  );
  Offset _unit(Offset p) => Offset(p.dx.clamp(0.0, 1.0), p.dy.clamp(0.0, 1.0));
  Offset _relative(Offset delta) =>
      Offset(delta.dx / _rect.width, delta.dy / _rect.height);
  Offset _point(Offset p) => _unit(_relative(p - _rect.topLeft));
  Offset _project(Offset p) =>
      _rect.topLeft + Offset(p.dx * _rect.width, p.dy * _rect.height);

  void _emit(String op, [Offset delta = Offset.zero]) {
    widget.send(op, {
      'x': _cursor.dx,
      'y': _cursor.dy,
      if (op == 'scroll') ...{'dx': delta.dx.round(), 'dy': delta.dy.round()},
    });
  }

  // Coalesce motion, preserving wheel distance and click ordering.
  void _queue(String op, [Offset delta = Offset.zero]) {
    if (_motion != op) _flush();
    _motion = op;
    _wheel += delta;
    _frame ??= WidgetsBinding.instance.scheduleFrameCallback((_) {
      _frame = null;
      _flush();
    });
  }

  void _flush() {
    final op = _motion;
    _motion = null;
    if (op != null) _emit(op, _wheel);
    _wheel = Offset.zero;
  }

  void _finish() {
    _hold?.cancel();
    _flush();
    if (_mode == _Gesture.drag) _emit('up');
    _mode = _Gesture.done;
    _touches.clear();
    if (widget.cursor?.current == true) _syncCursor();
  }

  @override
  void dispose() {
    widget.cursor?.removeListener(_onCursor);
    _hold?.cancel();
    if (_frame != null) {
      WidgetsBinding.instance.cancelFrameCallbackWithId(_frame!);
    }
    // The connection owner closes the stream and the host releases any drag.
    super.dispose();
  }

  @override
  void didUpdateWidget(DesktopSurface old) {
    super.didUpdateWidget(old);
    if (old.cursor != widget.cursor) {
      old.cursor?.removeListener(_onCursor);
      widget.cursor?.addListener(_onCursor);
      _syncCursor();
    }
    if (old.trackpad != widget.trackpad) _finish();
  }

  Offset get _middle => (_touches.values.first + _touches.values.last) / 2;
  double get _distance =>
      (_touches.values.first - _touches.values.last).distance;
  void _down(PointerDownEvent e) {
    final p = e.localPosition;
    if (_touches.isEmpty) {
      if (!widget.trackpad && !_rect.contains(p)) return;
      _start = p;
      _began = e.timeStamp;
      _mode = _Gesture.pending;
      if (!widget.trackpad) {
        setState(() {
          _visible = true;
          _cursor = _point(p);
        });
      }
      if (widget.enhanced) {
        _hold = Timer(const Duration(milliseconds: 380), () {
          if (_mode != _Gesture.pending) return;
          setState(() => _mode = _Gesture.hold);
          HapticFeedback.selectionClick();
        });
      }
    }
    _touches[e.pointer] = p;
    if (_touches.length == 1) return;
    _hold?.cancel();
    if (_mode == _Gesture.drag) {
      _flush();
      _emit('up');
    }
    if (_touches.length != 2 ||
        !widget.enhanced ||
        _mode == _Gesture.drag ||
        _mode == _Gesture.done) {
      _mode = _Gesture.done;
      return;
    }
    _flush();
    _mode = _Gesture.pair;
    _span = math.max(1, _distance);
    _initialScale = _scale;
    _start = _previous = _middle;
    _anchor = _relative(_middle - _rect.topLeft);
  }

  void _move(PointerMoveEvent e) {
    if (!_touches.containsKey(e.pointer) || _mode == _Gesture.done) return;
    final p = e.localPosition;
    _touches[e.pointer] = p;
    if (_touches.length == 2) {
      final center = _middle;
      final distance = _distance;
      if (_mode == _Gesture.pair) {
        // A pinch changes span. A two-finger swipe translates the center.
        if ((distance - _span).abs() > 12) {
          _mode = _Gesture.zoom;
        } else if ((center - _start).distance > 9) {
          final zoomed = _manualScale != null || widget.preferredWidth != null;
          _mode = _hidden > 0 || (zoomed && _scale > 1.001)
              ? _Gesture.zoom
              : _Gesture.scroll;
        } else {
          return;
        }
      }
      if (_mode == _Gesture.zoom) {
        setState(() {
          if (widget.canvasHeight != null) _manualPan = true;
          _manualScale = (_initialScale * distance / _span).clamp(1.0, 6.0);
          final size = _fit * _scale;
          _pan = _bound(
            center -
                _viewport.center(Offset.zero) -
                Offset(
                  (_anchor.dx - .5) * size.width,
                  (_anchor.dy - .5) * size.height,
                ),
          );
        });
      } else {
        _queue('scroll', (center - _previous) * 2.5);
      }
      _previous = center;
      return;
    }
    var delta = e.delta;
    if (_mode == _Gesture.pending || _mode == _Gesture.hold) {
      delta = p - _start;
      if (delta.distance < 5) return;
      _hold?.cancel();
      if (_mode == _Gesture.hold) {
        _mode = _Gesture.drag;
        _emit('down');
      } else {
        _mode = _Gesture.move;
      }
    }
    if (widget.trackpad || _mode == _Gesture.drag) {
      setState(() {
        _visible = true;
        if (widget.trackpad) {
          final gain = (.55 + delta.distance * .09).clamp(.55, 2.2);
          _cursor = _unit(_cursor + _relative(delta * gain));
          final pos = _project(_cursor);
          final edge = math.min(
            28.0,
            math.min(_viewport.width, _visibleHeight) / 3,
          );
          if (_hidden > 0) _manualPan = true;
          final visible = Offset(
            pos.dx.clamp(edge, _viewport.width - edge),
            pos.dy.clamp(edge, _visibleHeight - edge),
          );
          _pan = _bound(_bound(_pan) + visible - pos);
        } else {
          _cursor = _point(p);
        }
      });
      _queue(_mode == _Gesture.drag ? 'drag' : 'move');
    } else {
      _queue('scroll', delta * 2.5);
    }
  }

  void _up(PointerUpEvent e) {
    if (!_touches.containsKey(e.pointer)) return;
    _hold?.cancel();
    _flush();
    if (_mode == _Gesture.pending) {
      _lastTap = _cursor;
      _manualPan = false;
      _emit('tap');
    } else if (_mode == _Gesture.hold ||
        (_mode == _Gesture.pair &&
            e.timeStamp - _began < const Duration(milliseconds: 350))) {
      _emit('right');
    } else if (_mode == _Gesture.drag) {
      _emit('up');
    }
    _touches.remove(e.pointer);
    setState(() {
      _mode = _Gesture.done;
      // Reconcile feedback deferred during a gesture, but never undo a
      // newer unconfirmed tap, move or drag.
      if (_touches.isEmpty && widget.cursor?.current == true) _syncCursor();
    });
  }

  Widget _cursorImage(DesktopCursor cursor, Offset pos) {
    final png = cursor.png;
    final hotspot = png == null ? const Offset(2, 2) : cursor.hotspot;
    const fallback = CustomPaint(size: Size(19, 25), painter: _ArrowPainter());
    return Positioned(
      left: pos.dx - hotspot.dx,
      top: pos.dy - hotspot.dy,
      child: IgnorePointer(
        key: const ValueKey('desktop-pointer'),
        child: RepaintBoundary(
          child: png == null
              ? fallback
              : Image.memory(
                  png,
                  gaplessPlayback: true,
                  width: cursor.size.width,
                  height: cursor.size.height,
                  errorBuilder: (_, _, _) => fallback,
                ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      _layout(box.biggest);
      if (box.biggest.isEmpty) return const SizedBox.shrink();
      final pos = _project(_cursor);
      final active = _mode == _Gesture.hold || _mode == _Gesture.drag;
      return Stack(
        fit: StackFit.expand,
        children: [
          Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: _down,
            onPointerMove: _move,
            onPointerUp: _up,
            onPointerCancel: (_) => setState(_finish),
            onPointerSignal: (e) {
              if (e is PointerScrollEvent) {
                if (!widget.trackpad) {
                  setState(() {
                    _visible = true;
                    _cursor = _point(e.localPosition);
                  });
                }
                _queue('scroll', -e.scrollDelta);
              }
            },
            child: ClipRect(
              child: Stack(
                children: [
                  Positioned.fromRect(rect: _rect, child: widget.child),
                  if (widget.trackpad && _visible && widget.cursor != null)
                    _cursorImage(widget.cursor!, pos),
                  if (active)
                    Positioned(
                      left: pos.dx - 11,
                      top: pos.dy - 11,
                      child: IgnorePointer(
                        child: Container(
                          width: 22,
                          height: 22,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: active ? const Color(0x662890ff) : null,
                            border: Border.all(
                              color: active
                                  ? const Color(0xff64caff)
                                  : Colors.white,
                              width: 2,
                            ),
                            boxShadow: const [
                              BoxShadow(
                                color: Colors.black54,
                                blurRadius: 3,
                                blurStyle: BlurStyle.outer,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (_scale > 1.001 || _defaultScale > 1.001)
            Positioned(
              right: 8 + MediaQuery.paddingOf(context).right,
              bottom: 8 + MediaQuery.paddingOf(context).bottom,
              child: FilledButton.tonal(
                onPressed: () => setState(() {
                  if (_hidden > 0) _manualPan = true;
                  _manualScale = _scale > 1.001 ? 1 : null;
                  _pan = Offset.zero;
                }),
                child: Text(
                  widget.preferredWidth != null
                      ? (_scale > 1.001 ? 'Fit' : 'Text size')
                      : (_scale > 1.001
                            ? 'Fit · ${(_scale * 100).round()}%'
                            : 'Fill'),
                ),
              ),
            ),
        ],
      );
    },
  );
}

class _ArrowPainter extends CustomPainter {
  const _ArrowPainter();
  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(2, 2)
      ..lineTo(2, 20)
      ..lineTo(7, 15)
      ..lineTo(11, 23)
      ..lineTo(14, 21.5)
      ..lineTo(10, 14)
      ..lineTo(17, 14)
      ..close();
    canvas.drawPath(
      path,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 2.5,
    );
    canvas.drawPath(path, Paint()..color = Colors.black);
  }

  @override
  bool shouldRepaint(_ArrowPainter oldDelegate) => false;
}
