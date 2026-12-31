import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart'
    show CupertinoSlidingSegmentedControl;
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/motif_proto.dart';
import '../../net/desktop_connection.dart';
import '../theme/motif_theme.dart';
import 'desktop_view.dart';
import 'desktop_stream_settings.dart';

enum _Preset {
  large('Larger text', 110),
  standard('Standard', 100),
  compact('Compact', 85),
  space('More space', 70),
  custom('Custom', null);

  const _Preset(this.label, this.percent);
  final String label;
  final int? percent;
}

typedef _Mode = ({
  int w,
  int h,
  bool retina,
  int fps,
  DesktopEncoder? encoder,
  bool mirror,
});

/// Size in logical points first, then apply the pixel density. Respect the
/// window server's minimum canvas by scaling both dimensions together.
(int, int) _desktopSize(
  Size safe,
  bool landscape,
  double textScale,
  bool narrow,
  bool retina,
) {
  // These 2x modes work on WindowServer even when 480-point modes fail.
  final minShort = retina ? 1080 : (landscape || !narrow ? 480 : 400);
  final minLong = retina ? 1664 : (landscape ? 640 : 768);
  final ratio = safe.isEmpty ? 1.0 : safe.longestSide / safe.shortestSide;
  final requested = safe.shortestSide * (retina ? 2 : 1) / textScale;
  final minimum = math.max(minShort.toDouble(), minLong / ratio);
  final maximum = math.min(2880 / ratio, math.sqrt(4000000 / ratio));
  // Anchor the shorter dimension first, then round its proportional partner.
  // Leave room for the long side when rounding near the total pixel cap.
  final desired = math.min(maximum, math.max(minimum, requested));
  final short = ((desired / 2).round() * 2).clamp(minShort, 2000);
  final maxLong = math.min(2880, 4000000 ~/ short) & ~1;
  final long = ((short * ratio / 2).round() * 2).clamp(minLong, maxLong);
  return landscape ? (long, short) : (short, long);
}

Size _safeSize(BuildContext context) =>
    MediaQuery.viewPaddingOf(context).deflateSize(MediaQuery.sizeOf(context));

const _pref = 'desktop.virtual.v1';

Future<void> showVirtualDesktop(
  BuildContext context,
  VirtualDesktopOpener open, {
  Future<void> Function()? cancelOpen,
  DesktopEncoder? encoder = DesktopEncoder.bitrate,
  ValueChanged<DesktopEncoder>? onEncoder,
  bool supportsQuality = false,
  bool supportsNarrow = false,
  bool supportsMirror = false,
}) async {
  final prefs = await SharedPreferences.getInstance();
  if (!context.mounted) return;
  final result = await Navigator.of(context).push<_Mode>(
    MaterialPageRoute(
      builder: (_) => _Options(
        prefs: prefs,
        encoder: encoder,
        onEncoder: onEncoder,
        supportsQuality: supportsQuality,
        supportsNarrow: supportsNarrow,
        supportsMirror: supportsMirror,
      ),
    ),
  );
  if (result == null || !context.mounted) return;
  // Freeze the preview dimensions. Rotation only changes the local viewport.
  final (width, height) = (result.w, result.h);
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => DesktopView(
        cancelOpen: cancelOpen,
        target: CaptureTarget(
          id: 'display:0',
          name: 'Motif Mobile',
          width: width,
          height: height,
        ),
        open: (_) => open(
          width,
          height,
          result.retina,
          result.fps,
          mirror: result.mirror,
          encoder: result.encoder,
        ),
      ),
    ),
  );
}

class _Options extends StatefulWidget {
  const _Options({
    required this.prefs,
    required this.encoder,
    required this.onEncoder,
    required this.supportsQuality,
    required this.supportsNarrow,
    required this.supportsMirror,
  });
  final bool supportsMirror;
  final bool supportsNarrow;
  final SharedPreferences prefs;
  final DesktopEncoder? encoder;
  final ValueChanged<DesktopEncoder>? onEncoder;
  final bool supportsQuality;
  @override
  State<_Options> createState() => _OptionsState();
}

class _OptionsState extends State<_Options> {
  late final TextEditingController _w, _h;
  late bool _retina;
  late bool _presetRetina;
  late bool _mirror;
  bool? _landscape;
  late int _fps;
  late DesktopEncoder? _encoder = widget.encoder;
  late _Preset _preset;
  bool _expanded = false;
  final _qualityKey = GlobalKey();

  void _toggleQuality() {
    FocusScope.of(context).unfocus();
    setState(() => _expanded = !_expanded);
    if (_expanded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final section = _qualityKey.currentContext;
        if (section != null) {
          Scrollable.ensureVisible(
            section,
            alignment: 0,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
          );
        }
      });
    }
  }

  @override
  void initState() {
    super.initState();
    final saved = widget.prefs.getStringList(_pref);
    final values = saved != null && saved.length >= 4
        ? saved
        : ['standard', '1920', '1080', 'true'];
    _preset = _Preset.values.firstWhere(
      (p) => p.name == values[0],
      orElse: () => _Preset.standard,
    );
    _w = TextEditingController(text: values[1]);
    _h = TextEditingController(text: values[2]);
    _retina = values[3] == 'true';
    _presetRetina = values.length > 7 && values[7] == 'true';
    _mirror = values.length < 7 || values[6] != 'extend';
    final rate = values.length > 5
        ? int.tryParse(values[5])
        : widget.prefs.getInt('desktop.fps');
    _fps = rate != null && desktopFrameRates.contains(rate) ? rate : 60;
    if (values.length >= 5) {
      _landscape = values[4] == 'landscape';
    } else if (_preset == _Preset.custom) {
      _landscape = _customLandscape;
    } else {
      _landscape = null;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _landscape ??= MediaQuery.orientationOf(context) == Orientation.landscape;
  }

  bool? get _customLandscape {
    final w = int.tryParse(_w.text);
    final h = int.tryParse(_h.text);
    if (w == null || h == null || w == h) return null;
    return w > h;
  }

  void _orient(bool landscape) {
    _landscape = landscape;
    final custom = _customLandscape;
    if (custom != null && custom != landscape) {
      final width = _w.text;
      _w.text = _h.text;
      _h.text = width;
    }
  }

  @override
  void dispose() {
    _w.dispose();
    _h.dispose();
    super.dispose();
  }

  Widget _dimension(String label, TextEditingController controller) => Expanded(
    child: TextField(
      controller: controller,
      keyboardType: TextInputType.number,
      maxLength: 4,
      onTapOutside: (_) => FocusScope.of(context).unfocus(),
      onChanged: (_) =>
          setState(() => _landscape = _customLandscape ?? _landscape),
      decoration: InputDecoration(labelText: label, counterText: ''),
    ),
  );
  @override
  Widget build(BuildContext context) {
    final landscape = _landscape!;
    final safe = _safeSize(context);
    final percent = _preset.percent;
    final textScale = percent == null ? null : percent / 100;
    final (w, h) = textScale == null
        ? (int.tryParse(_w.text) ?? 0, int.tryParse(_h.text) ?? 0)
        : _desktopSize(
            safe,
            landscape,
            textScale,
            widget.supportsNarrow,
            _presetRetina,
          );
    final supportsRetina = textScale != null || math.min(w, h) >= 960;
    final retina = textScale != null
        ? _presetRetina
        : supportsRetina && _retina;
    final minWidth = widget.supportsNarrow && h >= 768 ? 400 : 480;
    final valid =
        w >= minWidth &&
        h >= 480 &&
        [w, h].every((v) => v <= 2880 && v.isEven) &&
        w * h <= 4000000;
    final factor = retina ? 2 : 1;
    final effectiveScale = !valid
        ? 1.0
        : math.min(
                safe.shortestSide / math.min(w, h),
                safe.longestSide / math.max(w, h),
              ) *
              factor;
    final c = context.motif;
    Widget heading(String title) => Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        title,
        style: MotifType.body.copyWith(
          fontWeight: FontWeight.w600,
          color: c.textPrimary,
        ),
      ),
    );
    Widget segments<T extends Object>(
      T selected,
      Map<T, Widget> items,
      ValueChanged<T> change,
    ) => CupertinoSlidingSegmentedControl<T>(
      groupValue: selected,
      backgroundColor: c.border,
      thumbColor: c.accent,
      children: {
        for (final item in items.entries)
          item.key: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: DefaultTextStyle(
              style: MotifType.subhead.copyWith(
                fontWeight: item.key == selected
                    ? FontWeight.w600
                    : FontWeight.w400,
                color: item.key == selected ? c.textOnAccent : c.textSecondary,
              ),
              child: item.value,
            ),
          ),
      },
      onValueChanged: (value) {
        if (value != null) setState(() => change(value));
      },
    );
    final mirror = widget.supportsMirror && _mirror;
    final hint = MotifType.subhead.copyWith(color: c.textSecondary);
    final frame = _DisplayPreview(
      width: w,
      height: h,
      valid: valid,
      factor: factor,
      effectiveScale: effectiveScale,
    );
    Widget choice(IconData icon, String title, bool active) => Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, size: 19, color: active ? c.textOnAccent : c.textSecondary),
        const SizedBox(width: 6),
        Flexible(child: Text(title)),
      ],
    );
    final controls = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.supportsMirror) ...[
          heading('Display mode'),
          segments<bool>(mirror, {
            true: choice(Icons.content_copy_rounded, 'Mirror', mirror),
            false: choice(Icons.add_to_queue_rounded, 'Extend', !mirror),
          }, (value) => _mirror = value),
          const SizedBox(height: 8),
          Text(
            mirror
                ? 'All Mac screens will mirror this display. Windows may move.'
                : 'Move windows to Motif Mobile. Your main display stays unchanged.',
            style: hint,
          ),
        ] else
          Text(
            'Extend only. Update Motif on your Mac to use Mirror.',
            style: hint,
          ),
        const SizedBox(height: 20),
        heading('Orientation'),
        segments<bool>(landscape, {
          false: choice(Icons.stay_current_portrait, 'Portrait', !landscape),
          true: choice(Icons.stay_current_landscape, 'Landscape', landscape),
        }, _orient),
        const SizedBox(height: 22),
        Material(
          color: c.surface,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              PopupMenuButton<_Preset>(
                tooltip: 'Choose desktop size',
                initialValue: _preset,
                onSelected: (p) => setState(() {
                  _preset = p;
                  if (p == _Preset.custom) _orient(landscape);
                }),
                itemBuilder: (_) => [
                  for (final item in _Preset.values)
                    CheckedPopupMenuItem(
                      value: item,
                      checked: item == _preset,
                      child: Row(
                        children: [
                          Expanded(child: Text(item.label)),
                          if (item.percent != null)
                            Text('${item.percent}%', style: hint),
                        ],
                      ),
                    ),
                ],
                child: _OptionRow(
                  icon: Icons.text_fields,
                  label: 'Desktop size',
                  value: percent == null
                      ? 'Custom'
                      : '${_preset.label} · $percent%',
                  chevron: Icons.unfold_more,
                ),
              ),
              if (_preset == _Preset.custom) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                  child: Row(
                    children: [
                      _dimension('Width', _w),
                      const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 12),
                        child: Text('×'),
                      ),
                      _dimension('Height', _h),
                    ],
                  ),
                ),
                if (!valid)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    child: Text(
                      'Use even dimensions of at least $minWidth × 480, up to 2880 per side and 4 million pixels.',
                      style: hint.copyWith(color: c.danger),
                    ),
                  ),
              ],
              const Divider(height: 1, indent: 16),
              Column(
                key: _qualityKey,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Semantics(
                    button: true,
                    expanded: _expanded,
                    child: InkWell(
                      onTap: _toggleQuality,
                      child: _OptionRow(
                        icon: Icons.tune_rounded,
                        label: 'Quality',
                        value: '$_fps FPS · ${retina ? "HiDPI" : "1×"}',
                        chevron: _expanded
                            ? Icons.expand_less
                            : Icons.expand_more,
                      ),
                    ),
                  ),
                  if (_expanded)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                      child: DesktopStreamSettings(
                        fps: _fps,
                        encoder: widget.onEncoder == null ? null : _encoder,
                        supportsQuality: widget.supportsQuality,
                        onRate: (rate) => setState(() => _fps = rate),
                        onEncoder: (mode) {
                          setState(() => _encoder = mode);
                          widget.onEncoder?.call(mode);
                        },
                        displayOptions: SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('HiDPI'),
                          subtitle: Text(
                            !supportsRetina
                                ? 'Requires at least 960 pixels per side'
                                : textScale == null
                                ? 'Use two pixels per point on each axis.'
                                : 'Sharper text. May reduce text size and use more bandwidth.',
                            style: hint,
                          ),
                          value: retina,
                          onChanged: !supportsRetina
                              ? null
                              : (v) => setState(() {
                                  if (textScale == null) {
                                    _retina = v;
                                  } else {
                                    _presetRetina = v;
                                  }
                                }),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
    final start = SizedBox(
      width: double.infinity,
      height: 48,
      child: FilledButton(
        onPressed: !valid
            ? null
            : () async {
                await widget.prefs.setStringList(_pref, [
                  _preset.name,
                  _w.text,
                  _h.text,
                  '$_retina',
                  landscape ? 'landscape' : 'portrait',
                  '$_fps',
                  _mirror ? 'mirror' : 'extend',
                  '$_presetRetina',
                ]);
                if (context.mounted &&
                    ModalRoute.of(context)?.isCurrent == true) {
                  Navigator.pop(context, (
                    w: w,
                    h: h,
                    retina: retina,
                    fps: _fps,
                    encoder: _encoder,
                    mirror: widget.supportsMirror && _mirror,
                  ));
                }
              },
        child: const Text('Start live desktop'),
      ),
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Virtual display')),
      body: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (context, box) {
            final wide = box.maxWidth >= 680 && box.maxHeight >= 192;
            Widget settings() => SingleChildScrollView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!wide) ...[frame, const SizedBox(height: 22)],
                  controls,
                ],
              ),
            );
            if (wide) {
              return Row(
                children: [
                  Expanded(
                    flex: 4,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 0, 16),
                      child: Column(
                        children: [
                          Expanded(
                            child: Center(
                              child: SingleChildScrollView(child: frame),
                            ),
                          ),
                          const SizedBox(height: 12),
                          start,
                        ],
                      ),
                    ),
                  ),
                  Expanded(flex: 6, child: settings()),
                ],
              );
            }
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Column(
                  children: [
                    Expanded(child: settings()),
                    if (box.maxHeight > 220)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                        child: start,
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _OptionRow extends StatelessWidget {
  const _OptionRow({
    required this.icon,
    required this.label,
    required this.value,
    required this.chevron,
  });
  final IconData icon, chevron;
  final String label, value;
  @override
  Widget build(BuildContext context) {
    final c = context.motif;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
      child: Row(
        children: [
          Icon(icon, size: 21, color: c.accent),
          const SizedBox(width: 12),
          Expanded(flex: 4, child: Text(label, style: MotifType.body)),
          const SizedBox(width: 6),
          Expanded(
            flex: 5,
            child: Text(
              value,
              style: MotifType.subhead.copyWith(color: c.textSecondary),
              textAlign: TextAlign.end,
            ),
          ),
          const SizedBox(width: 6),
          Icon(chevron, color: c.textSecondary, size: 18),
        ],
      ),
    );
  }
}

class _DisplayPreview extends StatelessWidget {
  const _DisplayPreview({
    required this.width,
    required this.height,
    required this.valid,
    required this.factor,
    required this.effectiveScale,
  });
  final int width, height, factor;
  final bool valid;
  final double effectiveScale;
  @override
  Widget build(BuildContext context) {
    final c = context.motif;
    final ratio = valid ? width / height : 1.0;
    final hint = MotifType.subhead.copyWith(color: c.textSecondary);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        children: [
          SizedBox.square(
            dimension: 84,
            child: Center(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOut,
                width: math.min(84.0, 84 * ratio),
                height: math.min(84.0, 84 / ratio),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(color: c.accent, width: 1.5),
                  color: c.accentContainer,
                ),
                alignment: Alignment.center,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    'Aa',
                    style: MotifType.title.copyWith(
                      fontSize: (20 * effectiveScale).clamp(12.0, 26.0),
                      color: c.accent,
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'RESOLUTION',
                  style: MotifType.overline.copyWith(color: c.textSecondary),
                ),
                const SizedBox(height: 5),
                Text(
                  valid ? '$width × $height' : '—',
                  style: MotifType.display,
                ),
                if (valid) ...[
                  const SizedBox(height: 4),
                  if (factor > 1)
                    Text(
                      '${width ~/ factor} × ${height ~/ factor} points',
                      style: hint,
                    ),
                  Text(
                    '16 pt text ≈ ${(16 * effectiveScale).toStringAsFixed(1)} pt',
                    style: hint,
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
