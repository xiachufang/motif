// Supply three consecutive Motif HEVC packets as base64 via DESKTOP_FRAME,
// DESKTOP_FRAME_2 and DESKTOP_FRAME_3. Only the first packet is a sync frame.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/motif/models/motif_proto.dart';
import 'package:motif/motif/net/desktop_connection.dart';
import 'package:motif/motif/ui/screens/desktop_surface.dart';
import 'package:motif/motif/ui/screens/desktop_view.dart';
import 'package:motif/motif/ui/theme/motif_theme.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const frames = [
    String.fromEnvironment('DESKTOP_FRAME'),
    String.fromEnvironment('DESKTOP_FRAME_2'),
    String.fromEnvironment('DESKTOP_FRAME_3'),
  ];
  testWidgets('Android renders HEVC, acknowledges and sends input', (t) async {
    const channel = MethodChannel('motif/desktop');
    expect(await channel.invokeMethod<bool>('supported'), isTrue);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((_) {});
      socket.add('{"stream":"android","input":2,"chords":true}');
      for (final frame in frames) {
        socket.add(base64Decode(frame));
      }
    });
    final events = <Map<String, Object?>>[];
    await t.pumpWidget(
      MaterialApp(
        theme: motifTheme(Brightness.light),
        home: DesktopView(
          target: const CaptureTarget(
            id: 'display:1',
            name: 'Test',
            width: 1920,
            height: 1080,
          ),
          open: (_) async => DesktopConnection(
            WebSocketChannel.connect(
              Uri.parse('ws://127.0.0.1:${server.port}/desktop'),
            ),
            (event) {
              events.add(event);
              return true;
            },
          ),
        ),
      ),
    );
    for (var i = 0; i < 100 && !events.any((event) => event['seq'] == 3); i++) {
      await t.pump(const Duration(milliseconds: 100));
      expect(find.text('Reconnect'), findsNothing);
    }
    expect(
      events
          .where((event) => event['op'] == 'ack')
          .map((event) => event['seq'])
          .toSet(),
      {1, 2, 3},
    );
    expect(find.byType(Texture), findsOneWidget);
    final center = t.getCenter(find.byType(DesktopSurface));
    await t.tapAt(center);
    await t.pump();
    expect(events.any((event) => event['op'] == 'tap'), isTrue);
    final swipe = await t.startGesture(center);
    await swipe.moveBy(const Offset(0, -32));
    await swipe.up();
    await t.pump();
    expect(events.any((event) => event['op'] == 'scroll'), isTrue);
    await t.pumpWidget(const SizedBox.shrink());
    expect(events.last['op'], 'stop');
  }, skip: !Platform.isAndroid || frames.any((frame) => frame.isEmpty));
}
