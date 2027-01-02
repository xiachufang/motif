import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'desktop_cursor.dart';

enum DesktopEncoder {
  bitrate('TailVision · Bitrate'),
  quality('TailVision · Quality'),
  original('Original HEVC');

  const DesktopEncoder(this.label);
  final String label;
}

typedef DesktopOpener = Future<DesktopConnection> Function(String display);
typedef DisplayStreamOpener = Future<DesktopConnection> Function(
  String display, {
  required int fps,
  required DesktopEncoder? encoder,
});
typedef VirtualDesktopOpener = Future<DesktopConnection> Function(
  int width,
  int height,
  bool hidpi,
  int fps, {
  required bool mirror,
  required DesktopEncoder? encoder,
});
typedef DesktopDecoder = Future<void> Function(Uint8List data);

class DesktopDisconnected implements Exception {
  const DesktopDisconnected();
  @override
  String toString() => 'Desktop disconnected';
}

/// One video socket, bound to the desktop control generation.
/// Do not skip access units before decode, even if the renderer is behind.
final class DesktopConnection {
  DesktopConnection(
    this._socket,
    this._control, {
    this.onReady,
    this.onClosed,
    this.expectedStream,
  });
  final String? expectedStream;
  final void Function()? onReady, onClosed;
  final cursor = DesktopCursor();

  void receiveCursor(String payload) {
    if (_closed || _stream == null || payload.length > 45000) return;
    try {
      final state = jsonDecode(payload);
      if (state is Map<String, dynamic> && state['stream'] == _stream) {
        cursor.receive(state);
      }
    } on FormatException {
      // A malformed sprite must not interrupt the control stream.
    }
  }

  final WebSocketChannel _socket;
  final bool Function(Map<String, Object?>) _control;
  String? _stream;
  bool _enhanced = false;
  bool get enhancedInput => _enhanced;
  bool _supportsCaret = false;
  bool _keyboardFocus = false;
  bool get supportsKeyboardFocus =>
      _supportsCaret && _keyboardFocus && !_viewOnly;
  bool _watchCaret = false;
  void watchCaret(bool enabled) {
    if (!_supportsCaret || _watchCaret == enabled || _closed) return;
    _watchCaret = enabled;
    cursor.caret = null;
    // A reconnect also sends "cursor", restoring the current subscription.
    send('cursor');
  }

  bool _viewOnly = false;
  bool get viewOnly => _viewOnly;
  bool _chords = false;
  bool get supportsChords => _chords;
  int _decoded = 0;
  bool _closed = false;
  Timer? _retry, _firstFrame;

  bool send(String op, [Map<String, Object?> params = const {}]) {
    if (_closed || _stream == null) return false;
    if (_viewOnly &&
        !const {'stop', 'ack', 'cursor', 'orientation'}.contains(op)) {
      return false;
    }
    try {
      return _control({
        'stream': _stream,
        'op': op,
        if (op == 'cursor' && _supportsCaret) 'caret': _watchCaret,
        ...params,
        if (params.containsKey('x') && params.containsKey('y'))
          'pointer': cursor.nextInput(),
      });
    } catch (_) {
      return false;
    }
  }

  Future<void> run(DesktopDecoder decode) async {
    try {
      _firstFrame = Timer(const Duration(seconds: 15), interrupt);
      await for (final message in _socket.stream.handleError((Object _) {
        throw const DesktopDisconnected();
      })) {
        if (_closed) return;
        if (message is String) {
          if (_stream != null || !message.startsWith('{')) {
            throw StateError(message);
          }
          final hello = jsonDecode(message) as Map;
          if (expectedStream != null && hello['stream'] != expectedStream) {
            throw const FormatException('Wrong desktop stream');
          }
          _stream = hello['stream'] as String;
          _viewOnly = hello['viewOnly'] == true;
          _enhanced = hello['input'] == 2;
          _supportsCaret = hello['caret'] == true;
          _keyboardFocus = hello['keyboardFocus'] == true;
          _chords = hello['chords'] == true;
          onReady?.call();
          continue;
        }
        if (_stream == null || message is! List<int> || message.length < 10) {
          throw const FormatException('Invalid desktop frame');
        }
        final frame = message is Uint8List
            ? message
            : Uint8List.fromList(message);
        final header = ByteData.sublistView(frame);
        final seq = header.getUint32(0);
        if (seq != _decoded + 1 ||
            (seq == 1 && frame[8] != 1) ||
            header.getUint16(4) == 0 ||
            header.getUint16(6) == 0) {
          throw const FormatException('Desktop stream out of sync');
        }
        await decode(frame);
        if (_closed) return;
        if (_decoded == 0) _firstFrame?.cancel();
        _decoded = seq;
        _ack();
      }
      if (!_closed) throw const DesktopDisconnected();
    } finally {
      close();
    }
  }

  void interrupt() {
    if (!_closed) unawaited(_socket.sink.close().catchError((Object _) {}));
  }

  void restoreControl() {
    if (_closed || _stream == null) return;
    send('cursor');
    if (_decoded > 0) _ack();
  }

  void _ack() {
    _retry?.cancel();
    if (_closed) return;
    // Replay the cumulative watermark after a control reconnect,
    // including when the Mac has exhausted all credit.
    final sent = send('ack', {'seq': _decoded});
    _retry = Timer(Duration(milliseconds: sent ? 1000 : 150), _ack);
  }

  void close() {
    if (_closed) return;
    send('stop');
    _closed = true;
    onClosed?.call();
    cursor.dispose();
    _firstFrame?.cancel();
    _retry?.cancel();
    unawaited(_socket.sink.close().catchError((Object _) {}));
  }
}
