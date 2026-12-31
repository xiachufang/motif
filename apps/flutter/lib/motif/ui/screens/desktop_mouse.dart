import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// Size this widget to the video itself so letterboxing is never interactive.
class DesktopMouse extends StatefulWidget {
  const DesktopMouse({super.key, required this.send, required this.child});
  final void Function(String, Map<String, Object?>) send;
  final Widget child;

  @override
  State<DesktopMouse> createState() => _DesktopMouseState();
}

class _DesktopMouseState extends State<DesktopMouse> {
  Offset? _down;
  Offset _point = Offset.zero;
  bool _dragging = false;
  Offset _scroll = Offset.zero;
  String? _pending;
  bool _scheduled = false;

  void _emit(String op, Offset point) {
    final size = context.size!;
    if (size.isEmpty) return;
    widget.send(op, {
      'x': (point.dx / size.width).clamp(0.0, 1.0),
      'y': (point.dy / size.height).clamp(0.0, 1.0),
      if (op == 'scroll') ...{
        'dx': _scroll.dx.round(),
        'dy': _scroll.dy.round(),
      },
    });
  }

  void _flush() {
    final op = _pending;
    _pending = null;
    if (op != null) _emit(op, _point);
    _scroll = Offset.zero;
  }

  void _queue(String op, Offset point, [Offset delta = Offset.zero]) {
    if (_pending != op) _flush();
    _pending = op;
    _point = point;
    _scroll += delta;
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.scheduleFrameCallback((_) {
      _scheduled = false;
      if (mounted) _flush();
    });
  }

  void _finish(PointerEvent e) {
    _flush();
    if (_dragging) {
      _emit('up', e.localPosition);
    } else if (_down != null && e is PointerUpEvent) {
      _emit('tap', _down!);
    }
    _down = null;
    _dragging = false;
  }

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.opaque,
    onPointerHover: (e) => _queue('move', e.localPosition),
    onPointerDown: (e) {
      _flush();
      if (e.buttons == kSecondaryMouseButton) {
        _emit('right', e.localPosition);
      } else if (e.buttons == kPrimaryMouseButton) {
        _down = e.localPosition;
      }
    },
    onPointerMove: (e) {
      if (_down == null) return;
      if (!_dragging) {
        if ((e.localPosition - _down!).distance < 2) return;
        _emit('down', _down!);
        _dragging = true;
      }
      _queue('drag', e.localPosition);
    },
    onPointerUp: _finish,
    onPointerCancel: _finish,
    onPointerSignal: (e) {
      if (e is PointerScrollEvent) {
        _queue('scroll', e.localPosition, -e.scrollDelta);
      }
    },
    onPointerPanZoomUpdate: (e) =>
        _queue('scroll', e.localPosition, e.panDelta),
    child: widget.child,
  );
}
