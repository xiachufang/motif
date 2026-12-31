import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../net/desktop_connection.dart';

/// Per-view lifecycle of a server desktop. Only this generation can publish a
/// texture. Backgrounding releases the Mac display even during a pending dial.
final class DesktopPlaybackController extends ChangeNotifier
    with WidgetsBindingObserver {
  DesktopPlaybackController(this.display, this.open, this.cancelOpen) {
    WidgetsBinding.instance.addObserver(this);
  }
  static const _channel = MethodChannel('motif/desktop');
  final String display;
  final DesktopOpener open;
  final Future<void> Function()? cancelOpen;
  int? texture;
  DesktopConnection? link;
  String? error;
  double? aspect;
  int _generation = 0;
  bool _paused = false, _opening = false;
  Timer? _retry, _stable;
  int _failures = 0;

  void reconnect() {
    _failures = 0;
    if (!_paused) unawaited(_connect());
  }

  Future<void> _connect() async {
    _release();
    final epoch = _generation;
    error = null;
    notifyListeners();
    try {
      final id = (await _channel.invokeMethod<int>('open'))!;
      if (epoch != _generation) {
        await _releaseTexture(id);
        return;
      }
      texture = id;
      _opening = true;
      final current = await open(display);
      if (epoch != _generation) {
        current.close();
        return;
      }
      _opening = false;
      link = current;
      await current.run((data) async {
        if (epoch != _generation) return;
        await _channel.invokeMethod<void>('frame', {'id': id, 'data': data});
        if (epoch != _generation) return;
        final h = ByteData.sublistView(data);
        final ratio = h.getUint16(4) / h.getUint16(6);
        if (aspect == null) {
          _stable = Timer(const Duration(seconds: 10), () {
            _failures = 0;
          });
        }
        if (aspect != ratio) {
          aspect = ratio;
          notifyListeners();
        }
      });
      if (epoch == _generation) _stop('Desktop closed');
    } catch (e) {
      if (epoch != _generation) return;
      _opening = false;
      if ((e is DesktopDisconnected || e is TimeoutException) &&
          _failures < 4) {
        _release();
        _retry = Timer(
          Duration(milliseconds: const [300, 850, 1900, 3500][_failures++]),
          () => unawaited(_connect()),
        );
        notifyListeners();
      } else {
        _stop(e.toString());
      }
    }
  }

  void send(String op, [Map<String, Object?> args = const {}]) {
    // Never replay a key or click after a transport failure.
    if (link?.send(op, args) != true) link?.interrupt();
  }

  Future<void> _releaseTexture(int id) =>
      _channel.invokeMethod<void>('close', {'id': id});
  void _release() {
    ++_generation;
    _retry?.cancel();
    _stable?.cancel();
    if (_opening) unawaited(cancelOpen?.call());
    _opening = false;
    link?.close();
    link = null;
    final id = texture;
    texture = null;
    aspect = null;
    if (id != null) unawaited(_releaseTexture(id));
  }

  void _stop(String message) {
    _release();
    error = message;
    notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      if (!_paused && error == null) {
        _paused = true;
        _stop('Desktop paused');
      }
    } else if (state == AppLifecycleState.resumed && _paused) {
      _paused = false;
      reconnect();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _release();
    super.dispose();
  }
}
