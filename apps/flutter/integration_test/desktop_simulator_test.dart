// Pass a base64-encoded Motif sync packet with --dart-define=DESKTOP_FRAME=...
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
import 'package:motif/motif/ui/screens/desktop_keyboard.dart';
import 'package:motif/motif/ui/theme/motif_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:motif/motif/ui/screens/virtual_desktop.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const encoded = String.fromEnvironment('DESKTOP_FRAME');
  testWidgets('virtual display selects phone size and HiDPI', (t) async {
    SharedPreferences.setMockInitialValues({});
    final opened = <String>[];
    await t.pumpWidget(
      MaterialApp(
        theme: motifTheme(Brightness.dark),
        home: const Scaffold(body: Text('Virtual screen test')),
      ),
    );
    showVirtualDesktop(t.element(find.text('Virtual screen test')), (
      width,
      height,
      retina,
      fps, {
      required mirror,
      required encoder,
    }) async {
      opened.add('$width × $height, $retina, $fps, $mirror');
      throw StateError('end of virtual setup test');
    });
    await t.pumpAndSettle();
    await t.pump(const Duration(milliseconds: 650));
    expect(find.text('Standard · 100%'), findsOneWidget);
    expect(find.text('60 FPS · 1×'), findsOneWidget);
    await binding.takeScreenshot('fit-phone');
    await t.tap(find.text('Landscape'));
    await t.pumpAndSettle();
    await t.tap(find.text('Desktop size'));
    await t.pumpAndSettle();
    await t.tap(
      find.ancestor(
        of: find.text('Custom'),
        matching: find.byWidgetPredicate((w) => w is CheckedPopupMenuItem),
      ),
    );
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('Quality'));
    await t.tap(find.text('Quality'));
    await t.pumpAndSettle();
    await t.tap(find.text('120 FPS'));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('HiDPI'));
    await t.pumpAndSettle();
    await t.tap(find.text('HiDPI'));
    await t.pumpAndSettle();
    await t.pump(const Duration(milliseconds: 700));
    await binding.takeScreenshot('custom');
    await t.ensureVisible(find.text('Start live desktop'));
    await t.tap(find.text('Start live desktop'));
    await t.pumpAndSettle();
    expect(opened, ['1920 × 1080, false, 120, false']);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets(
    'live viewer over loopback with native HEVC and gesture control',
    (t) async {
      final packet = base64Decode(encoded);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.listen((_) {});
        socket.add('{"stream":"sim","input":2,"chords":true}');
        socket.add(packet);
      });
      final events = <Map<String, Object?>>[];
      await t.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: motifTheme(Brightness.light),
          home: DesktopView(
            target: const CaptureTarget(
              id: 'display:1',
              name: 'Mac · Simulator',
              width: 1920,
              height: 1080,
            ),
            open: (_) async => DesktopConnection(
              WebSocketChannel.connect(
                Uri.parse('ws://127.0.0.1:${server.port}/desktop'),
              ),
              (op) {
                events.add(op);
                return true;
              },
            ),
          ),
        ),
      );
      for (
        var i = 0;
        i < 80 && events.isEmpty && find.text('Reconnect').evaluate().isEmpty;
        i++
      ) {
        await t.pump(const Duration(milliseconds: 100));
      }
      debugPrint(
        'VIEW: ${t.widgetList<Text>(find.byType(Text)).map((e) => e.data)}',
      );
      expect(events.firstOrNull?['seq'], 1);
      final surface = find.byType(DesktopSurface);
      expect(find.byType(AppBar), findsNothing);
      await t.pump(const Duration(milliseconds: 900));
      await t.pumpAndSettle();
      final viewport = t.view.physicalSize / t.view.devicePixelRatio;
      Rect safeRect() {
        final size = t.view.physicalSize / t.view.devicePixelRatio;
        return EdgeInsets.fromViewPadding(
          t.view.viewPadding,
          t.view.devicePixelRatio,
        ).deflateRect(Offset.zero & size);
      }

      final safe = safeRect();
      expect(
        safe.width < viewport.width || safe.height < viewport.height,
        isTrue,
      );
      expect(t.getRect(surface), safe);
      final frameWidth = packet[4] * 256 + packet[5];
      final frameHeight = packet[6] * 256 + packet[7];
      expect(viewport.width > viewport.height, frameWidth > frameHeight);
      final texture = t.getRect(find.byType(Texture));
      expect(texture.center, offsetMoreOrLessEquals(safe.center, epsilon: .01));
      expect(texture.width, lessThanOrEqualTo(safe.width + .01));
      expect(texture.height, lessThanOrEqualTo(safe.height + .01));
      expect(
        texture.width / texture.height,
        closeTo(frameWidth / frameHeight, .0001),
      );
      expect(
        texture.width >= safe.width - .01 ||
            texture.height >= safe.height - .01,
        isTrue,
      );
      // Idle decoder ACKs may arrive between any two pointer events.
      Map<String, Object?> lastInput() =>
          events.lastWhere((e) => e['op'] != 'ack');
      await t.pump(const Duration(milliseconds: 800));
      await binding.takeScreenshot('safe-area');
      final center = t.getCenter(surface);
      await t.tapAt(center);
      await t.pump();
      expect(lastInput()['op'], 'tap');
      final swipe = await t.startGesture(center);
      await swipe.moveBy(const Offset(0, -20));
      await swipe.up();
      await t.pump();
      expect(lastInput()['dy'], -50);
      final button = find.byTooltip('Desktop controls');
      if (button.evaluate().isNotEmpty) {
        final before = t.getCenter(button);
        await t.drag(button, const Offset(0, 56));
        await t.pumpAndSettle();
        expect(t.getCenter(button).dy, greaterThan(before.dy));
        await t.tap(button);
        await t.pumpAndSettle();
        expect(find.byTooltip('Disconnect'), findsOneWidget);
        final icon = t.element(find.byIcon(Icons.close));
        expect(IconTheme.of(icon).color, Colors.white);
        expect(IconTheme.of(icon).size, 26);
      } else {
        expect(find.byTooltip('Shortcuts'), findsOneWidget);
        expect(find.byTooltip('More controls'), findsOneWidget);
        expect(
          t
              .getRect(find.byTooltip('Show keyboard'))
              .overlaps(t.getRect(surface)),
          isFalse,
        );
      }
      await binding.takeScreenshot('controls');
      await t.tap(find.byTooltip('Switch to trackpad'));
      await t.pumpAndSettle();
      final finger = await t.startGesture(center);
      await finger.moveBy(const Offset(22, 0));
      await finger.up();
      await t.pump();
      expect(
        events.where((e) => e['op'] == 'move').single['x'] as double,
        greaterThan(.5),
      );
      final held = await t.startGesture(center);
      await t.pump(const Duration(milliseconds: 450));
      await held.moveBy(const Offset(12, 10));
      await held.up();
      await t.pump();
      final a = await t.startGesture(center - const Offset(50, 0), pointer: 31);
      final b = await t.startGesture(center + const Offset(50, 0), pointer: 32);
      await a.up();
      await b.up();
      await t.pump();
      final scrollA = await t.startGesture(
        center - const Offset(50, 0),
        pointer: 35,
      );
      final scrollB = await t.startGesture(
        center + const Offset(50, 0),
        pointer: 36,
      );
      await scrollA.moveBy(const Offset(0, 20));
      await scrollB.moveBy(const Offset(0, 20));
      await scrollA.up();
      await scrollB.up();
      await t.pump();
      expect(lastInput()['dy'], 50);
      final l = await t.startGesture(center - const Offset(50, 0), pointer: 33);
      final r = await t.startGesture(center + const Offset(50, 0), pointer: 34);
      await l.moveBy(const Offset(-50, 0));
      await r.moveBy(const Offset(50, 0));
      await l.up();
      await r.up();
      await t.pumpAndSettle();
      expect(find.textContaining('Fit'), findsOneWidget);
      await t.pump(const Duration(seconds: 1));
      await binding.takeScreenshot('zoom');
      await t.tap(find.textContaining('Fit'));
      await t.pumpAndSettle();
      expect(find.textContaining('Fit'), findsNothing);
      if (button.evaluate().isNotEmpty) await t.tap(button);
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Show keyboard'));
      await t.pump(const Duration(milliseconds: 700));
      expect(find.byType(TextField), findsNothing);
      expect(find.text('Esc'), findsNothing);
      expect(t.getSize(find.byType(DesktopKeyboard)).width, viewport.width);
      expect(
        t.getSize(find.byType(DesktopKeyboard)).height,
        44 + t.view.padding.bottom / t.view.devicePixelRatio,
      );
      expect(
        t.getRect(find.byTooltip('关闭键盘')).right,
        lessThanOrEqualTo(safe.right),
      );
      await t.enterText(find.byType(EditableText), '你好');
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      await binding.takeScreenshot('keyboard');
      final controls = events.where((e) => e['op'] != 'ack').toList();
      debugPrint('CONTROLS: $controls');
      expect(controls.map((e) => e['op']), [
        'tap',
        'scroll',
        'move',
        'down',
        'drag',
        'up',
        'right',
        'scroll',
        'text',
      ]);
      expect(controls.last['text'], '你好');
      await t.tap(find.text('电脑键盘'));
      await t.pumpAndSettle();
      await t.pump(const Duration(milliseconds: 700));
      expect(find.byType(EditableText), findsNothing);
      await t.tap(find.text('⌘'));
      await t.pump(const Duration(milliseconds: 800));
      final panel = t.getRect(find.byType(DesktopKeyboard));
      expect(panel.width, viewport.width);
      expect(panel.bottom, viewport.height);
      expect(
        t.getRect(find.byType(PageView)).left,
        greaterThanOrEqualTo(safe.left),
      );
      expect(
        t.getRect(find.byType(PageView)).bottom,
        lessThanOrEqualTo(safe.bottom),
      );
      await binding.takeScreenshot('computer-keyboard');
      await t.tap(find.text('C'));
      await t.pump();
      expect(lastInput()['modifiers'], 1);
      expect(lastInput()['key'], 'c');
      await t.tap(find.text('输入法'));
      await t.pumpAndSettle();
      await t.pump(const Duration(milliseconds: 500));
      expect(find.byType(EditableText), findsOneWidget);
      await t.tap(find.byTooltip('关闭键盘'));
      await t.pumpAndSettle();
      expect(find.byType(EditableText), findsNothing);
      // Emulate a later handset rotation and check that the session stays put.
      final desktopAspect = t.widget<DesktopSurface>(surface).aspect;
      try {
        await SystemChrome.setPreferredOrientations([
          frameWidth > frameHeight
              ? DeviceOrientation.portraitUp
              : DeviceOrientation.landscapeLeft,
        ]);
        await t.pump(const Duration(milliseconds: 900));
        await t.pumpAndSettle();
        expect(t.view.physicalSize.aspectRatio > 1, frameWidth < frameHeight);
        expect(t.widget<DesktopSurface>(surface).aspect, desktopAspect);
        final portraitTexture = t.getRect(find.byType(Texture));
        expect(
          safeRect().inflate(.01).contains(portraitTexture.topLeft),
          isTrue,
        );
        expect(
          safeRect().inflate(.01).contains(portraitTexture.bottomRight),
          isTrue,
        );
        expect(events.where((event) => event['op'] == 'orientation'), isEmpty);
      } finally {
        await SystemChrome.setPreferredOrientations([]);
      }
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump();
      expect(events.last['op'], 'stop');
    },
    skip: encoded.isEmpty,
  );
}
