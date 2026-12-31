import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException, PlatformException;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_observation/flutter_observation.dart';

import '../../models/settings.dart';
import '../../models/motif_proto.dart' show ServerCapabilities;
import '../../state/embedded/embedded_server_models.dart'
    show kEmbeddedServerId;
import '../../platform/window_title.dart';
import '../../state/app/app_state.dart';
import '../../state/connection/connection_state.dart';
import '../../state/app/motif_scope.dart';
import '../../state/server/server_view_models.dart';
import '../app.dart';
import '../theme/motif_theme.dart';
import '../widgets/connection_details_dialog.dart';
import '../widgets/motif_form.dart';
import '../widgets/motif_status_badge.dart';
import '../widgets/observation_select.dart';

import '../widgets/tailscale_section.dart';
import '../widgets/top_toast.dart';
import 'add_server_flow.dart';
import 'screen_capture_flow.dart';
import '../integration/app_codex_screen.dart';
import 'server_edit_sheet.dart';
import 'session_list_settings_sheet.dart';
import 'session_screen.dart';

part 'session_list_screen.g.dart';

/// Root screen after servers are configured: grouped session picker for all
/// manually connected servers.
class SessionListScreen extends StatefulWidget {
  const SessionListScreen({super.key});

  @override
  State<SessionListScreen> createState() => _SessionListScreenState();
}

class _SessionListScreenState extends State<SessionListScreen>
    with RouteAware, WidgetsBindingObserver {
  Future<void>? _refreshAllFuture;
  ModalRoute<void>? _route;
  bool _androidHevc = false;

  bool _canViewDesktop(String serverId) =>
      supportsRemoteDesktopClient &&
      (defaultTargetPlatform != TargetPlatform.android || _androidHevc) &&
      !(defaultTargetPlatform == TargetPlatform.macOS &&
          serverId == kEmbeddedServerId);

  Future<void> _checkAndroidDecoder() async {
    try {
      final supported = await const MethodChannel('motif/desktop')
          .invokeMethod<bool>('supported');
      if (supported == true && mounted) setState(() => _androidHevc = true);
    } on MissingPluginException {
      // Older Android hosts don't register the decoder.
    } on PlatformException {
      // Leave the entry hidden if the device cannot enumerate codecs.
    }
  }

  @override
  void initState() {
    super.initState();
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      unawaited(_checkAndroidDecoder());
    }
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncWindowTitle();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route == null || identical(route, _route)) return;
    if (_route != null) motifRouteObserver.unsubscribe(this);
    _route = route;
    motifRouteObserver.subscribe(this, route);
  }

  @override
  void didPopNext() {
    _syncWindowTitle();
    unawaited(_refreshAll());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshAll());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    motifRouteObserver.unsubscribe(this);
    super.dispose();
  }

  Future<void> _refreshAll() {
    final existing = _refreshAllFuture;
    if (existing != null) return existing;
    final future = _refreshAllImpl();
    _refreshAllFuture = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_refreshAllFuture, future)) {
          _refreshAllFuture = null;
        }
      }),
    );
    return future;
  }

  void _syncWindowTitle() {
    unawaited(MotifWindowTitle.set('Motif').catchError((_) {}));
  }

  Future<void> _refreshAllImpl() async {
    await Future.wait([
      readObservationScope<AppState>(context).refreshConnectedSessions(),
      // Keep the pull-to-refresh affordance visible even when RPC returns
      // immediately, so the gesture has clear feedback.
      Future<void>.delayed(const Duration(milliseconds: 250)),
    ]);
  }

  Future<void> _addAndConnectServer() async {
    final result = await showAddServerFlow(context, connectOnSave: true);
    if (result == null || !result.connectAfterSave) return;
    await _connectServer(result.server);
  }

  Future<void> _connectServer(MotifServer server) async {
    final app = readObservationScope<AppState>(context);
    await app.connectServerAndRefresh(server.id, force: true);
    if (mounted &&
        app.serverViewState(server.id).primaryAction ==
            ServerConnectionAction.setupTransport) {
      await _setupTransport(server);
    }
  }

  Future<void> _setupTransport(MotifServer server) async {
    if (!mounted) return;
    switch (server.kind) {
      case ServerKind.tailscale:
        showTailscaleConnectionSheet(context);
        return;
      case ServerKind.ssh:
      case ServerKind.wsl:
        await showServerEditSheet(context, existing: server);
        return;
      case ServerKind.rendezvous:
        await showServerEditSheet(context, existing: server);
        return;
      case ServerKind.direct:
        return;
    }
  }

  @override
  Widget build(BuildContext context) => ObservationSelect<Object?>(
    selector: () => null,
    builder: (context, _, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    final app = ObservationScope.of<AppState>(context);
    final groups = app.connectedServerCapabilities;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Sessions'),
        actions: [
          IconButton(
            icon: const Icon(Icons.tune),
            tooltip: 'Settings',
            onPressed: () => showSessionListSettingsSheet(context),
          ),
          IconButton(
            icon: const Icon(Icons.dns_outlined),
            tooltip: 'Servers',
            onPressed: () => openConnectionManager(context),
          ),
        ],
        // actionsPadding: const EdgeInsets.only(right: MotifSpacing.xs),
      ),
      body: SafeArea(
        top: false,
        bottom: false,
        child: RefreshIndicator(
          triggerMode: RefreshIndicatorTriggerMode.anywhere,
          onRefresh: _refreshAll,
          child: groups.isEmpty
              ? _SessionListEmptyState(
                  key: const ValueKey('session-list-empty'),
                  app: app,
                  onAddServer: _addAndConnectServer,
                  onConnectServer: _connectServer,
                  onSetupTransport: _setupTransport,
                )
              : ListView.separated(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(
                    MotifSpacing.lg,
                    MotifSpacing.md,
                    MotifSpacing.lg,
                    MotifSpacing.xl,
                  ),
                  itemCount: groups.length,
                  separatorBuilder: (_, _) =>
                      const SizedBox(height: MotifSpacing.xl),
                  itemBuilder: (context, index) {
                    final group = groups[index];
                    return _ServerSessionSection(
                      key: ValueKey(group.viewModel.id),
                      server: group.viewModel,
                      openingDesktop: _opening?.id == group.viewModel.id
                          ? _opening?.desktop
                          : null,
                      isLive: group.isLive,
                      capabilities: group.capabilities,
                      viewState: app.serverViewState(group.viewModel.id),
                      onRefresh: () =>
                          app.refreshServerSessions(group.viewModel.id),
                      onOpenTerminal: () => _open(app, group.viewModel.profile),
                      onOpenDesktop: !_canViewDesktop(group.viewModel.id)
                          ? null
                          : () => _open(
                              app,
                              group.viewModel.profile,
                              desktop: true,
                            ),
                      onOpenCodex: () =>
                          _openCodex(context, app, group.viewModel.profile),
                    );
                  },
                ),
        ),
      ),
    );
  }

  ({String id, bool desktop})? _opening;

  Future<void> _open(
    AppState app,
    MotifServer server, {
    bool desktop = false,
  }) async {
    if (_opening != null) return;
    if (desktop) {
      if (!_canViewDesktop(server.id)) return;
      final ping = app.existingServerInstance(server.id)?.transport.lastPing;
      if (ping?.supportsRemoteDesktop != true) {
        showMotifToast(
          context,
          'On the Mac, enable “Allow live desktop control”, then reconnect.',
        );
        return;
      }
    }
    setState(() => _opening = (id: server.id, desktop: desktop));
    try {
      if (desktop) {
        unawaited(app.servers.setActive(server.id));
        await showRemoteDesktop(
          context,
          app.serverInstance(server.id).desktop,
          serverId: server.id,
        );
        return;
      }
      final session = await app
          .serverInstance(server.id)
          .sessions
          .ensureTerminal();
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      // Register the workspace before the route builds. The notification
      // banner above the navigator observes the retained workspace list.
      app.workspaceForSession(server.id, session.name);
      unawaited(app.servers.setActive(server.id));
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          settings: RouteSettings(
            name: sessionRouteName(server.id, session.name),
          ),
          builder: (_) =>
              SessionScreen(serverId: server.id, session: session.name),
        ),
      );
    } catch (error) {
      if (mounted) {
        showMotifToast(
          context,
          'Could not open ${desktop ? "Remote Desktop" : "Terminal"}: $error',
        );
      }
    } finally {
      if (mounted) setState(() => _opening = null);
    }
  }

  void _openCodex(BuildContext context, AppState app, MotifServer server) {
    unawaited(app.servers.setActive(server.id));
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        settings: RouteSettings(name: 'codex/${server.id}'),
        fullscreenDialog: true,
        builder: (_) => AppCodexScreen(serverId: server.id),
      ),
    );
  }
}

@ObservationWidget()
class _ServerSessionSection extends _$_ServerSessionSection {
  final ServerViewModel server;
  final bool isLive;
  final ServerCapabilities capabilities;
  final bool? openingDesktop;
  final ServerConnectionViewState viewState;
  final Future<void> Function() onRefresh;
  final VoidCallback onOpenTerminal;
  final VoidCallback? onOpenDesktop;
  final VoidCallback onOpenCodex;

  const _ServerSessionSection({
    required this.server,
    required this.isLive,
    required this.capabilities,
    required this.openingDesktop,
    required this.viewState,
    required this.onRefresh,
    required this.onOpenTerminal,
    required this.onOpenCodex,
    required this.onOpenDesktop,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return MotifSection(
      title: server.profile.name,
      headerTrailing: _ServerHeaderActions(
        key: ValueKey('server-header-actions-${server.id}'),
        isLive: isLive,
        viewState: viewState,
        serverId: server.id,
        serverName: server.profile.name,
        onRefresh: onRefresh,
      ),
      children: [
        if (capabilities.terminal)
          _FeatureRow(
            key: ValueKey('open-terminal-${server.id}'),
            busy: openingDesktop == false,
            icon: Icons.terminal,
            title: 'Terminal',
            subtitle: 'Open the server terminal',
            onOpen: isLive ? onOpenTerminal : null,
          ),
        if (capabilities.codex)
          _FeatureRow(
            key: ValueKey('open-codex-${server.id}'),
            icon: Icons.auto_awesome_outlined,
            title: 'Codex',
            subtitle: 'Open the server Codex workspace',
            onOpen: isLive ? onOpenCodex : null,
          ),
        if (capabilities.remoteDesktop && onOpenDesktop != null)
          _FeatureRow(
            key: ValueKey('open-remote-desktop-${server.id}'),
            busy: openingDesktop == true,
            icon: Icons.monitor_outlined,
            title: 'Remote Desktop',
            subtitle: 'View and control a remote display',
            onOpen: isLive ? onOpenDesktop : null,
          ),
      ],
    );
  }
}

class _FeatureRow extends StatelessWidget {
  const _FeatureRow({
    required super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onOpen,
    this.busy = false,
  });

  final bool busy;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final c = context.motif;
    final enabled = onOpen != null;
    return InkWell(
      onTap: onOpen,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: MotifSpacing.lg,
          vertical: MotifSpacing.md,
        ),
        child: Row(
          children: [
            Icon(
              icon,
              color: enabled ? c.accent : c.textTertiary,
              size: MotifIconSize.md,
            ),
            const SizedBox(width: MotifSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: MotifType.body.copyWith(
                      color: enabled ? c.textPrimary : c.textTertiary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: MotifSpacing.xs),
                  Text(
                    subtitle,
                    style: MotifType.micro.copyWith(color: c.textSecondary),
                  ),
                ],
              ),
            ),
            if (busy)
              const SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              Icon(Icons.chevron_right, color: c.textTertiary, size: 20),
          ],
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  final ServerConnectionViewState viewState;
  const _StatusChip({required this.viewState});

  @override
  Widget build(BuildContext context) {
    final c = context.motif;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: MotifSpacing.sm),
      child: MotifStatusBadge(
        label: viewState.statusLabel,
        color: _toneColor(c, viewState.tone),
        labelColor: c.textSecondary,
      ),
    );
  }
}

@ObservableModel()
class _ServerHeaderActionsViewModel extends _$_ServerHeaderActionsViewModel {
  _ServerHeaderActionsViewModel({bool refreshing = false}) : super(refreshing);
}

@ObservationWidget()
class _ServerHeaderActions extends _$_ServerHeaderActions {
  final bool isLive;
  final ServerConnectionViewState viewState;
  final String serverId;
  final String serverName;
  final Future<void> Function() onRefresh;

  const _ServerHeaderActions({
    required this.isLive,
    required this.viewState,
    required this.serverId,
    required this.serverName,
    required this.onRefresh,
    super.key,
  });

  @ObservableState(name: 'viewModel')
  _ServerHeaderActionsViewModel createViewModel() =>
      _ServerHeaderActionsViewModel();

  Future<void> _refresh(_ServerHeaderActionsViewModel viewModel) async {
    if (viewModel.refreshing) return;
    viewModel.refreshing = true;
    try {
      await onRefresh();
    } finally {
      viewModel.refreshing = false;
    }
  }

  @override
  Widget build(
    BuildContext context, {
    required _ServerHeaderActionsViewModel viewModel,
  }) {
    final c = context.motif;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _StatusChip(viewState: viewState),
        IconButton(
          key: ValueKey('refresh-server-sessions-$serverId'),
          icon: viewModel.refreshing
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.refresh),
          tooltip: 'Refresh $serverName sessions',
          visualDensity: VisualDensity.compact,
          // IconButton.color routes through styleFrom(foregroundColor:), which
          // regenerates a
          // non-transparent overlayColor that overrides the theme's transparent
          // one — re-adding the hover circle. iconButtonStyle() keeps the
          // theme's transparent overlay and just swaps the foreground.
          style: context.iconButtonStyle(foregroundColor: c.textSecondary),
          onPressed: isLive && !viewModel.refreshing
              ? () => unawaited(_refresh(viewModel))
              : null,
        ),
      ],
    );
  }
}

@ObservationWidget()
class _SessionListEmptyState extends _$_SessionListEmptyState {
  final AppState app;
  final Future<void> Function() onAddServer;
  final Future<void> Function(MotifServer server) onConnectServer;
  final Future<void> Function(MotifServer server) onSetupTransport;

  const _SessionListEmptyState({
    required this.app,
    required this.onAddServer,
    required this.onConnectServer,
    required this.onSetupTransport,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.motif;
    final servers = app.servers.servers;
    final active = app.servers.activeServer ?? servers.firstOrNull;
    final view = active == null ? null : app.serverViewState(active.id);
    final action = view?.primaryAction ?? ServerConnectionAction.none;
    final connecting = view?.showSpinner ?? false;
    final connectionFailed = view?.tone == ServerConnectionTone.danger;
    final showDetails = view != null && hasConnectionDetails(view);
    final transportSetupNeeded =
        action == ServerConnectionAction.setupTransport;
    final title = active == null
        ? 'No servers configured'
        : transportSetupNeeded
        ? view?.statusLabel ?? 'Reach via setup needed'
        : connecting
        ? 'Connecting to ${active.name}'
        : connectionFailed
        ? view?.statusLabel ?? 'Connection failed'
        : 'No connected servers';
    final subtitle = active == null
        ? 'Connect a motifd server to load sessions.'
        : transportSetupNeeded
        ? (view?.subtitle.split('\n').last ??
              'Set up reach via for ${active.name}.')
        : connectionFailed
        ? connectionStatusSummary(view, fallback: 'Connection failed')
        : 'Connect ${active.name} to load its sessions.';
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      children: [
        const SizedBox(height: 96),
        Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: MotifSpacing.xl),
            child: Column(
              children: [
                Icon(Icons.dns_outlined, size: 44, color: c.textTertiary),
                const SizedBox(height: MotifSpacing.md),
                Text(
                  title,
                  style: MotifType.title.copyWith(color: c.textPrimary),
                ),
                const SizedBox(height: MotifSpacing.xs),
                Text(
                  subtitle,
                  textAlign: TextAlign.center,
                  style: MotifType.subhead.copyWith(color: c.textSecondary),
                ),
                const SizedBox(height: MotifSpacing.lg),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: MotifSpacing.md,
                  children: [
                    FilledButton.icon(
                      onPressed:
                          connecting || action == ServerConnectionAction.none
                          ? null
                          : active == null
                          ? () => unawaited(onAddServer())
                          : () => _performAction(context, active, action),
                      icon: Icon(
                        active == null
                            ? Icons.dns_outlined
                            : transportSetupNeeded
                            ? Icons.tune
                            : Icons.cloud_sync_outlined,
                      ),
                      label: Text(
                        active == null
                            ? 'Connect a Server'
                            : transportSetupNeeded
                            ? 'Setup Reach Via'
                            : connecting
                            ? 'Connecting…'
                            : connectionFailed
                            ? 'Retry ${active.name}'
                            : 'Connect ${active.name}',
                      ),
                    ),
                    if (showDetails && active != null)
                      OutlinedButton.icon(
                        onPressed: () => unawaited(
                          showConnectionDetailsDialog(
                            context,
                            title: '${active.name}: ${view.statusLabel}',
                            detail: view.subtitle,
                          ),
                        ),
                        icon: const Icon(Icons.info_outline),
                        label: const Text('Details'),
                      ),
                    OutlinedButton.icon(
                      onPressed: () => openConnectionManager(context),
                      icon: const Icon(Icons.tune),
                      label: const Text('Manage Servers'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  void _performAction(
    BuildContext context,
    MotifServer server,
    ServerConnectionAction action,
  ) {
    switch (action) {
      case ServerConnectionAction.none:
      case ServerConnectionAction.disconnect:
      case ServerConnectionAction.openSessions:
        return;
      case ServerConnectionAction.setupTransport:
        unawaited(onSetupTransport(server));
        return;
      case ServerConnectionAction.connect:
      case ServerConnectionAction.retry:
        unawaited(onConnectServer(server));
        return;
    }
  }
}

Color _toneColor(MotifColors c, ServerConnectionTone tone) {
  return switch (tone) {
    ServerConnectionTone.neutral => c.textSecondary,
    ServerConnectionTone.accent => c.accent,
    ServerConnectionTone.success => c.success,
    ServerConnectionTone.warning => c.warning,
    ServerConnectionTone.danger => c.danger,
  };
}
