import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../log/log.dart';
import 'macos_permissions.dart';

const String kMacosInitialPermissionsRequestedKey =
    'motif.server.macos.initialPermissionsRequested.v1';

/// One consent pass when the user first opens Server, independent of Client startup.
final class MacosFirstLaunchPermissions {
  MacosFirstLaunchPermissions({
    MacosPermissions? permissions,
    Future<SharedPreferences>? preferences,
    bool? supported,
  }) : _permissions = permissions ?? const MethodChannelMacosPermissions(),
       _providedPreferences = preferences,
       _supported =
           supported ??
           (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS);

  final MacosPermissions _permissions;
  final Future<SharedPreferences>? _providedPreferences;
  final bool _supported;
  Future<SharedPreferences>? _loadedPreferences;
  Future<void>? _running;

  Future<void> requestIfNeeded({bool Function()? isActive}) {
    if (!_supported) return Future<void>.value();
    return _running ??= _requestIfNeeded(isActive)
        .whenComplete(() => _running = null);
  }

  Future<void> _requestIfNeeded(bool Function()? isActive) async {
    final preferences = await (_loadedPreferences ??=
        _providedPreferences ?? SharedPreferences.getInstance());
    if (preferences.getBool(kMacosInitialPermissionsRequestedKey) == true) {
      return;
    }

    if (isActive?.call() == false) return;
    final statuses = await _permissions.getStatuses();
    if (isActive?.call() == false) return;
    // A relaunch from System Settings must not repeat the consent sequence.
    await preferences.setBool(kMacosInitialPermissionsRequestedKey, true);

    // The first three APIs wait for user interaction. Accessibility is last
    // because its native prompt is asynchronous and would otherwise overlap
    // the next consent surface.
    const requestOrder = [
      MacosPermission.screenRecording,
      MacosPermission.automation,
      MacosPermission.homeDirectory,
      MacosPermission.accessibility,
    ];
    for (final permission in requestOrder) {
      if (isActive?.call() == false) break;
      if (statuses[permission] != MacosPermissionStatus.notGranted) continue;
      try {
        await _permissions.request(permission);
      } catch (error, stackTrace) {
        Log.w(
          'Initial macOS permission request failed: ${permission.wireName}',
          name: 'motif.permissions',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
  }
}
