import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:motif/motif/models/settings.dart';
import 'package:motif/motif/platform/secret_store.dart';
import 'package:motif/motif/platform/services.dart';
import 'package:motif/motif/state/app/app_state.dart';
import 'package:motif/motif/state/persistence/stores.dart';
import 'package:motif/motif/ui/screens/session_list_settings_sheet.dart';
import 'package:motif/motif/ui/theme/motif_theme.dart';
import 'package:motif/motif/state/app/motif_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  testWidgets('shows appearance, push notifications, and log export settings', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final app = await AppState.load(
      platform: PlatformServices(
        tailscale: NoopTailscaleService(),
        speech: NoopSpeechService(),
        push: NoopPushService(),
        secrets: MemorySecretStore(),
      ),
    );
    addTearDown(app.dispose);

    await tester.pumpWidget(
      MotifScope(
        appState: app,
        child: MaterialApp(
          theme: motifTheme(Brightness.light),
          home: const Scaffold(body: SessionListSettingsSheet()),
        ),
      ),
    );

    expect(find.text('DARK MODE'), findsOneWidget);
    expect(find.text('System'), findsOneWidget);
    expect(find.text('Light'), findsOneWidget);
    expect(find.text('Dark'), findsOneWidget);
    expect(find.text('Push notifications'), findsOneWidget);
    expect(find.text('Export logs'), findsOneWidget);
  });

  testWidgets('updates and persists the selected dark mode', (tester) async {
    final app = await _pumpSettings(tester);
    addTearDown(app.dispose);

    SegmentedButton<TerminalThemeSetting> selector() =>
        tester.widget(find.byKey(const ValueKey('dark-mode-selector')));

    expect(selector().selected, {TerminalThemeSetting.system});

    await tester.tap(find.text('Dark'));
    await tester.pumpAndSettle();

    expect(app.terminalSettings.settings.theme, TerminalThemeSetting.dark);
    expect(selector().selected, {TerminalThemeSetting.dark});

    final prefs = await SharedPreferences.getInstance();
    expect(
      TerminalSettingsStore(prefs).settings.theme,
      TerminalThemeSetting.dark,
    );
  });

  testWidgets('client settings omit Mac server permissions', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final app = await _pumpSettings(tester);
    addTearDown(app.dispose);
    expect(find.text('Screen Recording'), findsNothing);
    expect(find.text('Accessibility'), findsNothing);
    expect(find.text('Push notifications'), findsOneWidget);
    expect(find.text('Export logs'), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });
}

Future<AppState> _pumpSettings(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues({});
  final app = await AppState.load(
    platform: PlatformServices(
      tailscale: NoopTailscaleService(),
      speech: NoopSpeechService(),
      push: NoopPushService(),
      secrets: MemorySecretStore(),
    ),
  );
  await tester.pumpWidget(
    MotifScope(
      appState: app,
      child: MaterialApp(
        theme: motifTheme(Brightness.light),
        home: Scaffold(
          // AdaptiveModal supplies this scrolling frame in production.
          body: SingleChildScrollView(child: const SessionListSettingsSheet()),
        ),
      ),
    ),
  );
  await tester.pump();
  return app;
}
