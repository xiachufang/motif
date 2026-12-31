import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:cupertino_ui/cupertino_ui.dart'
    show CupertinoSlidingSegmentedControl;
import 'package:material_ui/material_ui.dart';

import '../../net/desktop_connection.dart';
import '../theme/motif_theme.dart';

const desktopFrameRates = [30, 60, 120];

extension DesktopEncoderSummary on DesktopEncoder {
  String get summary => switch (this) {
    DesktopEncoder.bitrate => 'Bitrate',
    DesktopEncoder.quality => 'Quality',
    DesktopEncoder.original => 'Original',
  };
}

Future<void> showDisplaySettings(
  BuildContext context, {
  required int fps,
  required DesktopEncoder? encoder,
  required bool supportsQuality,
  required ValueChanged<int> onRate,
  required ValueChanged<DesktopEncoder> onEncoder,
}) {
  Widget panel(BuildContext context) => StatefulBuilder(
    builder: (context, update) => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 8, 4),
          child: Row(
            children: [
              const Expanded(
                child: Text('Display settings', style: MotifType.title),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Done'),
              ),
            ],
          ),
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: DesktopStreamSettings(
              fps: fps,
              encoder: encoder,
              supportsQuality: supportsQuality,
              onRate: (value) {
                update(() => fps = value);
                onRate(value);
              },
              onEncoder: (value) {
                update(() => encoder = value);
                onEncoder(value);
              },
            ),
          ),
        ),
      ],
    ),
  );
  if (defaultTargetPlatform == TargetPlatform.macOS) {
    return showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        backgroundColor: context.motif.surface,
        child: SizedBox(width: 420, child: panel(context)),
      ),
    );
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: context.motif.surface,
    builder: (context) => SafeArea(top: false, child: panel(context)),
  );
}

class DesktopStreamSettings extends StatelessWidget {
  const DesktopStreamSettings({
    super.key,
    required this.fps,
    required this.encoder,
    required this.supportsQuality,
    required this.onRate,
    required this.onEncoder,
    this.displayOptions,
  });
  final int fps;
  final DesktopEncoder? encoder;
  final bool supportsQuality;
  final ValueChanged<int> onRate;
  final ValueChanged<DesktopEncoder> onEncoder;
  final Widget? displayOptions;

  @override
  Widget build(BuildContext context) {
    final c = context.motif;
    final hint = MotifType.subhead.copyWith(
      color: c.textSecondary,
      height: 1.35,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('Frame rate limit', style: MotifType.headline),
        const SizedBox(height: 10),
        CupertinoSlidingSegmentedControl<int>(
          groupValue: fps,
          thumbColor: c.accent,
          backgroundColor: c.border,
          onValueChanged: (value) {
            if (value != null) onRate(value);
          },
          children: {
            for (final rate in desktopFrameRates)
              rate: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  '$rate FPS',
                  style: MotifType.subhead.copyWith(
                    color: fps == rate ? c.textOnAccent : c.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          },
        ),
        ?displayOptions,
        if (encoder != null) ...[
          const SizedBox(height: 20),
          const Text('HEVC encoding', style: MotifType.headline),
          const SizedBox(height: 4),
          Text('Shared by all displays on this server.', style: hint),
          const SizedBox(height: 8),
          for (final mode in DesktopEncoder.values)
            if (mode != DesktopEncoder.quality || supportsQuality)
              Material(
                color: encoder == mode
                    ? c.accent.withValues(alpha: .10)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(12),
                clipBehavior: Clip.antiAlias,
                child: ListTile(
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 3,
                  ),
                  title: Text(mode.label, style: MotifType.headline),
                  subtitle: Text(switch (mode) {
                    DesktopEncoder.bitrate => 'Default for everyday use. Adapts the bitrate as the screen changes.',
                    DesktopEncoder.quality =>
                      'Prioritizes detail. Bandwidth use can vary.',
                    DesktopEncoder.original =>
                      'Uses standard HEVC without TailVision refinements.',
                  }, style: hint),
                  selected: encoder == mode,
                  selectedColor: c.accent,
                  trailing: Icon(
                    encoder == mode
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    size: 21,
                    color: encoder == mode ? c.accent : c.textTertiary,
                  ),
                  onTap: () => onEncoder(mode),
                ),
              ),
        ],
      ],
    );
  }
}
