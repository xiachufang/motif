import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/services.dart' show MethodChannel, SystemChannels;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/motif/state/server/remote_desktop_controller.dart';
import 'package:motif/motif/net/desktop_connection.dart';
import 'package:motif/motif/models/motif_proto.dart';
import 'package:motif/motif/ui/screens/screen_capture_flow.dart';
import 'package:motif/motif/ui/theme/motif_theme.dart';

class _FakeDesktop implements RemoteDesktop {
  final opened = <String>[];
  final encoders = <String?>[];
  bool supportsEncoder = true;
  bool supportsQuality = true;
  @override
  bool supports(String name) => switch (name) {
    'desktop_encoder_v1' => supportsEncoder,
    'desktop_quality_v1' => supportsQuality,
    _ => true,
  };
  @override
  Future<void> close() async {}
  @override
  VirtualDesktopOpener get virtualDisplay =>
      (w, h, retina, fps, {required mirror, required encoder}) async {
        encoders.add(encoder?.name);
        opened.add('$w,$h,$retina,$fps,$mirror');
        throw StateError('offline');
      };
  @override
  DisplayStreamOpener get display =>
      (display, {required fps, required encoder}) async {
        encoders.add(encoder?.name);
        opened.add('$display,$fps');
        throw StateError('offline');
      };
  @override
  Future<CaptureTargetsResult> captureTargets() async =>
      CaptureTargetsResult.fromJson({
        'available': true,
        'displays': [
          {
            'id': 'display:1',
            'name': 'Main display',
            'width': 1920,
            'height': 1080,
            'primary': true,
          },
        ],
      });
}

void main() {
  testWidgets(
    'small landscape sheet filters unavailable modes without overwriting preferences',
    (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      t.view.physicalSize = const Size(680, 320);
      t.view.devicePixelRatio = 1;
      try {
        SharedPreferences.setMockInitialValues({
          'desktop.encoder.mac-1': 'quality',
        });
        final desktop = _FakeDesktop()..supportsQuality = false;
        await t.pumpWidget(
          MaterialApp(
            theme: motifTheme(Brightness.light),
            home: const Scaffold(body: Text('home')),
          ),
        );
        showRemoteDesktop(
          t.element(find.text('home')),
          desktop,
          serverId: 'mac-1',
        );
        await t.pumpAndSettle();
        await t.tap(find.byTooltip('Display settings'));
        await t.pumpAndSettle();
        expect(find.text('TailVision · Quality'), findsNothing);
        expect(find.text('TailVision · Bitrate'), findsOneWidget);
        await t.tap(find.text('Done'));
        await t.pumpAndSettle();
        expect(find.text('HEVC encoding'), findsNothing);
        expect(
          (await SharedPreferences.getInstance()).getString(
            'desktop.encoder.mac-1',
          ),
          'quality',
        );
      } finally {
        t.view.resetPhysicalSize();
        t.view.resetDevicePixelRatio();
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'virtual display fits iPhone, checks limits and remembers a custom mode',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      tester.view.physicalSize = const Size(1320, 2868);
      tester.view.devicePixelRatio = 3;
      tester.view.viewPadding = const FakeViewPadding(top: 186, bottom: 102);
      SharedPreferences.setMockInitialValues({});
      try {
        final desktop = _FakeDesktop();
        final methods = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('motif/desktop'),
          (call) async {
            methods.add(call.method);
            return call.method == 'open' ? 42 : null;
          },
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: motifTheme(Brightness.dark),
            home: const Scaffold(body: Text('home')),
          ),
        );
        showRemoteDesktop(
          tester.element(find.text('home')),
          desktop,
          serverId: 'mac-1',
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Display settings'));
        await tester.pumpAndSettle();
        expect(find.text('TailVision · Auto'), findsNothing);
        await tester.tap(find.text('Original HEVC'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Done'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Virtual display'));
        await tester.pumpAndSettle();
        Future<void> tap(String text) async {
          final target = find.text(text);
          await tester.ensureVisible(target);
          await tester.pumpAndSettle();
          await tester.tap(target);
          await tester.pumpAndSettle();
        }

        Future<void> preset(String label) async {
          await tap('Desktop size');
          await tester.tap(
            find.ancestor(
              of: find.text(label),
              matching: find.byWidgetPredicate(
                (element) => element is CheckedPopupMenuItem,
              ),
            ),
          );
          await tester.pumpAndSettle();
        }

        expect(find.textContaining('Windows may move'), findsOneWidget);
        expect(find.text('120 FPS'), findsNothing);
        await tap('Quality');
        expect(find.text('Original HEVC'), findsOneWidget);
        await tap('TailVision · Quality');
        expect(find.text('TailVision · Quality'), findsOneWidget);
        expect(
          (await SharedPreferences.getInstance()).getString(
            'desktop.encoder.mac-1',
          ),
          'quality',
        );
        await tap('120 FPS');
        await tap('HiDPI');
        expect(find.text('1080 × 2110'), findsOneWidget);
        expect(find.text('540 × 1055 points'), findsOneWidget);
        await tap('HiDPI');
        await tap('Quality');
        expect(find.text('440 × 860'), findsOneWidget);
        for (final (label, size) in [
          ('Larger text', '400 × 782'),
          ('Compact', '518 × 1012'),
          ('More space', '628 × 1228'),
          ('Standard', '440 × 860'),
        ]) {
          await preset(label);
          expect(find.text(size), findsOneWidget);
        }
        await tester.tap(find.text('Start live desktop'));
        await tester.pumpAndSettle();
        expect(desktop.opened, ['440,860,false,120,true']);
        expect(desktop.encoders, ['quality']);
        desktop.opened.clear();
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Virtual display'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Extend'));
        await tester.pumpAndSettle();
        expect(
          find.textContaining('main display stays unchanged'),
          findsOneWidget,
        );
        await tester.tap(find.text('Landscape'));
        await tester.pumpAndSettle();
        expect(find.text('938 × 480'), findsOneWidget);
        methods.clear();
        await tap('Start live desktop');
        expect(desktop.opened, ['938,480,false,120,false']);
        expect(methods, isNot(contains('orientOnce')));
        desktop.opened.clear();
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tap('Virtual display');
        tester.view.physicalSize = const Size(2868, 1320);
        tester.view.viewPadding = const FakeViewPadding(
          left: 186,
          right: 186,
          bottom: 60,
        );
        await tester.pumpAndSettle();
        expect(find.text('950 × 480'), findsOneWidget);
        await tap('Quality');
        await tap('HiDPI');
        expect(find.text('2140 × 1080'), findsOneWidget);
        await tester.tap(find.text('Start live desktop'));
        await tester.pumpAndSettle();
        expect(desktop.opened, ['2140,1080,true,120,false']);
        desktop.opened.clear();
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tap('Virtual display');
        expect(find.text('120 FPS · HiDPI'), findsOneWidget);
        tester.view.physicalSize = const Size(1320, 2868);
        tester.view.viewPadding = const FakeViewPadding(top: 186, bottom: 102);
        await tester.pumpAndSettle();
        await preset('Custom');
        await tap('Quality');
        await tester.ensureVisible(find.text('Portrait'));
        await tester.tap(find.text('Portrait'));
        await tester.pumpAndSettle();
        expect(find.textContaining('1080 × 1920 points'), findsNothing);
        expect(find.text('1080 × 1920'), findsOneWidget);
        await tester.tap(find.text('Landscape'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).first, '2001');
        await tester.pump();
        final start = find.widgetWithText(FilledButton, 'Start live desktop');
        expect(tester.widget<FilledButton>(start).onPressed, isNull);
        await tester.enterText(find.byType(TextField).first, '1600');
        await tester.enterText(find.byType(TextField).last, '900');
        await tester.pump();
        expect(
          tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
          isFalse,
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(start);
        await tester.tap(start);
        await tester.pumpAndSettle();
        expect(desktop.opened, ['1600,900,false,120,false']);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Virtual display'));
        await tester.pumpAndSettle();
        expect(find.text('1600 × 900'), findsOneWidget);
        expect(
          find.textContaining('main display stays unchanged'),
          findsOneWidget,
        );
      } finally {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.view.resetViewPadding();
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
  for (final (platform, useMenu) in [
    (TargetPlatform.iOS, true),
    (TargetPlatform.iOS, false),
    (TargetPlatform.android, true),
    (TargetPlatform.android, false),
    (TargetPlatform.macOS, true),
    (TargetPlatform.macOS, false),
  ]) {
    testWidgets(
      'useMenu=$useMenu $platform Live opens the display and releases its texture on connection failure',
      (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        try {
          SharedPreferences.setMockInitialValues({
            'desktop.encoder.mac-1': 'auto',
          });
          final desktop = _FakeDesktop()..supportsEncoder = useMenu;
          final methods = <String>[];
          final locks = <Object?>[];
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            (call) async {
              if (call.method == 'SystemChrome.setPreferredOrientations') {
                locks.add(call.arguments);
              }
              return null;
            },
          );
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            const MethodChannel('motif/desktop'),
            (call) async {
              methods.add(call.method);
              return call.method == 'open' ? 42 : null;
            },
          );
          await tester.pumpWidget(
            MaterialApp(
              theme: motifTheme(Brightness.dark),
              home: const Scaffold(body: Text('home')),
            ),
          );
          showRemoteDesktop(
            tester.element(find.text('home')),
            desktop,
            serverId: 'mac-1',
          );
          await tester.pumpAndSettle();
          expect(locks, isEmpty);
          expect(find.text('Virtual display'), findsOneWidget);
          expect(find.text('Windows'), findsNothing);
          expect(find.text('Live'), findsNothing);
          expect(find.byTooltip('Display settings'), findsOneWidget);
          expect(find.text('HEVC encoding'), findsNothing);
          expect(
            (await SharedPreferences.getInstance()).getString(
              'desktop.encoder.mac-1',
            ),
            'bitrate',
          );
          await tester.tap(find.byTooltip('Display settings'));
          await tester.pumpAndSettle();
          expect(find.text('Frame rate limit'), findsOneWidget);
          expect(
            find.text('HEVC encoding'),
            useMenu ? findsOneWidget : findsNothing,
          );
          if (useMenu) {
            expect(find.text('TailVision · Bitrate'), findsOneWidget);
            expect(find.byIcon(Icons.check_circle), findsOneWidget);
            await tester.tap(find.text('Original HEVC'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('30 FPS'));
            await tester.pumpAndSettle();
          }
          await tester.tap(find.text('Done'));
          await tester.pumpAndSettle();
          expect(
            find.text(useMenu ? '30 FPS · Original' : '60 FPS'),
            findsOneWidget,
          );
          await tester.tap(find.text('Main display'));
          await tester.pumpAndSettle();
          expect(desktop.opened, [useMenu ? 'display:1,30' : 'display:1,60']);
          expect(desktop.encoders, [useMenu ? 'original' : null]);
          expect(methods, ['open', 'close']);
          await tester.tap(find.text('Reconnect'));
          await tester.pumpAndSettle();
          expect(methods, ['open', 'close', 'open', 'close']);
          expect(locks, isEmpty);
          await tester.pageBack();
          await tester.pumpAndSettle();
          await tester.pageBack();
          await tester.pumpAndSettle();
          expect(locks, isEmpty);
          if (useMenu) {
            for (final id in ['mac-1', 'mac-2']) {
              showRemoteDesktop(
                tester.element(find.text('home')),
                desktop,
                serverId: id,
              );
              await tester.pumpAndSettle();
              expect(
                find.text(
                  id == 'mac-1' ? '30 FPS · Original' : '30 FPS · Bitrate',
                ),
                findsOneWidget,
              );
              await tester.pageBack();
              await tester.pumpAndSettle();
            }
          }
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  }
}
