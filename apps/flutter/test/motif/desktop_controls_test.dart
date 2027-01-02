import 'dart:async';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/motif/models/motif_proto.dart';
import 'package:motif/motif/net/desktop_connection.dart';
import 'package:motif/motif/ui/screens/desktop_view.dart';
import 'package:motif/motif/ui/screens/desktop_surface.dart';
import 'package:motif/motif/ui/theme/motif_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class _Socket extends Fake implements WebSocketChannel {
  final input = StreamController<Object?>();
  @override
  Stream<Object?> get stream => input.stream;
  @override
  final sink = _Sink();
}

class _Sink extends Fake implements WebSocketSink {
  @override
  Future<void> close([int? closeCode, String? closeReason]) async {}
}

void main() {
  testWidgets(
    'keyboard follows only the latest local tap and confirmed editable focus',
    (t) async {
      SharedPreferences.setMockInitialValues({});
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      const channel = MethodChannel('motif/desktop');
      final messenger = t.binding.defaultBinaryMessenger;
      var external = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'open') return 1;
        if (call.method == 'hardwareKeyboard') return external;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final socket = _Socket();
      final events = <Map<String, Object?>>[];
      final link = DesktopConnection(socket, (m) {
        events.add(m);
        return true;
      });
      await t.pumpWidget(
        MaterialApp(
          home: DesktopView(
            target: const CaptureTarget(
              id: 'display:4',
              name: 'Test',
              width: 1280,
              height: 720,
            ),
            open: (_) async => link,
          ),
        ),
      );
      socket.input.add(
        '{"stream":"s","input":2,"caret":true,"keyboardFocus":true}',
      );
      socket.input.add([0, 0, 0, 1, 5, 0, 2, 208, 1, 0]);
      await t.pumpAndSettle();
      final close = find.byTooltip('关闭键盘');
      Future<int> tap() async {
        await t.tap(find.byType(DesktopSurface));
        await t.pump();
        return events.lastWhere((e) => e['op'] == 'tap')['pointer'] as int;
      }

      Future<void> focus(int input, bool? editable) async {
        link.receiveCursor(
          '{"stream":"s","input":$input,"visible":false,"x":0,"y":0,"editable":$editable}',
        );
        await t.pumpAndSettle();
      }

      await focus(0, true);
      expect(close, findsNothing);
      final first = await tap();
      final second = await tap();
      await focus(first, true);
      expect(close, findsNothing);
      await focus(second, true);
      expect(close, findsOneWidget);
      await t.tap(close);
      await t.pumpAndSettle();
      await focus(second, true);
      expect(close, findsNothing);
      await focus(await tap(), true);
      expect(close, findsOneWidget);
      final next = await tap();
      await focus(next, false);
      await focus(next, true);
      await t.pump(const Duration(milliseconds: 300));
      expect(close, findsOneWidget);
      await focus(await tap(), null);
      await t.pump(const Duration(seconds: 2));
      expect(close, findsOneWidget);
      await focus(await tap(), false);
      await t.pump(const Duration(milliseconds: 300));
      await t.pumpAndSettle();
      expect(close, findsNothing);
      external = true;
      await focus(await tap(), true);
      expect(close, findsNothing);
      external = false;
      final late = await tap();
      await t.pump(const Duration(seconds: 2));
      await focus(late, true);
      expect(close, findsNothing);
      expect(
        events.lastWhere((event) => event['op'] == 'cursor')['caret'],
        false,
      );
      await t.tap(find.byTooltip('Desktop controls'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Desktop gestures'));
      await t.pumpAndSettle();
      await t.tap(find.text('Auto-show keyboard'));
      await t.pumpAndSettle();
      await t.tap(find.text('Done'));
      await t.pumpAndSettle();
      await focus(await tap(), true);
      expect(close, findsNothing);
      expect(
        (await SharedPreferences.getInstance()).getBool('desktop.autoKeyboard'),
        false,
      );
      await t.pumpWidget(const SizedBox.shrink());
      unawaited(socket.input.close());
    },
  );

  test('view-only streams acknowledge frames but cannot send input', () async {
    final socket = _Socket();
    final ops = <Object?>[];
    final link = DesktopConnection(socket, (m) {
      ops.add(m['op']);
      return true;
    });
    socket.input.add('{"stream":"view","input":2,"viewOnly":true}');
    socket.input.add([0, 0, 0, 1, 5, 0, 2, 208, 1, 0]);
    socket.input.add([0, 0, 0, 2, 5, 0, 2, 208, 0, 0]);
    var decoded = 0;
    await expectLater(
      link.run((_) async {
        expect(link.viewOnly, isTrue);
        expect(link.send('tap'), isFalse);
        expect(link.send('text'), isFalse);
        if (++decoded == 2) unawaited(socket.input.close());
      }),
      throwsA(isA<DesktopDisconnected>()),
    );
    expect(ops, ['ack', 'ack', 'stop']);
  });

  testWidgets(
    'background releases texture, resume and video loss use fresh links',
    (t) async {
      const channel = MethodChannel('motif/desktop');
      final messenger = t.binding.defaultBinaryMessenger;
      final released = <int>[];
      int next = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'open') return ++next;
        if (call.method == 'close') released.add(call.arguments['id'] as int);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final sockets = <_Socket>[];
      final stopped = <int>[];
      await t.pumpWidget(
        MaterialApp(
          home: DesktopView(
            target: const CaptureTarget(
              id: 'display:4',
              name: 'Test',
              width: 1280,
              height: 720,
            ),
            open: (_) async {
              final socket = _Socket();
              sockets.add(socket);
              final id = sockets.length;
              socket.input.add('{"stream":"s$id","input":2}');
              socket.input.add([0, 0, 0, 1, 5, 0, 2, 208, 1, 0]);
              return DesktopConnection(socket, (msg) {
                if (msg['op'] == 'stop') stopped.add(id);
                return true;
              });
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.byType(Texture), findsOneWidget);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      expect(stopped, [1]);
      expect(released, [1]);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(sockets, hasLength(2));
      unawaited(sockets.last.input.close());
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      await t.pumpAndSettle();
      expect(sockets, hasLength(3));
      expect(find.byType(Texture), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
      expect(released, [1, 2, 3]);
      expect(stopped, [1, 2, 3]);
      for (final socket in sockets) {
        unawaited(socket.input.close());
      }
    },
  );

  testWidgets('Mac viewer fits the frame and routes mouse, IME and shortcuts', (
    t,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final channel = const MethodChannel('motif/desktop');
    final messenger = t.binding.defaultBinaryMessenger;
    final methods = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      methods.add(call.method);
      return call.method == 'open' ? 42 : null;
    });
    final socket = _Socket();
    final sent = <Map<String, Object?>>[];
    try {
      await t.pumpWidget(
        MaterialApp(
          theme: motifTheme(Brightness.light),
          home: DesktopView(
            target: const CaptureTarget(
              id: 'display:1',
              name: 'Mac',
              width: 1920,
              height: 1080,
            ),
            open: (_) async => DesktopConnection(socket, (event) {
              sent.add(event);
              return true;
            }),
          ),
        ),
      );
      socket.input.add('{"stream":"test","input":2,"chords":true}');
      socket.input.add(Uint8List.fromList([0, 0, 0, 1, 7, 128, 4, 56, 1, 0]));
      await t.pumpAndSettle();
      expect(methods, ['open', 'frame']);
      final rect = t.getRect(find.byType(Texture));
      expect(rect.width / rect.height, closeTo(16 / 9, 0.001));
      expect(sent.single['op'], 'ack');
      await t.tapAt(rect.topCenter - const Offset(0, 5));
      expect(sent.length, 1);
      await t.tapAt(rect.center, kind: PointerDeviceKind.mouse);
      await t.pump();
      expect(sent.last, containsPair('op', 'tap'));
      expect(sent.last['x'], 0.5);
      expect(sent.last['y'], 0.5);
      await t.tapAt(
        rect.center,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      expect(sent.last['op'], 'right');
      final drag = await t.startGesture(
        rect.center,
        kind: PointerDeviceKind.mouse,
      );
      await drag.moveBy(const Offset(50, 10));
      await drag.up();
      expect(sent.skip(3).map((e) => e['op']), ['down', 'drag', 'up']);
      await t.sendEventToBinding(
        PointerScrollEvent(
          position: rect.center,
          scrollDelta: const Offset(4, -10),
        ),
      );
      await t.pump();
      expect(sent.last['op'], 'scroll');
      expect(sent.last['dy'], 10);
      await t.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyC);
      await t.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      expect(sent.last['key'], 'c');
      expect(sent.last['modifiers'], 1);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      expect(sent.last['key'], 'left');
      final before = sent.length;
      t.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'ni',
          composing: TextRange(start: 0, end: 2),
        ),
      );
      await t.pump();
      expect(sent.length, before);
      t.testTextInput.updateEditingValue(const TextEditingValue(text: '你'));
      await t.pump();
      expect(sent.last['text'], '你');
      await t.pumpWidget(const SizedBox.shrink());
      expect(methods, ['open', 'frame', 'close']);
      expect(sent.last['op'], 'stop');
    } finally {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
      await socket.input.close();
    }
  });

  for (final brightness in Brightness.values) {
    testWidgets(
      'landscape controls follow the clear edge without resizing the desktop $brightness',
      (t) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        try {
          t.view.devicePixelRatio = 1;
          t.view.physicalSize = const Size(956, 440);
          t.view.padding = t.view.viewPadding = const FakeViewPadding(
            left: 62,
            right: 62,
            bottom: 20,
          );
          final messenger = t.binding.defaultBinaryMessenger;
          final methods = <String>[];
          messenger.setMockMethodCallHandler(
            const MethodChannel('motif/desktop'),
            (call) async {
              methods.add(call.method);
              return call.method == 'open' ? 42 : null;
            },
          );
          late MockStreamHandlerEventSink edge;
          messenger.setMockStreamHandler(
            const EventChannel('motif/desktop/edge'),
            MockStreamHandler.inline(
              onListen: (_, events) {
                edge = events;
                edge.success('right');
              },
            ),
          );
          final socket = _Socket();
          final sent = <Map<String, Object?>>[];
          await t.pumpWidget(
            MaterialApp(
              theme: motifTheme(brightness),
              home: DesktopView(
                target: const CaptureTarget(
                  id: 'display:1',
                  name: 'Test',
                  width: 950,
                  height: 480,
                ),
                open: (_) async => DesktopConnection(socket, (event) {
                  sent.add(event);
                  return true;
                }),
              ),
            ),
          );
          socket.input.add('{"stream":"test","input":2,"caret":true}');
          socket.input.add(
            Uint8List.fromList([0, 0, 0, 1, 3, 182, 1, 224, 1, 0]),
          );
          await t.pumpAndSettle();
          final surface = find.byType(DesktopSurface);
          final keyboard = find.byTooltip('Show keyboard');
          final button = find.byTooltip('Desktop controls');
          expect(t.getRect(surface), const Rect.fromLTWH(62, 0, 832, 420));
          expect(button, findsNothing);
          expect(t.getRect(keyboard).left, greaterThanOrEqualTo(894));
          void checkIcon(IconData icon, [Color color = Colors.white]) {
            final text = t.widget<RichText>(
              find.descendant(
                of: find.byIcon(icon),
                matching: find.byType(RichText),
              ),
            );
            final style = text.text.style!;
            expect(style.fontSize, 26);
            expect(style.color, color);
          }

          checkIcon(Icons.keyboard_outlined);
          checkIcon(Icons.touch_app_outlined);
          checkIcon(Icons.keyboard_command_key);
          checkIcon(Icons.more_horiz);
          edge.success('left');
          await t.pumpAndSettle();
          expect(t.getRect(keyboard).right, lessThanOrEqualTo(62));
          expect(t.getRect(surface), const Rect.fromLTWH(62, 0, 832, 420));
          final video = find.byType(Texture);
          final original = t.getRect(video);
          await t.tapAt(original.bottomCenter - const Offset(0, 20));
          await t.pump();
          await t.tap(keyboard);
          await t.pumpAndSettle();
          t.view.viewInsets = const FakeViewPadding(bottom: 210);
          await t.pumpAndSettle();
          expect(sent.lastWhere((e) => e['op'] == 'cursor')['caret'], true);
          expect(t.getRect(video).size, original.size);
          expect(
            t.getRect(video).bottom - 20,
            closeTo(t.getRect(surface).bottom - 32, 0.1),
          );
          expect(button, findsOneWidget);
          expect(t.getRect(button).right, lessThanOrEqualTo(62));
          await t.tap(find.byTooltip('关闭键盘'));
          t.view.resetViewInsets();
          await t.pumpAndSettle();
          expect(sent.lastWhere((e) => e['op'] == 'cursor')['caret'], false);
          expect(t.getRect(video), original);
          expect(button, findsNothing);
          expect(t.getRect(keyboard).right, lessThanOrEqualTo(62));
          await t.tap(find.byTooltip('Switch to trackpad'));
          await t.pumpAndSettle();
          expect(find.byTooltip('Switch to touch'), findsOneWidget);
          checkIcon(Icons.mouse_outlined, Colors.lightBlueAccent);
          await t.tap(find.byTooltip('Shortcuts'));
          await t.pumpAndSettle();
          await t.tap(find.textContaining('Copy'));
          await t.pumpAndSettle();
          expect(sent.where((e) => e['op'] == 'key').single['key'], 'copy');
          t.view.padding = t.view.viewPadding = const FakeViewPadding(
            left: 40,
            right: 40,
            bottom: 20,
          );
          await t.pumpAndSettle();
          expect(button, findsOneWidget);
          expect(t.getRect(button).left, lessThan(40));
          await t.drag(button, const Offset(870, 0));
          await t.pumpAndSettle();
          expect(t.getRect(button).right, greaterThan(916));
          await t.drag(button, const Offset(0, 140));
          await t.pumpAndSettle();
          expect(t.getRect(button).right, lessThanOrEqualTo(916));
          t.view.physicalSize = const Size(440, 956);
          t.view.padding = t.view.viewPadding = const FakeViewPadding(
            top: 62,
            bottom: 34,
          );
          edge.success('portrait');
          await t.pumpAndSettle();
          expect(t.getRect(surface), const Rect.fromLTWH(0, 62, 440, 860));
          expect(methods, ['open', 'frame']);
          await t.tap(button);
          await t.pumpAndSettle();
          expect(find.byTooltip('Disconnect'), findsOneWidget);
          checkIcon(Icons.close);
          await t.pumpWidget(const SizedBox());
          await socket.input.close();
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  }
}
