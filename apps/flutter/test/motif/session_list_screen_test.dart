import 'dart:async';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/motif/models/motif_proto.dart';
import 'package:motif/motif/models/settings.dart';
import 'package:motif/motif/net/proxy_client.dart';
import 'package:motif/motif/platform/services.dart';
import 'package:motif/motif/state/app/app_state.dart';
import 'package:motif/motif/state/persistence/stores.dart';
import 'package:motif/motif/ui/app.dart';
import 'package:motif/motif/ui/screens/session_list_screen.dart';
import 'package:motif/motif/ui/integration/app_codex_screen.dart';
import 'package:motif/motif/ui/screens/session_screen.dart';
import 'package:motif/motif/ui/theme/motif_theme.dart';
import 'package:motif/motif/ui/widgets/top_toast.dart';
import 'package:motif/motif/ui/widgets/notification_banner.dart';
import 'package:motif/motif/state/app/motif_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/test_server_transport.dart';

class _CreatingServerFixture {
  _CreatingServerFixture({this.live = true, this.onConnect});

  final List<(String, String?)> created = [];
  final List<Map<String, Object?>> createPayloads = [];

  final bool live;
  final TestServerConnect? onConnect;
  List<SessionInfo> _sessions = [];
  List<SessionInfo> get sessions => _sessions;
  set sessions(Iterable<SessionInfo> value) => _sessions = [...value];
  int refreshes = 0;
  late final TestServerTransport transport = TestServerTransport(
    live: live,
    onConnect: onConnect,
    onCall: handleServerCall,
  );

  Future<Map<String, Object?>> handleServerCall(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    switch (method) {
      case 'capture.targets':
        return {
          'available': true,
          'displays': [
            {
              'id': 'display:1',
              'name': 'Desktop only',
              'width': 1280,
              'height': 720,
            },
          ],
        };
      case 'session.create':
        final name = params['name']! as String;
        final workdir = params['workdir'] as String?;
        created.add((name, workdir));
        createPayloads.add(Map<String, Object?>.from(params));
        sessions.add(SessionInfo(name: name, workdir: workdir));
        return {
          'session': {'name': name, 'workdir': ?workdir},
        };
      case 'session.list':
        refreshes++;
        return {
          'sessions': [
            for (final session in sessions)
              {
                'name': session.name,
                'custom_name': session.customName,
                'workdir': session.workdir,
              },
          ],
        };
      default:
        return const {};
    }
  }
}

class _StoppedTailscale extends TailscaleService {
  @override
  Future<void> start({String? authKey}) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<String> resolveHost(String host) async => host;

  @override
  Future<List<TailscalePeer>> discoverPeers() async => const [];

  @override
  Future<TailscalePingResult> pingMotifServer({
    required String host,
    required int port,
    Duration timeout = const Duration(seconds: 5),
  }) async => const TailscalePingResult.unreachable('Tailscale off');

  @override
  ProxySettings? get loopbackProxy => null;
}

Future<AppState> _appStateFor(
  Map<String, _CreatingServerFixture> fixtures,
) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final app = AppState(
    servers: ServerStore(prefs),
    terminalSettings: TerminalSettingsStore(prefs),
    commands: QuickCommandStore(prefs),
    push: PushSettingsStore(prefs),
    platform: PlatformServices.defaults(),
    serverTransportFactory: (server) => fixtures[server.id]!.transport,
  );
  for (final entry in fixtures.entries) {
    await app.servers.add(
      MotifServer(id: entry.key, name: entry.key, host: '127.0.0.1'),
    );
    app.serverInstance(entry.key);
  }
  return app;
}

Future<AppState> _appState(_CreatingServerFixture motif) async {
  return _appStateFor({'server-1': motif});
}

Future<AppState> _pumpSessionList(
  WidgetTester tester,
  _CreatingServerFixture motif,
) async {
  final app = await _appState(motif);
  await tester.pumpWidget(
    MotifScope(
      appState: app,
      child: MaterialApp(
        theme: motifTheme(Brightness.dark),
        // Match the production banner above the navigator, including routes
        // pushed after the session list has finished building.
        builder: (_, child) => NotificationBannerHost(app: app, child: child!),
        home: const MotifToastHost(child: SessionListScreen()),
      ),
    ),
  );
  await tester.pump();
  return app;
}

Future<void> _pumpUntilSessionScreen(WidgetTester tester) async {
  for (var attempt = 0; attempt < 20; attempt++) {
    await tester.pump(const Duration(milliseconds: 50));
    if (find.byType(SessionScreen).evaluate().isNotEmpty) return;
  }
}

Future<void> _disposeSessionScreen(WidgetTester tester, AppState app) async {
  await tester.pumpWidget(const SizedBox.shrink());
  app.dispose();
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  testWidgets('Sessions respects both landscape insets exactly once', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(844, 390);
    t.view.padding = t.view.viewPadding = const FakeViewPadding(
      left: 58,
      right: 34,
      bottom: 21,
    );
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetPadding);
    addTearDown(t.view.resetViewPadding);
    final app = await _pumpSessionList(t, _CreatingServerFixture());
    final list = find.byType(RefreshIndicator);
    expect(t.getRect(list).left, 58);
    expect(t.getRect(list).right, 810);
    t.view.physicalSize = const Size(390, 844);
    t.view.padding = t.view.viewPadding = const FakeViewPadding(
      top: 58,
      bottom: 34,
    );
    await t.pumpAndSettle();
    expect(t.getRect(list).width, 390);
    await _disposeSessionScreen(t, app);
  });

  testWidgets('async connection replaces the connect empty state', (
    tester,
  ) async {
    final connectGate = Completer<void>();
    final motif = _CreatingServerFixture(
      live: false,
      onConnect: (_, {required force}) async {
        await connectGate.future;
        return const PingInfo(service: 'motif-server', version: 'test');
      },
    );

    await _pumpSessionList(tester, motif);

    expect(find.text('Connect server-1'), findsOneWidget);
    await tester.tap(find.text('Connect server-1'));
    await tester.pump();
    expect(find.text('Connecting…'), findsOneWidget);

    connectGate.complete();
    await tester.pumpAndSettle();

    expect(find.text('Connect server-1'), findsNothing);
    expect(find.text('Terminal'), findsOneWidget);
    expect(find.text('Remote Desktop'), findsNothing);
    expect(find.text('No sessions yet'), findsNothing);
    expect(motif.transport.connectCalls, 1);
    expect(motif.refreshes, 1);
  });

  testWidgets('Terminal creates one workspace on demand even on double tap', (
    tester,
  ) async {
    final motif = _CreatingServerFixture();
    final app = await _pumpSessionList(tester, motif);
    expect(motif.created, isEmpty);
    expect(find.text('Create terminal session'), findsNothing);
    expect(find.byType(Dismissible), findsNothing);
    await tester.tap(find.text('Terminal'));
    await tester.tap(find.text('Terminal'));
    await _pumpUntilSessionScreen(tester);
    expect(motif.created, [('terminal', '~')]);
    expect(
      tester.widget<SessionScreen>(find.byType(SessionScreen)).session,
      'terminal',
    );
    await _disposeSessionScreen(tester, app);
  });

  for (final names in [
    ['dev'],
    ['dev', 'terminal'],
    ['prod', 'dev'],
  ]) {
    testWidgets('Terminal reuses a workspace from $names', (tester) async {
      final motif = _CreatingServerFixture()
        ..sessions = names.map((name) => SessionInfo(name: name));
      final app = await _pumpSessionList(tester, motif);
      expect(find.text('dev'), findsNothing);
      expect(find.text('Terminal'), findsOneWidget);
      await tester.tap(find.text('Terminal'));
      await _pumpUntilSessionScreen(tester);
      expect(motif.created, isEmpty);
      expect(
        tester.widget<SessionScreen>(find.byType(SessionScreen)).session,
        names.last,
      );
      await _disposeSessionScreen(tester, app);
    });
  }

  testWidgets('Codex-only server connects without listing terminals', (
    tester,
  ) async {
    final motif = _CreatingServerFixture(
      live: false,
      onConnect: (_, {required force}) async => const PingInfo(
        service: 'motif-server',
        version: 'test',
        capabilities: ['session_features_v1', 'codex_v1'],
      ),
    );
    final app = await _pumpSessionList(tester, motif);
    await tester.tap(find.text('Connect server-1'));
    await tester.pumpAndSettle();
    expect(find.text('Codex'), findsOneWidget);
    expect(find.text('Terminal'), findsNothing);
    expect(find.text('Remote Desktop'), findsNothing);
    expect(motif.refreshes, 0);
    await _disposeSessionScreen(tester, app);
  });

  for (final platform in [
    TargetPlatform.iOS,
    TargetPlatform.macOS,
    TargetPlatform.linux,
  ]) {
    testWidgets('Desktop-only server respects client support on $platform', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      try {
        final motif = _CreatingServerFixture();
        motif.transport.lastPing = const PingInfo(
          service: 'motif-server',
          version: 'test',
          capabilities: [
            'session_features_v1',
            'desktop_hevc_v1',
            'desktop_session_v1',
          ],
        );
        final app = await _pumpSessionList(tester, motif);
        expect(
          find.text('Remote Desktop'),
          platform == TargetPlatform.linux ? findsNothing : findsOneWidget,
        );
        expect(find.text('Terminal'), findsNothing);
        expect(find.text('Codex'), findsNothing);
        if (platform != TargetPlatform.linux) {
          await tester.tap(find.text('Remote Desktop'));
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('desktop-display-display:1')),
            findsOneWidget,
          );
          expect(motif.refreshes, 0);
          expect(app.existingWorkspace('server-1', 'terminal'), isNull);
        }
        expect(motif.created, isEmpty);
        await _disposeSessionScreen(tester, app);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  for (final supported in [false, true]) {
    testWidgets('Android desktop entry requires HEVC: $supported', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      const channel = MethodChannel('motif/desktop');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'supported');
        return supported;
      });
      try {
        final motif = _CreatingServerFixture();
        motif.transport.lastPing = const PingInfo(
          service: 'motif-server',
          version: 'test',
          capabilities: [
            'session_features_v1',
            'terminal_v1',
            'desktop_hevc_v1',
          ],
        );
        final app = await _pumpSessionList(tester, motif);
        await tester.pumpAndSettle();
        expect(
          find.text('Remote Desktop'),
          supported ? findsOneWidget : findsNothing,
        );
        expect(find.text('Terminal'), findsOneWidget);
        await _disposeSessionScreen(tester, app);
      } finally {
        messenger.setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets('Codex is a server-level entry when capability is present', (
    tester,
  ) async {
    final motif = _CreatingServerFixture();
    motif.transport.lastPing = const PingInfo(
      service: 'motif-server',
      version: 'test',
      capabilities: ['codex_v1'],
    );
    final app = await _pumpSessionList(tester, motif);

    expect(find.byKey(const ValueKey('open-codex-server-1')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('open-codex-server-1')));
    await tester.pumpAndSettle();

    expect(motif.createPayloads, isEmpty);
    expect(find.byType(AppCodexScreen), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
  });

  testWidgets('groups sessions by connected server', (tester) async {
    final dev = _CreatingServerFixture()
      ..sessions = const [SessionInfo(name: 'dev-shell', workdir: '~/dev')];
    final prod = _CreatingServerFixture()
      ..sessions = const [SessionInfo(name: 'prod-shell', workdir: '~/prod')];
    prod.transport.lastPing = const PingInfo(
      service: 'motif-server',
      version: 'test',
      capabilities: ['session_features_v1', 'codex_v1'],
    );
    final app = await _appStateFor({'dev': dev, 'prod': prod});

    await tester.pumpWidget(
      MotifScope(
        appState: app,
        child: MaterialApp(
          theme: motifTheme(Brightness.dark),
          home: const SessionListScreen(),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('DEV'), findsOneWidget);
    expect(find.text('PROD'), findsOneWidget);
    expect(find.byKey(const ValueKey('open-terminal-dev')), findsOneWidget);
    expect(find.byKey(const ValueKey('open-terminal-prod')), findsNothing);
    expect(find.byKey(const ValueKey('open-codex-dev')), findsNothing);
    expect(find.byKey(const ValueKey('open-codex-prod')), findsOneWidget);
    expect(find.text('Remote Desktop'), findsNothing);
    await _disposeSessionScreen(tester, app);
  });

  testWidgets('refreshes one server from section header action', (
    tester,
  ) async {
    final dev = _CreatingServerFixture()
      ..sessions = const [SessionInfo(name: 'dev-shell')];
    final prod = _CreatingServerFixture()
      ..sessions = const [SessionInfo(name: 'prod-shell')];
    final app = await _appStateFor({'dev': dev, 'prod': prod});

    await tester.pumpWidget(
      MotifScope(
        appState: app,
        child: MaterialApp(
          theme: motifTheme(Brightness.dark),
          home: const SessionListScreen(),
        ),
      ),
    );
    await tester.pump();
    dev.refreshes = 0;
    prod.refreshes = 0;

    await tester.tap(find.byKey(const ValueKey('refresh-server-sessions-dev')));
    await tester.pumpAndSettle();

    expect(dev.refreshes, 1);
    expect(prod.refreshes, 0);
  });

  testWidgets('pull to refresh reloads all connected server sessions', (
    tester,
  ) async {
    final dev = _CreatingServerFixture()
      ..sessions = const [SessionInfo(name: 'dev-shell')];
    final prod = _CreatingServerFixture()
      ..sessions = const [SessionInfo(name: 'prod-shell')];
    final app = await _appStateFor({'dev': dev, 'prod': prod});

    await tester.pumpWidget(
      MotifScope(
        appState: app,
        child: MaterialApp(
          theme: motifTheme(Brightness.dark),
          home: const SessionListScreen(),
        ),
      ),
    );
    await tester.pump();
    dev.refreshes = 0;
    prod.refreshes = 0;

    await tester.drag(find.byType(ListView), const Offset(0, 360));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(dev.refreshes, 1);
    expect(prod.refreshes, 1);
  });

  testWidgets('refreshes sessions after returning from another page', (
    tester,
  ) async {
    final dev = _CreatingServerFixture()
      ..sessions = const [SessionInfo(name: 'dev-shell')];
    final app = await _appStateFor({'dev': dev});

    await tester.pumpWidget(
      MotifScope(
        appState: app,
        child: MaterialApp(
          theme: motifTheme(Brightness.dark),
          navigatorObservers: [motifRouteObserver],
          home: const SessionListScreen(),
        ),
      ),
    );
    await tester.pump();
    dev.refreshes = 0;

    Navigator.of(
      tester.element(find.byType(SessionListScreen)),
    ).push(MaterialPageRoute<void>(builder: (_) => const Text('Other page')));
    await tester.pumpAndSettle();
    expect(find.text('Other page'), findsOneWidget);

    Navigator.of(tester.element(find.text('Other page'))).pop();
    await tester.pumpAndSettle();

    expect(dev.refreshes, 1);
  });

  testWidgets('empty state guides Tailscale setup before connecting', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final app = AppState(
      servers: ServerStore(prefs),
      terminalSettings: TerminalSettingsStore(prefs),
      commands: QuickCommandStore(prefs),
      push: PushSettingsStore(prefs),
      platform: PlatformServices(
        tailscale: _StoppedTailscale(),
        speech: NoopSpeechService(),
        push: NoopPushService(),
      ),
    );
    await app.servers.add(
      const MotifServer(
        id: 'server-1',
        name: 'Tailnet Dev',
        host: 'motifd-dev.tail.ts.net',
        kind: ServerKind.tailscale,
      ),
    );

    await tester.pumpWidget(
      MotifScope(
        appState: app,
        child: MaterialApp(
          theme: motifTheme(Brightness.dark),
          home: const SessionListScreen(),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Tailscale setup'), findsOneWidget);
    expect(
      find.text('Start Tailscale to reach tailnet servers.'),
      findsOneWidget,
    );

    await tester.tap(find.text('Setup Reach Via'));
    await tester.pumpAndSettle();

    expect(find.text('Setup Tailscale'), findsWidgets);
    expect(find.text('Connect with browser'), findsOneWidget);
  });
}
