import 'dart:convert';
import 'dart:ui';

import 'package:flutter/foundation.dart';

/// One cursor per video stream. Shape changes are independent of position:
/// a delayed I-beam update is still useful, but its coordinates can be stale.
final class DesktopCursor extends ChangeNotifier {
  int _sent = 0;
  int? _confirmed;
  bool get current => _confirmed == _sent;
  int _shape = 0;
  Offset? position;
  ({double top, double bottom})? caret;
  bool? editable;
  bool visible = false;
  Uint8List? png;
  Size size = Size.zero;
  Offset hotspot = Offset.zero;

  int nextInput() {
    editable = null;
    caret = null;
    return ++_sent;
  }

  void receive(Map<String, dynamic> state) {
    final input = state['input'];
    final x = state['x'], y = state['y'];
    if (input is! int ||
        input < 0 ||
        input > _sent ||
        state['visible'] is! bool ||
        x is! num ||
        y is! num ||
        x < 0 ||
        x > 1 ||
        y < 0 ||
        y > 1) {
      return;
    }
    final shape = state['shape'];
    final metrics = state['size'];
    if (shape is int &&
        metrics is List &&
        metrics.length == 4 &&
        metrics.every((v) => v is num && v.isFinite && v.abs() <= 128)) {
      final bytes = state['png'];
      if (bytes is String && bytes.length <= 43700) {
        png = base64Decode(bytes);
      } else if (_shape != shape) {
        png = null;
      }
      _shape = shape;
      size = Size(metrics[0].toDouble(), metrics[1].toDouble());
      hotspot = Offset(metrics[2].toDouble(), metrics[3].toDouble());
      if (size.isEmpty) png = null;
    }
    if (input != _sent) return;
    _confirmed = input;
    editable = switch (state['editable']) {
      bool value => value,
      _ => null,
    };
    caret = null;
    if (state['caret'] case [num top, num bottom]
        when top >= 0 && bottom <= 1 && bottom > top) {
      caret = (top: top.toDouble(), bottom: bottom.toDouble());
    }
    visible = state['visible'] as bool;
    position = visible ? Offset(x.toDouble(), y.toDouble()) : null;
    notifyListeners();
  }
}
