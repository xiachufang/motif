import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:motif/motif/ui/screens/desktop_surface.dart';
import 'package:motif/motif/net/desktop_cursor.dart';
import 'package:motif/motif/ui/screens/desktop_keyboard.dart';

void main() {
  final events = <Map<String, Object?>>[];
  void send(String op, Map<String, Object?> args) =>
      events.add({'op': op, ...args});
  setUp(events.clear);
  Future<void> surface(
    WidgetTester tester, {
    bool trackpad = false,
    bool fill = false,
    double? preferredWidth,
    DesktopCursor? cursor,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DesktopSurface(
            aspect: 2,
            fill: fill,
            preferredWidth: preferredWidth,
            cursor: cursor,
            trackpad: trackpad,
            enhanced: true,
            send: (op, args) {
              cursor?.nextInput();
              send(op, args);
            },
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
  }

  testWidgets('keyboard clips the canvas, follows AX and respects manual pan', (
    t,
  ) async {
    final cursor = DesktopCursor();
    const key = ValueKey('video');
    final video = find.byKey(key);
    Future<void> layout(double height) => t.pumpWidget(
      MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 400,
            height: height,
            child: DesktopSurface(
              canvasHeight: height == 600 ? null : 600,
              aspect: 2 / 3,
              trackpad: false,
              enhanced: true,
              cursor: cursor,
              send: (op, args) {
                cursor.nextInput();
                send(op, args);
              },
              child: const SizedBox.expand(key: key),
            ),
          ),
        ),
      ),
    );
    void focus(double y, {int input = 1}) => cursor.receive({
      'input': input,
      'visible': false,
      'x': 0,
      'y': 0,
      'caret': [y - .03, y],
    });
    await layout(600);
    final original = t.getRect(video);
    await t.tapAt(const Offset(200, 540));
    await layout(300);
    expect(t.getRect(video), original.translate(0, -272));
    focus(.6, input: 0);
    await t.pump();
    expect(t.getRect(video).top, -272);
    focus(.99);
    await t.pump();
    expect(t.getRect(video).top, closeTo(-326, 0.01));
    await layout(400);
    expect(t.getRect(video).top, closeTo(-226, 0.01));
    focus(.8);
    await t.pump();
    expect(t.getRect(video).top, closeTo(-226, 0.01));
    final a = await t.startGesture(const Offset(100, 150), pointer: 10);
    final b = await t.startGesture(const Offset(300, 150), pointer: 11);
    await a.moveBy(const Offset(0, 50));
    await b.moveBy(const Offset(0, 50));
    await a.up();
    await b.up();
    await t.pump();
    expect(t.getRect(video).top, closeTo(-176, .01));
    focus(.98);
    await t.pump();
    expect(t.getRect(video).top, closeTo(-176, .01));
    expect(events.single['op'], 'tap');
    await t.tapAt(const Offset(200, 364));
    await t.pump();
    expect(events.last['y'], closeTo(.9, .001));
    focus(.96, input: 2);
    await t.pump();
    expect(t.getRect(video).top, closeTo(-208, .01));
    await layout(600);
    expect(t.getRect(video), original);
    await t.tapAt(const Offset(200, 100));
    await layout(300);
    expect(t.getRect(video), original);
  });

  testWidgets('only trackpad mode displays the remote pointer', (t) async {
    final cursor = DesktopCursor();
    final arrow = find.byKey(const ValueKey('desktop-pointer'));
    await surface(t, cursor: cursor);
    cursor.receive({'input': 0, 'visible': true, 'x': .25, 'y': .5});
    await t.pump();
    expect(arrow, findsNothing);
    await surface(t, cursor: cursor, trackpad: true);
    expect(arrow, findsOneWidget);
    await surface(t, cursor: cursor);
    expect(arrow, findsNothing);
    final touch = await t.startGesture(const Offset(120, 280));
    await t.pump(const Duration(milliseconds: 400));
    await touch.moveBy(const Offset(20, 0));
    await t.pump();
    expect(arrow, findsNothing);
    await touch.up();
    await t.pump();
    expect(arrow, findsNothing);
    expect(events.last['op'], 'up');
  });

  testWidgets(
    'client pointer projects host coordinates, moves locally and hides off display',
    (t) async {
      final cursor = DesktopCursor();
      await surface(t, trackpad: true, preferredWidth: 1000, cursor: cursor);
      final arrow = find.byKey(const ValueKey('desktop-pointer'));
      expect(arrow, findsNothing);
      cursor.receive({'input': 0, 'visible': true, 'x': .25, 'y': .5});
      await t.pump();
      expect(t.getTopLeft(arrow), const Offset(148, 298));
      final drag = await t.startGesture(const Offset(120, 280));
      await drag.moveBy(const Offset(16, 0));
      await t.pump();
      expect(t.getTopLeft(arrow).dx, greaterThan(148));
      cursor.receive({'input': 1, 'visible': true, 'x': .3, 'y': .5});
      await drag.up();
      await t.pump();
      expect(t.getTopLeft(arrow), const Offset(198, 298));
      cursor.receive({'input': 1, 'visible': false, 'x': 0, 'y': 0});
      await t.pump();
      expect(arrow, findsNothing);
    },
  );

  test('cursor caches the last sprite and rejects outdated positions', () {
    final cursor = DesktopCursor();
    cursor.receive({
      'input': 0,
      'visible': true,
      'x': .2,
      'y': .5,
      'shape': 1,
      'size': [16, 20, 3, 4],
      'png': 'AQID',
    });
    final sprite = cursor.png;
    expect(sprite, [1, 2, 3]);
    expect(cursor.hotspot, const Offset(3, 4));
    cursor.nextInput();
    cursor.receive({'input': 0, 'visible': true, 'x': .8, 'y': .6});
    expect(cursor.position, const Offset(.2, .5));
    cursor.receive({'input': 1, 'visible': true, 'x': .5, 'y': .4});
    expect(cursor.png, same(sprite));
    expect(cursor.position, const Offset(.5, .4));
  });

  testWidgets(
    'point-based zoom preserves touch mapping and can be restored after Fit',
    (t) async {
      await surface(t, preferredWidth: 1000);
      await t.tapAt(const Offset(100, 300));
      expect(events.single['x'], closeTo(.2, .001));
      await t.tap(find.text('Fit'));
      await t.pumpAndSettle();
      await t.tapAt(const Offset(100, 300));
      expect(events.last['x'], closeTo(.125, .001));
      await t.tap(find.text('Text size'));
      await t.pumpAndSettle();
      await t.tapAt(const Offset(100, 300));
      expect(events.last['x'], closeTo(.2, .001));
    },
  );
  testWidgets(
    'fill crops symmetrically, keeps input aligned and switches to fit',
    (t) async {
      await surface(t, fill: true);
      await t.tapAt(const Offset(100, 150));
      expect(events.single['x'], closeTo(.25, .001));
      expect(events.single['y'], closeTo(.25, .001));
      await t.tap(find.textContaining('Fit'));
      await t.pumpAndSettle();
      await t.tapAt(const Offset(100, 150));
      expect(events.last['x'], closeTo(.125, .001));
      await t.tap(find.text('Fill'));
      await t.pumpAndSettle();
      await t.tapAt(const Offset(100, 150));
      expect(events.last['x'], closeTo(.25, .001));
    },
  );
  testWidgets(
    'fit ignores bars, tap has no double-click delay, swipe scrolls',
    (t) async {
      await surface(t);
      await t.tapAt(const Offset(400, 40));
      expect(events, isEmpty);
      await t.tapAt(const Offset(400, 300));
      expect(events.single, {'op': 'tap', 'x': .5, 'y': .5});
      final finger = await t.startGesture(const Offset(200, 300));
      await finger.moveBy(const Offset(0, -12));
      await finger.moveBy(const Offset(0, -10));
      await finger.up();
      expect(events.last['dy'], -55);
      expect(events.length, 2);
    },
  );
  testWidgets('trackpad aims relatively, two fingers right click once', (
    t,
  ) async {
    await surface(t, trackpad: true);
    final a = await t.startGesture(const Offset(30, 30));
    await a.moveBy(const Offset(10, 0));
    await a.up();
    expect(events.single['op'], 'move');
    final x = events.single['x'] as double;
    expect(x, greaterThan(.5));
    final b = await t.startGesture(const Offset(80, 100), pointer: 2);
    final c = await t.startGesture(const Offset(160, 100), pointer: 3);
    await b.up();
    await c.up();
    expect(events.last, {'op': 'right', 'x': x, 'y': .5});
    expect(events.length, 2);
  });
  testWidgets('drag cancellation releases button and flushes final motion', (
    t,
  ) async {
    await surface(t);
    final f = await t.startGesture(const Offset(400, 300));
    await t.pump(const Duration(milliseconds: 420));
    await f.moveBy(const Offset(20, 0));
    await f.cancel();
    expect(events.map((e) => e['op']), ['down', 'drag', 'up']);
    expect(events.last['x'], .525);
  });
  testWidgets('pinch stays local and maps taps to the zoomed display', (
    t,
  ) async {
    await surface(t);
    final a = await t.startGesture(const Offset(300, 300), pointer: 1);
    final b = await t.startGesture(const Offset(500, 300), pointer: 2);
    await a.moveBy(const Offset(-100, 0));
    await b.moveBy(const Offset(100, 0));
    await a.up();
    await b.up();
    await t.pump();
    expect(events, isEmpty);
    await t.tapAt(const Offset(600, 300));
    expect(events.single['x'], .625);
    await t.tap(find.textContaining('Fit'));
    await t.pump();
    await t.tapAt(const Offset(600, 300));
    expect(events.last['x'], .75);
  });
  testWidgets('IME waits for commit, backspace and shortcuts are separate', (
    t,
  ) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: DesktopKeyboard(send: send, enhanced: true)),
      ),
    );
    await t.pump();
    await t.showKeyboard(find.byType(EditableText));
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'ni',
        composing: TextRange(start: 0, end: 2),
        selection: TextSelection.collapsed(offset: 2),
      ),
    );
    await t.pump();
    expect(events, isEmpty);
    await t.enterText(find.byType(EditableText), '你');
    expect(events.single, {'op': 'text', 'text': '你'});
    await t.enterText(find.byType(EditableText), '');
    expect(events.last['op'], 'backspace');
    await t.tap(find.text('电脑键盘'));
    await t.pumpAndSettle();
    await t.tap(find.text('⌘ C'));
    expect(events.last, {'op': 'key', 'key': 'copy'});
    await t.tap(find.text('输入法'));
    await t.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(t.getSize(find.byType(DesktopKeyboard)).height, 44);
    await t.testTextInput.receiveAction(TextInputAction.done);
    expect(events.last['op'], 'enter');
    await t.enterText(find.byType(EditableText), '1234567890123456789😀');
    expect(events.length, 6);
    expect(events.last['text'], '😀');
  });

  testWidgets(
    'computer chords are atomic, sticky only on request and clear across mode changes',
    (t) async {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopKeyboard(send: send, enhanced: true, chords: true),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.showKeyboard(find.byType(EditableText));
      t.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'ni',
          composing: TextRange(start: 0, end: 2),
        ),
      );
      await t.pump();
      await t.tap(find.text('电脑键盘'));
      await t.pumpAndSettle();
      expect(events, isEmpty);
      expect(find.byType(EditableText), findsNothing);
      for (final label in [
        '⌘',
        'Shift',
        'Z',
        'C',
        '☐ 锁定',
        'Control',
        'A',
        'D',
      ]) {
        await t.tap(find.text(label));
        await t.pump();
      }
      expect(events, [
        {'op': 'key', 'key': 'z', 'modifiers': 3},
        {'op': 'key', 'key': 'c'},
        {'op': 'key', 'key': 'a', 'modifiers': 8},
        {'op': 'key', 'key': 'd', 'modifiers': 8},
      ]);
      await t.tap(find.text('输入法'));
      await t.pumpAndSettle();
      expect(t.testTextInput.isVisible, isTrue);
      await t.tap(find.text('电脑键盘'));
      await t.pumpAndSettle();
      await t.drag(find.byType(PageView), const Offset(-600, 0));
      await t.pumpAndSettle();
      await t.tap(find.text('←'));
      expect(events.last, {'op': 'key', 'key': 'left'});
    },
  );
}
