import 'package:flutter_test/flutter_test.dart';
import 'package:motif/motif/platform/macos_first_launch_permissions.dart';
import 'package:motif/motif/platform/macos_permissions.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('invites once without requesting any system permission', () async {
    final preferences = SharedPreferences.getInstance();
    final permissions = _FakeMacosPermissions({
      for (final permission in MacosPermission.values)
        permission: MacosPermissionStatus.notGranted,
    });
    final coordinator = MacosFirstLaunchPermissions(
      permissions: permissions,
      preferences: preferences,
      supported: true,
    );

    var shown = 0;
    Future<void> show() async {
      shown++;
    }

    await Future.wait([
      coordinator.showIfNeeded(show),
      coordinator.showIfNeeded(show),
    ]);
    await coordinator.showIfNeeded(show);
    expect(shown, 1);

    expect(permissions.statusCalls, 1);
    expect(permissions.requested, isEmpty);
    expect(
      (await preferences).getBool(kMacosInitialPermissionsRequestedKey),
      isTrue,
    );
  });

  test(
    'checks each launch after skipping, granting and revoking access',
    () async {
      SharedPreferences.setMockInitialValues({
        kMacosInitialPermissionsRequestedKey: true,
      });
      final permissions = _FakeMacosPermissions({
        for (final p in MacosPermission.values)
          p: MacosPermissionStatus.granted,
      });
      var shown = 0;
      Future<void> launch() =>
          MacosFirstLaunchPermissions(
            permissions: permissions,
            supported: true,
          ).showIfNeeded(() async {
            shown++;
          });

      permissions.statuses[MacosPermission.accessibility] =
          MacosPermissionStatus.notGranted;
      await launch();
      await launch();
      expect(shown, 2);
      permissions.statuses[MacosPermission.accessibility] =
          MacosPermissionStatus.granted;
      await launch();
      expect(shown, 2);
      permissions.statuses[MacosPermission.screenRecording] =
          MacosPermissionStatus.notGranted;
      await launch();
      expect(shown, 3);
      expect(permissions.statusCalls, 4);
      expect(permissions.requested, isEmpty);
    },
  );

  test('full disk access alone never triggers the setup dialog', () async {
    final permissions = _FakeMacosPermissions({
      MacosPermission.screenRecording: MacosPermissionStatus.granted,
      MacosPermission.automation: MacosPermissionStatus.granted,
      MacosPermission.downloads: MacosPermissionStatus.granted,
      MacosPermission.documents: MacosPermissionStatus.granted,
      MacosPermission.desktop: MacosPermissionStatus.granted,
      MacosPermission.fullDiskAccess: MacosPermissionStatus.managedExternally,
      MacosPermission.homeDirectory: MacosPermissionStatus.granted,
      MacosPermission.accessibility: MacosPermissionStatus.granted,
    });

    await MacosFirstLaunchPermissions(
      permissions: permissions,
      preferences: SharedPreferences.getInstance(),
      supported: true,
    ).showIfNeeded(() async => fail('Unexpected prompt'));

    expect(permissions.requested, isEmpty);
  });

  test('is a no-op outside macOS', () async {
    final preferences = SharedPreferences.getInstance();
    final permissions = _FakeMacosPermissions(const {});

    await MacosFirstLaunchPermissions(
      permissions: permissions,
      preferences: preferences,
      supported: false,
    ).showIfNeeded(() async => fail('Unexpected prompt'));

    expect(permissions.statusCalls, 0);
    expect(permissions.requested, isEmpty);
    expect(
      (await preferences).getBool(kMacosInitialPermissionsRequestedKey),
      isNull,
    );
  });
}

final class _FakeMacosPermissions implements MacosPermissions {
  _FakeMacosPermissions(this.statuses);

  final MacosPermissionStatuses statuses;
  final List<MacosPermission> requested = [];
  int statusCalls = 0;

  @override
  Future<MacosPermissionStatuses> getStatuses() async {
    statusCalls++;
    return Map.of(statuses);
  }

  @override
  Future<void> openSystemSettings(MacosPermission permission) async {}

  @override
  Future<MacosPermissionStatus> request(MacosPermission permission) async {
    requested.add(permission);
    return MacosPermissionStatus.granted;
  }
}
