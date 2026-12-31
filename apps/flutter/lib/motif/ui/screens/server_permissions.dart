import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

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
  final _attempted = <MacosPermission>{};
  bool _loadingPermissions = true;
  MacosPermissionStatuses _permissionStatuses = const {};
  MacosPermission? _requesting;
  bool get _busy => _loadingPermissions || _requesting != null;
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
      if (_active) unawaited(_refreshPermissions());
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

  Future<void> _refreshPermissions() async {
    if (!_active) return;
    setState(() => _loadingPermissions = true);
    try {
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
      if (permission == MacosPermission.fullDiskAccess ||
          _attempted.contains(permission) ||
          _permissionStatuses[permission] ==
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
        setState(() => _attempted.add(permission));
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
    final granted = MacosPermission.setup
        .where((p) => _permissionStatuses[p] == MacosPermissionStatus.granted)
        .length;
    final c = context.motif;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Set up your Mac',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            IconButton(
              key: const ValueKey('refresh-macos-permissions'),
              tooltip: 'Refresh permissions',
              onPressed: _busy ? null : _refreshPermissions,
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        Text(
          'Allow access for the features you use. Motif reminds you at startup about missing permissions, except Full Disk Access.',
          style: MotifType.caption.copyWith(color: c.textSecondary),
        ),
        const SizedBox(height: 16),
        MotifSection(
          title: 'Remote Desktop',
          children: [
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
          ],
        ),
        const SizedBox(height: 16),
        MotifSection(
          title: 'Projects and files',
          children: [
            _permissionRow(
              permission: MacosPermission.homeDirectory,
              icon: Icons.folder_outlined,
              title: 'Home Directory',
            ),
            _permissionRow(
              permission: MacosPermission.automation,
              icon: Icons.settings_remote_outlined,
              title: 'Automation',
            ),
            _permissionRow(
              permission: MacosPermission.downloads,
              icon: Icons.download_outlined,
              title: 'Downloads',
            ),
            _permissionRow(
              permission: MacosPermission.desktop,
              icon: Icons.desktop_mac_outlined,
              title: 'Desktop',
            ),
            _permissionRow(
              permission: MacosPermission.documents,
              icon: Icons.description_outlined,
              title: 'Documents',
            ),
          ],
        ),
        const SizedBox(height: 16),
        MotifSection(
          title: 'Optional',
          children: [
            _permissionRow(
              permission: MacosPermission.fullDiskAccess,
              icon: Icons.storage_outlined,
              title: 'Full Disk Access',
            ),
          ],
        ),
        const SizedBox(height: 12),
        Text(
          '$granted of ${MacosPermission.setup.length} allowed',
          style: MotifType.caption.copyWith(color: c.textSecondary),
        ),
        if (_attempted.contains(MacosPermission.screenRecording) &&
            _permissionStatuses[MacosPermission.screenRecording] !=
                MacosPermissionStatus.granted)
          const Text(
            'If Screen Recording is enabled in System Settings, quit and reopen Motif to apply the change.',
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
    final status = permission == MacosPermission.fullDiskAccess
        ? MacosPermissionStatus.managedExternally
        : _permissionStatuses[permission] ?? MacosPermissionStatus.unavailable;
    final requesting = _requesting == permission;
    final purpose = switch (permission) {
      MacosPermission.screenRecording =>
        'Share this Mac’s display with remote clients.',
      MacosPermission.accessibility =>
        'Control the pointer, type and follow the text cursor.',
      MacosPermission.homeDirectory =>
        'Use projects and shells in your home folder.',
      MacosPermission.automation => 'Allow Finder automation.',
      MacosPermission.downloads => 'Open and save downloaded files.',
      MacosPermission.desktop => 'Access files on your Mac’s desktop.',
      MacosPermission.documents => 'Work with projects in Documents.',
      MacosPermission.fullDiskAccess => 'Grants broad access to protected data. Enable only if needed in System Settings.',
    };
    final statusText = switch (status) {
      MacosPermissionStatus.granted => 'Allowed',
      MacosPermissionStatus.notGranted => 'Not allowed',
      MacosPermissionStatus.managedExternally => 'Managed in System Settings',
      MacosPermissionStatus.unavailable =>
        _loadingPermissions ? 'Checking…' : 'Unavailable',
    };
    final actionText = switch (status) {
      MacosPermissionStatus.notGranted =>
        _attempted.contains(permission) ? 'Open Settings' : 'Allow',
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

final _revision = ValueNotifier<int>(0);
Future<void>? _dialog;

Future<void> showMacPermissions(BuildContext context) => _dialog ??=
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 510),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Flexible(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(24, 16, 24, 0),
                  child: ServerPermissions(active: true),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('Set Up Later'),
                    ),
                    const Spacer(),
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('Done'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    ).whenComplete(() {
      _dialog = null;
      _revision.value++;
    });

class PermissionSummary extends StatefulWidget {
  const PermissionSummary({super.key, required this.active});
  final bool active;
  @override
  State<PermissionSummary> createState() => _PermissionSummaryState();
}

class _PermissionSummaryState extends State<PermissionSummary>
    with WidgetsBindingObserver {
  int? count;
  int generation = 0;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _revision.addListener(refresh);
    refresh();
  }

  @override
  void didUpdateWidget(PermissionSummary old) {
    super.didUpdateWidget(old);
    if (old.active != widget.active) refresh();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) refresh();
  }

  Future<void> refresh() async {
    final id = ++generation;
    if (!widget.active || _dialog != null) return;
    int? granted;
    try {
      final statuses = await const MethodChannelMacosPermissions()
          .getStatuses();
      granted = MacosPermission.setup
          .where((p) => statuses[p] == MacosPermissionStatus.granted)
          .length;
    } catch (_) {}
    if (mounted && generation == id) setState(() => count = granted);
  }

  @override
  void dispose() {
    _revision.removeListener(refresh);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ready = count == MacosPermission.setup.length;
    final c = context.motif;
    return MotifSection(
      title: 'Mac permissions',
      children: [
        MotifSectionRow(
          leading: Icon(
            ready ? Icons.check_circle : Icons.admin_panel_settings_outlined,
            color: ready ? c.success : c.accent,
          ),
          title: ready
              ? 'All permissions allowed'
              : count == null
              ? 'Review access'
              : '$count of ${MacosPermission.setup.length} allowed',
          onTap: () => showMacPermissions(context),
          trailing: TextButton(
            onPressed: () => showMacPermissions(context),
            child: Text(ready ? 'Manage' : 'Complete Setup'),
          ),
        ),
      ],
    );
  }
}
