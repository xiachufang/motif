import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'desktop_stream_settings.dart';
import 'desktop_view.dart';
import 'virtual_desktop.dart';

import '../../models/motif_proto.dart';
import '../../net/desktop_connection.dart';
import '../../state/server/remote_desktop_controller.dart';
import '../theme/motif_theme.dart';

bool get supportsRemoteDesktopClient =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.macOS);

Future<void> showRemoteDesktop(
  BuildContext context,
  RemoteDesktop desktop, {
  required String serverId,
}) async {
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) =>
          _CaptureTargetPicker(desktop: desktop, serverId: serverId),
    ),
  );
}

class _CaptureTargetPicker extends StatefulWidget {
  const _CaptureTargetPicker({required this.desktop, required this.serverId});
  final String serverId;
  final RemoteDesktop desktop;

  @override
  State<_CaptureTargetPicker> createState() => _CaptureTargetPickerState();
}

class _CaptureTargetPickerState extends State<_CaptureTargetPicker> {
  CaptureTargetsResult? _targets;
  Object? _error;
  bool _loading = true;
  static const _fpsKey = 'desktop.fps';
  int _fps = 60;
  DesktopEncoder _encoder = DesktopEncoder.bitrate;
  String get _encoderKey => 'desktop.encoder.${widget.serverId}';
  SharedPreferences? _prefs;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final targets = await widget.desktop.captureTargets();
      if (!mounted) return;
      if (_prefs == null) {
        _prefs = await SharedPreferences.getInstance();
        final savedEncoder = _prefs!.getString(_encoderKey);
        if (savedEncoder == 'auto') {
          unawaited(
            _prefs!.setString(_encoderKey, DesktopEncoder.bitrate.name),
          );
        }
        _encoder = DesktopEncoder.values.firstWhere(
          (mode) => mode.name == savedEncoder,
          orElse: () => DesktopEncoder.bitrate,
        );
        final saved = _prefs!.getInt(_fpsKey);
        if (saved != null && desktopFrameRates.contains(saved)) _fps = saved;
      }
      if (!mounted) return;
      setState(() {
        _targets = targets;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error;
        _loading = false;
      });
    }
  }

  bool get _supportsQuality => widget.desktop.supports('desktop_quality_v1');

  DesktopEncoder? get _requestedEncoder {
    if (!widget.desktop.supports('desktop_encoder_v1')) {
      return null;
    }
    if (_encoder == DesktopEncoder.quality && !_supportsQuality) {
      return DesktopEncoder.bitrate;
    }
    return _encoder;
  }

  void _setEncoder(DesktopEncoder mode) {
    setState(() => _encoder = mode);
    unawaited(_prefs?.setString(_encoderKey, mode.name));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.motif;
    return Scaffold(
      key: const ValueKey('capture-target-picker'),
      backgroundColor: c.background,
      appBar: AppBar(
        title: const Text('Remote Desktop'),
        backgroundColor: c.background,
        surfaceTintColor: Colors.transparent,
        actions: [
          IconButton(
            key: const ValueKey('refresh-capture-targets'),
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh targets',
            onPressed: _loading ? null : () => unawaited(_load()),
          ),
        ],
      ),
      body: SafeArea(top: false, child: _buildBody(context)),
    );
  }

  Widget _buildBody(BuildContext context) {
    final c = context.motif;
    if (_loading && _targets == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error case final error?) {
      return _CaptureMessage(
        icon: Icons.error_outline,
        iconColor: c.danger,
        title: 'Could not load displays',
        detail: '$error',
        action: FilledButton.icon(
          onPressed: () => unawaited(_load()),
          icon: const Icon(Icons.refresh),
          label: const Text('Retry'),
        ),
      );
    }

    final targets = _targets;
    if (targets == null || !targets.available) {
      return _CaptureMessage(
        icon: Icons.monitor_outlined,
        iconColor: c.textTertiary,
        title: 'Remote Desktop is unavailable',
        detail:
            targets?.reason ??
            'Enable live desktop control on the Mac and reconnect.',
      );
    }

    final open = supportsRemoteDesktopClient ? widget.desktop.display : null;
    if (open == null) {
      return _CaptureMessage(
        icon: Icons.monitor_outlined,
        iconColor: c.textTertiary,
        title: 'Remote Desktop is unavailable',
        detail: 'Enable live desktop control on the Mac and reconnect.',
      );
    }
    final requestedEncoder = _requestedEncoder;
    void openDisplay(CaptureTarget target) {
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => DesktopView(
            target: target,
            cancelOpen: widget.desktop.close,
            open: (display) =>
                open(display, fps: _fps, encoder: requestedEncoder),
          ),
        ),
      );
    }

    final virtual = widget.desktop.supports('desktop_virtual_v1')
        ? widget.desktop.virtualDisplay
        : null;
    if (virtual == null && targets.displays.isEmpty) {
      return _CaptureMessage(
        icon: Icons.layers_clear_outlined,
        iconColor: c.textTertiary,
        title: 'No displays found',
        detail:
            targets.reason ?? 'Check the server screen-recording permission.',
        action: FilledButton.icon(
          onPressed: () => unawaited(_load()),
          icon: const Icon(Icons.refresh),
          label: const Text('Refresh'),
        ),
      );
    }

    return Column(
      children: [
        if (targets.reason case final reason?)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(
              MotifSpacing.lg,
              MotifSpacing.sm,
              MotifSpacing.lg,
              0,
            ),
            padding: const EdgeInsets.all(MotifSpacing.md),
            decoration: BoxDecoration(
              color: c.warning.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(MotifRadius.xs),
            ),
            child: Text(
              reason,
              style: MotifType.subhead.copyWith(color: c.textSecondary),
            ),
          ),
        Expanded(
          child: ListView(
            primary: true,
            padding: const EdgeInsets.only(bottom: MotifSpacing.lg),
            children: [
              if (virtual != null)
                ListTile(
                  leading: const Icon(Icons.phone_iphone),
                  title: const Text('Virtual display'),
                  subtitle: const Text(
                    'Set orientation, resolution and frame rate',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => showVirtualDesktop(
                    context,
                    virtual,
                    cancelOpen: widget.desktop.close,
                    encoder: requestedEncoder,
                    onEncoder: _setEncoder,
                    supportsQuality: _supportsQuality,
                    supportsMirror: widget.desktop.supports(
                      'desktop_mirror_v1',
                    ),
                    supportsNarrow: widget.desktop.supports(
                      'desktop_narrow_1x_v1',
                    ),
                  ),
                ),
              if (targets.displays.isNotEmpty) ...[
                Row(
                  children: [
                    const Expanded(child: _CaptureSectionLabel('Displays')),
                    Flexible(
                      flex: 2,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: Tooltip(
                          message: 'Display settings',
                          child: TextButton.icon(
                            icon: const Icon(Icons.tune_rounded, size: 18),
                            label: Text(
                              requestedEncoder == null
                                  ? '$_fps FPS'
                                  : '$_fps FPS · ${requestedEncoder.summary}',
                              style: MotifType.subhead,
                            ),
                            onPressed: () => showDisplaySettings(
                              context,
                              fps: _fps,
                              encoder: requestedEncoder,
                              supportsQuality: _supportsQuality,
                              onEncoder: _setEncoder,
                              onRate: (rate) {
                                setState(() => _fps = rate);
                                unawaited(_prefs?.setInt(_fpsKey, rate));
                              },
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                for (final target in targets.displays)
                  ListTile(
                    key: ValueKey('desktop-display-${target.id}'),
                    leading: const Icon(Icons.monitor_outlined),
                    title: Text(
                      target.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '${target.width} × ${target.height}${target.primary ? " · Primary" : ""}',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => openDisplay(target),
                  ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _CaptureSectionLabel extends StatelessWidget {
  const _CaptureSectionLabel(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        MotifSpacing.lg,
        MotifSpacing.lg,
        MotifSpacing.lg,
        MotifSpacing.xs,
      ),
      child: Text(
        label.toUpperCase(),
        style: MotifType.overline.copyWith(color: context.motif.textTertiary),
      ),
    );
  }
}

class _CaptureMessage extends StatelessWidget {
  const _CaptureMessage({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.detail,
    this.action,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final String detail;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final c = context.motif;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(MotifSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: iconColor),
            const SizedBox(height: MotifSpacing.md),
            Text(
              title,
              textAlign: TextAlign.center,
              style: MotifType.headline.copyWith(color: c.textSecondary),
            ),
            const SizedBox(height: MotifSpacing.xs),
            Text(
              detail,
              textAlign: TextAlign.center,
              style: MotifType.subhead.copyWith(color: c.textTertiary),
            ),
            if (action != null) ...[
              const SizedBox(height: MotifSpacing.lg),
              action!,
            ],
          ],
        ),
      ),
    );
  }
}
