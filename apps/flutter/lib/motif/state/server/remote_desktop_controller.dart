import 'dart:async';
import 'dart:convert';

import '../../models/motif_proto.dart';
import '../../net/desktop_connection.dart';
import 'server_connection_pool.dart';
import 'server_transport.dart';

/// Display selection and reconnection keep a server capability, never an
/// attachment or a socket captured when the settings page was built.
abstract interface class RemoteDesktop {
  Future<CaptureTargetsResult> captureTargets();
  Future<void> close();
  bool supports(String capability);
  DisplayStreamOpener get display;
  VirtualDesktopOpener get virtualDisplay;
}

final class RemoteDesktopController implements RemoteDesktop {
  RemoteDesktopController(this._server, this._pool);
  final ServerTransport _server;
  final ServerConnectionPool Function() _pool;
  _DesktopChannels? _active;
  bool _disposed = false;

  @override
  bool supports(String capability) =>
      _server.lastPing?.capabilities.contains(capability) == true;

  @override
  Future<CaptureTargetsResult> captureTargets() async {
    if (_disposed) throw StateError('Server removed');
    if (_server.lastPing != null && !supports('desktop_session_v1')) {
      throw StateError(
        'Update Motif on the Mac to use independent desktop sessions.',
      );
    }
    return CaptureTargetsResult.fromJson(await _server.call('capture.targets'));
  }

  @override
  DisplayStreamOpener get display => openDesktop;
  @override
  VirtualDesktopOpener get virtualDisplay => openVirtualDesktop;

  Future<DesktopConnection> openVirtualDesktop(
    int width,
    int height,
    bool hidpi,
    int fps, {
    required bool mirror,
    DesktopEncoder? encoder = DesktopEncoder.bitrate,
  }) => _open(
    {
      'display': '0',
      'width': '$width',
      'height': '$height',
      'hidpi': '$hidpi',
      if (mirror) 'mirror': 'true',
    },
    fps,
    encoder,
  );

  Future<DesktopConnection> openDesktop(
    String target, {
    int fps = 60,
    DesktopEncoder? encoder = DesktopEncoder.bitrate,
  }) {
    if (!target.startsWith('display:')) throw ArgumentError.value(target);
    return _open({'display': target.substring(8)}, fps, encoder);
  }

  Future<DesktopConnection> _open(
    Map<String, String> mode,
    int fps,
    DesktopEncoder? encoder,
  ) async {
    if (_disposed) throw StateError('Server removed');
    final pool = _pool();
    final previous = _active;
    final channels = _DesktopChannels(
      pool.acquire(
        ownerId: 'desktop:${pool.serverId}',
        ownerKind: ConnectionOwnerKind.desktop,
      ),
      previous?._key ?? previous?._replace,
    );
    _active = channels;
    try {
      await previous?.close();
      return await channels.open({
        ...mode,
        'fps': '$fps',
        if (encoder != null) 'encoder': encoder.name,
      });
    } catch (_) {
      final cancelled = channels.handle.isClosed;
      await channels.close();
      if (cancelled || !identical(channels, _active)) {
        throw StateError('Desktop closed');
      }
      // Do not surface transport exceptions containing the bearer or lease URI.
      throw const DesktopDisconnected();
    }
  }

  @override
  Future<void> close() async {
    final active = _active;
    _active = null;
    await active?.close();
  }

  void dispose() {
    _disposed = true;
    unawaited(close());
  }
}

/// A fresh exclusive pool owner per video generation. A control-only drop
/// keeps decoder references and video credit intact. Never replay input.
final class _DesktopChannels {
  _DesktopChannels(this.handle, this._replace);
  String? _replace;
  final ServerConnectionHandle handle;
  ExclusiveWebSocketConnection? _control;
  DesktopConnection? _video;
  String? _key, _stream;
  Timer? _heartbeat;
  final _lastReply = Stopwatch();
  bool _closed = false, _repairing = false, _sentStop = false;

  Future<DesktopConnection> open(Map<String, String> mode) async {
    await _bind();
    final socket = await handle.openWebSocket(
      ServerWebSocketRequest(
        path: '/desktop',
        query: {...mode, 'desktop': _key!},
      ),
    );
    if (_closed ||
        _control == null ||
        socket.routeGeneration != _control!.routeGeneration) {
      throw const DesktopDisconnected();
    }
    final link = DesktopConnection(
      ExclusiveWebSocketChannelAdapter(socket),
      _send,
      expectedStream: _stream,
      onReady: () => _video?.send('cursor'),
      onClosed: () => unawaited(close()),
    );
    _video = link;
    return link;
  }

  bool _send(Map<String, Object?> message) {
    final socket = _control;
    if (socket == null) return false;
    try {
      socket.send(jsonEncode(message));
      if (message['op'] == 'stop') _sentStop = true;
      return true;
    } catch (_) {
      _lost(socket);
      return false;
    }
  }

  Future<void> _bind() async {
    final socket = await handle.openWebSocket(
      ServerWebSocketRequest(
        path: '/desktop/control',
        query: {'resume': ?_key, 'replace': ?_replace},
      ),
    );
    if (_closed) {
      await socket.close();
      throw const DesktopDisconnected();
    }
    final hello = Completer<void>();
    void lost() {
      if (!hello.isCompleted) hello.completeError(const DesktopDisconnected());
      if (identical(_control, socket)) _lost(socket);
    }

    socket.messages.listen(
      (data) {
        if (!hello.isCompleted) {
          try {
            final msg = jsonDecode(data as String) as Map;
            final key = msg['desktop'] as String;
            final stream = msg['stream'] as String;
            if (key.isEmpty ||
                stream.isEmpty ||
                (_key != null && (_key != key || _stream != stream))) {
              throw const FormatException('Invalid desktop binding');
            }
            _replace = null;
            _key = key;
            _stream = stream;
            _control = socket;
            hello.complete();
          } catch (e) {
            hello.completeError(e);
          }
          return;
        }
        if (!identical(_control, socket)) return;
        if (data == 'pong') _lastReply.reset();
        if (data is String && data.startsWith('cursor:')) {
          _video?.receiveCursor(data.substring(7));
        }
      },
      onError: (Object _) => lost(),
      onDone: lost,
      cancelOnError: true,
    );
    try {
      await hello.future.timeout(const Duration(seconds: 4));
      if (_closed || !identical(_control, socket)) {
        throw const DesktopDisconnected();
      }
    } catch (_) {
      unawaited(socket.close());
      rethrow;
    }
    _lastReply
      ..reset()
      ..start();
    _heartbeat?.cancel();
    _heartbeat = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_lastReply.elapsed > const Duration(seconds: 4)) {
        _lost(socket);
        return;
      }
      try {
        socket.send('ping');
      } catch (_) {
        _lost(socket);
      }
    });
  }

  void _lost(ExclusiveWebSocketConnection socket) {
    if (_closed || !identical(_control, socket)) return;
    _control = null;
    _heartbeat?.cancel();
    unawaited(socket.close());
    if (!_repairing && _video != null) unawaited(_repair());
  }

  Future<void> _repair() async {
    _repairing = true;
    try {
      for (final ms in [0, 250, 700]) {
        if (ms > 0) await Future<void>.delayed(Duration(milliseconds: ms));
        if (_closed || handle.isClosed) return;
        try {
          await _bind();
          _video?.restoreControl();
          if (_control != null) return;
        } catch (_) {
          continue;
        }
      }
      if (!_closed) _video?.interrupt();
    } finally {
      _repairing = false;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _heartbeat?.cancel();
    _video?.close();
    // The control hello already identifies this stream, even if the user
    // backs out before the video hello or the first decoder submission.
    if (!_sentStop && _stream != null) {
      _send({'stream': _stream, 'op': 'stop'});
    }
    _control = null;
    _video = null;
    await handle.close();
  }
}
