import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../platform/macos_first_launch_permissions.dart';
import '../../platform/macos_permissions.dart';
import '../theme/motif_theme.dart';
import '../widgets/motif_form.dart';
import '../widgets/top_toast.dart';

/// The desktop shell keeps both tabs mounted, including the hidden Server.
class ServerPermissions extends StatefulWidget {
  const ServerPermissions({
    super.key,
    required this.active,
    this.macosPermissions = const MethodChannelMacosPermissions(),
  });
  final bool active;
  final MacosPermissions macosPermissions;

  @override
  State<ServerPermissions> createState() => _ServerPermissionsState();
}

class _ServerPermissionsState extends State<ServerPermissions>
    with WidgetsBindingObserver {
  bool _loadingPermissions = true;
  MacosPermissionStatuses _permissionStatuses = const {};
  MacosPermission? _requesting;
  bool get _busy => _loadingPermissions || _requesting != null;
  late final _setup = MacosFirstLaunchPermissions(
    permissions: widget.macosPermissions,
  );
  bool get _active => mounted && widget.active && _isMacOS;

  bool get _isMacOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _onOpen();
  }

  @override
  void didUpdateWidget(ServerPermissions oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) _onOpen();
  }

  void _onOpen() {
    if (!_active) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_active) unawaited(_refreshPermissions(setup: true));
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _active && !_busy) {
      unawaited(_refreshPermissions());
    }
  }

  Future<void> _refreshPermissions({bool setup = false}) async {
    if (!_active) return;
    setState(() => _loadingPermissions = true);
    try {
      if (setup) await _setup.requestIfNeeded(isActive: () => _active);
      if (!_active) return;
      final statuses = await widget.macosPermissions.getStatuses();
      if (!mounted) return;
      setState(() => _permissionStatuses = statuses);
    } catch (e) {
      if (!mounted) return;
      showMotifToast(context, 'Could not load macOS permissions: $e');
    } finally {
      if (mounted) setState(() => _loadingPermissions = false);
    }
  }

  Future<void> _requestPermission(MacosPermission permission) async {
    setState(() => _requesting = permission);
    try {
      if (_permissionStatuses[permission] ==
          MacosPermissionStatus.managedExternally) {
        await widget.macosPermissions.openSystemSettings(permission);
        return;
      }
      final status = await widget.macosPermissions.request(permission);
      if (!mounted) return;
      setState(
        () =>
            _permissionStatuses = {..._permissionStatuses, permission: status},
      );
      // macOS can return without presenting another consent prompt.
      final systemPermission =
          permission == MacosPermission.automation ||
          permission == MacosPermission.screenRecording ||
          permission == MacosPermission.accessibility;
      if (_active &&
          systemPermission &&
          status == MacosPermissionStatus.notGranted) {
        await widget.macosPermissions.openSystemSettings(permission);
      }
    } catch (e) {
      if (!mounted) return;
      showMotifToast(context, 'Could not update macOS permission: $e');
    } finally {
      if (mounted) {
        setState(() => _requesting = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_isMacOS) return const SizedBox.shrink();
    final granted = _permissionStatuses.values
        .where((v) => v == MacosPermissionStatus.granted)
        .length;
    final c = context.motif;
    return MotifSection(
      title: _loadingPermissions
          ? 'Mac permissions'
          : 'Mac permissions · $granted of ${MacosPermission.values.length} allowed',
      footer: 'You can change access in System Settings → Privacy & Security.',
      headerTrailing: IconButton(
        key: const ValueKey('refresh-macos-permissions'),
        tooltip: 'Refresh permissions',
        visualDensity: VisualDensity.compact,
        onPressed: _busy ? null : _refreshPermissions,
        icon: _loadingPermissions
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(Icons.refresh, color: c.textSecondary, size: 18),
      ),
      children: [
        _permissionRow(
          permission: MacosPermission.homeDirectory,
          icon: Icons.folder_outlined,
          title: 'Home Directory',
        ),
        _permissionRow(
          permission: MacosPermission.screenRecording,
          icon: Icons.screen_share_outlined,
          title: 'Screen Recording',
        ),
        _permissionRow(
          permission: MacosPermission.accessibility,
          icon: Icons.accessibility_new,
          title: 'Accessibility',
        ),
        _permissionRow(
          permission: MacosPermission.automation,
          icon: Icons.settings_remote_outlined,
          title: 'Automation',
        ),
      ],
    );
  }

  Widget _permissionRow({
    required MacosPermission permission,
    required IconData icon,
    required String title,
  }) {
    final c = context.motif;
    final status =
        _permissionStatuses[permission] ?? MacosPermissionStatus.unavailable;
    final requesting = _requesting == permission;
    final purpose = switch (permission) {
      MacosPermission.screenRecording =>
        'Share this Mac’s display with remote clients.',
      MacosPermission.accessibility =>
        'Control the pointer, type and follow the text cursor.',
      MacosPermission.homeDirectory =>
        'Use projects and shells in your home folder.',
      MacosPermission.automation => 'Allow Finder automation.',
    };
    final statusText = switch (status) {
      MacosPermissionStatus.granted => 'Allowed',
      MacosPermissionStatus.notGranted => 'Not allowed',
      MacosPermissionStatus.managedExternally => 'Managed in System Settings',
      MacosPermissionStatus.unavailable =>
        _loadingPermissions ? 'Checking…' : 'Unavailable',
    };
    final actionText = switch (status) {
      MacosPermissionStatus.notGranted => 'Allow',
      MacosPermissionStatus.managedExternally => 'Open Settings',
      MacosPermissionStatus.unavailable => 'Retry',
      MacosPermissionStatus.granted => '',
    };

    return MotifSectionRow(
      leading: Icon(icon, color: c.accent),
      title: title,
      subtitle: purpose,
      trailing: _loadingPermissions && _permissionStatuses.isEmpty
          ? Text(
              'Checking…',
              style: MotifType.caption.copyWith(color: c.textSecondary),
            )
          : requesting
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : status == MacosPermissionStatus.granted
          ? Tooltip(
              message: statusText,
              child: Icon(Icons.check_circle, color: c.success, size: 20),
            )
          : TextButton(
              key: ValueKey('macos-permission-${permission.wireName}'),
              onPressed: _busy
                  ? null
                  : status == MacosPermissionStatus.unavailable
                  ? _refreshPermissions
                  : () => _requestPermission(permission),
              child: Tooltip(message: statusText, child: Text(actionText)),
            ),
    );
  }
}
