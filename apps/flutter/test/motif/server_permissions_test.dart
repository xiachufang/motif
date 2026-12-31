import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/motif/platform/macos_permissions.dart';
import 'package:motif/motif/platform/macos_first_launch_permissions.dart';
import 'package:motif/motif/ui/screens/server_permissions.dart';
import 'package:motif/motif/ui/theme/motif_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _pumpSettings(
  WidgetTester tester, {
  required MacosPermissions macosPermissions,
  bool active = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: motifTheme(Brightness.light),
      home: Scaffold(
        body: SingleChildScrollView(
          child: ServerPermissions(
            active: active,
            macosPermissions: macosPermissions,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

void main() {
  setUp(
    () => SharedPreferences.setMockInitialValues({
      kMacosInitialPermissionsRequestedKey: true,
    }),
  );
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  testWidgets(
    'hidden Server stays silent and first open requests only missing access',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      SharedPreferences.setMockInitialValues({
        'motif.macos.initialPermissionsRequested.v1': true,
      });
      final permissions = _FakeMacosPermissions({
        MacosPermission.screenRecording: MacosPermissionStatus.granted,
        MacosPermission.accessibility: MacosPermissionStatus.notGranted,
        MacosPermission.homeDirectory: MacosPermissionStatus.notGranted,
        MacosPermission.automation: MacosPermissionStatus.managedExternally,
      })..grantOnRequest = false;
      await _pumpSettings(tester, macosPermissions: permissions, active: false);
      expect(permissions.statusCalls, 0);
      await _pumpSettings(tester, macosPermissions: permissions);
      expect(permissions.requested, [
        MacosPermission.homeDirectory,
        MacosPermission.accessibility,
      ]);
      expect(permissions.opened, isEmpty);
      await _pumpSettings(tester, macosPermissions: permissions, active: false);
      await _pumpSettings(tester, macosPermissions: permissions);
      expect(permissions.requested, hasLength(2));
      debugDefaultTargetPlatformOverride = null;
    },
  );
  testWidgets('shows and operates macOS permissions', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final permissions = _FakeMacosPermissions({
      MacosPermission.homeDirectory: MacosPermissionStatus.notGranted,
      MacosPermission.screenRecording: MacosPermissionStatus.notGranted,
      MacosPermission.accessibility: MacosPermissionStatus.granted,
      MacosPermission.automation: MacosPermissionStatus.notGranted,
    });
    await _pumpSettings(tester, macosPermissions: permissions);

    expect(find.text('Home Directory'), findsOneWidget);
    expect(find.text('Screen Recording'), findsOneWidget);
    expect(find.text('Accessibility'), findsOneWidget);
    expect(find.text('Automation'), findsOneWidget);
    expect(find.text('Allow'), findsNWidgets(3));
    expect(find.byIcon(Icons.check_circle), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('macos-permission-screenRecording')),
    );
    await tester.pump();
    expect(permissions.requested, [MacosPermission.screenRecording]);
    expect(find.byIcon(Icons.check_circle), findsNWidgets(2));

    await tester.tap(
      find.byKey(const ValueKey('macos-permission-homeDirectory')),
    );
    await tester.pump();
    expect(permissions.requested, [
      MacosPermission.screenRecording,
      MacosPermission.homeDirectory,
    ]);

    await tester.tap(find.byKey(const ValueKey('macos-permission-automation')));
    await tester.pump();
    expect(permissions.requested, [
      MacosPermission.screenRecording,
      MacosPermission.homeDirectory,
      MacosPermission.automation,
    ]);
    expect(permissions.opened, isEmpty);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('Allow opens the matching settings pane when still denied', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      final permissions = _FakeMacosPermissions({
        MacosPermission.screenRecording: MacosPermissionStatus.notGranted,
        MacosPermission.accessibility: MacosPermissionStatus.notGranted,
      })..grantOnRequest = false;
      await _pumpSettings(tester, macosPermissions: permissions);

      for (final permission in [
        MacosPermission.screenRecording,
        MacosPermission.accessibility,
      ]) {
        await tester.tap(
          find.byKey(ValueKey('macos-permission-${permission.wireName}')),
        );
        await tester.pump();
        expect(permissions.opened.last, permission);
        permissions.statuses[permission] = MacosPermissionStatus.granted;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(
          find.byKey(ValueKey('macos-permission-${permission.wireName}')),
          findsNothing,
        );
      }
      expect(permissions.opened, permissions.requested);
      expect(permissions.opened, hasLength(2));
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('refreshes macOS permissions manually and on resume', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final permissions = _FakeMacosPermissions({
      MacosPermission.homeDirectory: MacosPermissionStatus.notGranted,
      MacosPermission.screenRecording: MacosPermissionStatus.notGranted,
      MacosPermission.accessibility: MacosPermissionStatus.notGranted,
      MacosPermission.automation: MacosPermissionStatus.notGranted,
    });
    await _pumpSettings(tester, macosPermissions: permissions);

    expect(permissions.statusCalls, 1);

    await tester.tap(find.byKey(const ValueKey('refresh-macos-permissions')));
    await tester.pump();
    expect(permissions.statusCalls, 2);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(permissions.statusCalls, 3);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('hides macOS permissions on other platforms', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final permissions = _FakeMacosPermissions(const {});
    await _pumpSettings(tester, macosPermissions: permissions);

    expect(find.text('Home Directory'), findsNothing);
    expect(find.text('Screen Recording'), findsNothing);
    expect(find.text('Accessibility'), findsNothing);
    expect(find.text('Automation'), findsNothing);
    expect(permissions.statusCalls, 0);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('keeps settings usable when permission loading fails', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final permissions = _FakeMacosPermissions(const {})..loadError = true;
    await _pumpSettings(tester, macosPermissions: permissions);

    expect(find.textContaining('Could not load macOS permissions'), findsOne);

    expect(find.text('Retry'), findsNWidgets(4));
    await tester.pump(const Duration(seconds: 3));
    debugDefaultTargetPlatformOverride = null;
  });
}

class _FakeMacosPermissions implements MacosPermissions {
  _FakeMacosPermissions(this.statuses);

  final MacosPermissionStatuses statuses;
  final List<MacosPermission> requested = [];
  final List<MacosPermission> opened = [];
  int statusCalls = 0;
  bool loadError = false;
  bool grantOnRequest = true;

  @override
  Future<MacosPermissionStatuses> getStatuses() async {
    statusCalls++;
    if (loadError) throw StateError('permission service unavailable');
    return Map.of(statuses);
  }

  @override
  Future<void> openSystemSettings(MacosPermission permission) async {
    opened.add(permission);
  }

  @override
  Future<MacosPermissionStatus> request(MacosPermission permission) async {
    requested.add(permission);
    if (!grantOnRequest) return MacosPermissionStatus.notGranted;
    statuses[permission] = MacosPermissionStatus.granted;
    return MacosPermissionStatus.granted;
  }
}
