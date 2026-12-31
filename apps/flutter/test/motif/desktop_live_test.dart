// Opt in on macOS with MOTIF_DESKTOP_TEST_BIN=/absolute/path/to/motifd.
// Uses a temporary extended display. No physical screen or input injection.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/motif/models/settings.dart';
import 'package:motif/motif/net/desktop_connection.dart';
import 'package:motif/motif/net/proxy_client.dart';
import 'package:motif/motif/state/server/remote_desktop_controller.dart';
import 'package:motif/motif/state/server/server_connection_pool.dart';
import 'package:motif/motif/state/server/server_transport.dart';
import 'package:motif/motif/state/server/transport_resolver.dart';

void main() {
  final binary = Platform.environment['MOTIF_DESKTOP_TEST_BIN'];
  test('desktop-only host with real pool, route replacement and virtual display release', () async {
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    final process = await Process.start(binary!, [
      '--listen',
      '127.0.0.1:$port',
      '--allow-remote-desktop',
      '--desktop-only',
    ]);
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    addTearDown(() async {
      process.kill(ProcessSignal.sigint);
      await process.exitCode.timeout(
        const Duration(seconds: 6),
        onTimeout: () {
          process.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
    });
    for (var i = 0; i < 50; i++) {
      try {
        (await Socket.connect('127.0.0.1', port)).destroy();
        break;
      } on SocketException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    MotifServer profile(String name) =>
        MotifServer(id: 'desktop', name: name, host: '127.0.0.1', port: port);
    var server = profile('initial');
    final pool = DefaultServerConnectionPool(
      serverId: server.id,
      serverProvider: () => server,
      resolveRoute: (profile) async =>
          TransportReady(target: profile, proxy: ProxySettings.none),
      stopForwarder: (_) async {},
      forgetLearnedRoute: (_) {},
    );
    addTearDown(pool.dispose);
    final home = PoolServerTransport(pool);
    final desktop = RemoteDesktopController(home, () => pool);
    addTearDown(desktop.close);
    final ping = await home.connect(force: true);
    expect(ping.supportsTerminal, isFalse);
    expect(ping.supportsCodex, isFalse);
    expect(ping.supportsRemoteDesktop, isTrue);
    Future<Set<String>> displays() async =>
        (await desktop.captureTargets()).displays.map((d) => d.id).toSet();
    final original = await displays();
    final open = desktop.virtualDisplay;
    for (final changeRoute in [true, false]) {
      final link = await open(
        840,
        1280,
        false,
        60,
        mirror: false,
        encoder: DesktopEncoder.bitrate,
      );
      final ready = Completer<void>();
      final run = link.run((frame) async {
        if (ready.isCompleted) return;
        final h = ByteData.sublistView(frame);
        expect(
          [h.getUint32(0), h.getUint16(4), h.getUint16(6), frame[8]],
          [1, 840, 1280, 1],
        );
        ready.complete();
      });
      final done = changeRoute
          ? expectLater(run, throwsA(isA<DesktopDisconnected>()))
          : run;
      await ready.future.timeout(const Duration(seconds: 10));
      expect(await displays(), hasLength(original.length + 1));
      if (changeRoute) {
        final old = pool.snapshot.routeGeneration;
        server = profile('replacement');
        await home.connect(force: true);
        expect(pool.snapshot.routeGeneration, greaterThan(old));
      } else {
        link.close();
      }
      await done.timeout(const Duration(seconds: 5));
      for (var i = 0; i < 40; i++) {
        if ((await displays()).length == original.length &&
            pool.snapshot.activeOwners == 1) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(await displays(), original);
      expect(pool.snapshot.activeOwners, 1);
    }
  }, skip: binary == null || !Platform.isMacOS);
}
