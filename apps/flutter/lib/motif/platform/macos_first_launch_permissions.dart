import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'macos_permissions.dart';

const String kMacosInitialPermissionsRequestedKey =
    'motif.server.macos.initialPermissionsRequested.v1';

/// Created once per foreground launch. Only the user can request access.
final class MacosFirstLaunchPermissions {
  MacosFirstLaunchPermissions({
    this.permissions = const MethodChannelMacosPermissions(),
    this.preferences,
    bool? supported,
  }) : supported =
           supported ??
           (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS);

  final MacosPermissions permissions;
  final Future<SharedPreferences>? preferences;
  final bool supported;
  Future<void>? _running;

  Future<void> showIfNeeded(Future<void> Function() show) =>
      _running ??= _check(show);

  Future<void> _check(Future<void> Function() show) async {
    if (!supported) return;
    final prefs = await (preferences ?? SharedPreferences.getInstance());
    final statuses = await permissions.getStatuses();
    // This marker only distinguishes existing installations for startup
    // defaults. Always use current macOS grants to decide whether to show.
    if (!prefs.containsKey(kMacosInitialPermissionsRequestedKey)) {
      await prefs.setBool(kMacosInitialPermissionsRequestedKey, true);
    }
    if (MacosPermission.setup.any(
      (p) => statuses[p] != MacosPermissionStatus.granted,
    )) {
      await show();
    }
  }
}
