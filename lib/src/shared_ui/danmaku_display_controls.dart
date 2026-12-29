import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../domain/anime_models.dart';
import 'app_design.dart';

/// Shared controls for the player drawer and the full settings page.
/// Changes use the existing account-scoped settings persistence path.
class DanmakuDisplayControls extends StatelessWidget {
  const DanmakuDisplayControls({
    super.key,
    required this.settings,
    required this.onChanged,
    this.theater = false,
  });

  final DanmakuSettings settings;
  final Future<void> Function(DanmakuSettings) onChanged;
  final bool theater;

  Future<void> _save(BuildContext context, DanmakuSettings value) async {
    try {
      await onChanged(value);
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('弹幕设置未保存，请重试')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final ink = theater ? AppColors.theaterInk : colors.onSurface;
    final muted = theater ? AppColors.theaterMuted : colors.onSurfaceVariant;
    final accent = theater ? AppColors.primary2 : colors.primary;
    Widget slider(
      String label,
      String key,
      double value,
      double min,
      double max,
      int divisions,
      String valueLabel,
      DanmakuSettings Function(double) update,
    ) => Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(label, style: TextStyle(color: ink, fontSize: 13)),
              ),
              Text(valueLabel, style: TextStyle(color: muted, fontSize: 12)),
            ],
          ),
          SizedBox(
            height: 38,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
              ),
              child: Slider(
                key: ValueKey(key),
                value: value.clamp(min, max),
                min: min,
                max: max,
                divisions: divisions,
                activeColor: accent,
                semanticFormatterCallback: (_) => '$label $valueLabel',
                onChanged: (v) => _save(context, update(v)),
              ),
            ),
          ),
        ],
      ),
    );
    Widget mode(String label, bool blocked, DanmakuSettings value) => Expanded(
      child: Semantics(
        toggled: blocked,
        child: OutlinedButton(
          key: ValueKey('danmakuBlock$label'),
          onPressed: () => _save(context, value),
          style: OutlinedButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: const Size(0, 40),
            foregroundColor: blocked ? accent : ink,
            backgroundColor: blocked
                ? accent.withValues(alpha: .15)
                : Colors.transparent,
            side: BorderSide(
              color: blocked ? accent : muted.withValues(alpha: .35),
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (blocked) ...[
                const Icon(Icons.check_rounded, size: 12),
                const SizedBox(width: 2),
              ],
              Text(label, style: const TextStyle(fontSize: 12)),
            ],
          ),
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile.adaptive(
            key: const ValueKey('playerDanmakuEnabled'),
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text('显示弹幕', style: TextStyle(color: ink, fontSize: 14)),
            subtitle: Text(
              settings.enabled ? '即时生效，自动保存' : '已关闭，设置仍会保留',
              style: TextStyle(color: muted, fontSize: 11),
            ),
            value: settings.enabled,
            activeTrackColor: accent,
            onChanged: (v) => _save(context, settings.copyWith(enabled: v)),
          ),
          Divider(height: 16, color: muted.withValues(alpha: .2)),
          slider(
            '透明度',
            'danmakuOpacity',
            settings.opacity,
            .2,
            1,
            16,
            '${(settings.opacity * 100).round()}%',
            (v) => settings.copyWith(opacity: v),
          ),
          const SizedBox(height: 8),
          Text('显示区域', style: TextStyle(color: ink, fontSize: 13)),
          const SizedBox(height: 8),
          LayoutBuilder(
            builder: (context, constraints) => Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                for (final entry in <double, String>{
                  .25: '1/4屏',
                  .5: '半屏',
                  .75: '3/4屏',
                  1: '全屏',
                }.entries)
                  SizedBox(
                    width: (constraints.maxWidth - 15) / 4,
                    child: Semantics(
                      selected: (settings.displayArea - entry.key).abs() < .01,
                      child: OutlinedButton(
                        key: ValueKey('danmakuArea${entry.key}'),
                        onPressed: () => _save(
                          context,
                          settings.copyWith(displayArea: entry.key),
                        ),
                        style: OutlinedButton.styleFrom(
                          padding: EdgeInsets.zero,
                          minimumSize: const Size(0, 36),
                          foregroundColor:
                              (settings.displayArea - entry.key).abs() < .01
                              ? accent
                              : ink,
                          backgroundColor:
                              (settings.displayArea - entry.key).abs() < .01
                              ? accent.withValues(alpha: .13)
                              : Colors.transparent,
                          side: BorderSide(
                            color:
                                (settings.displayArea - entry.key).abs() < .01
                                ? accent
                                : muted.withValues(alpha: .3),
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(6),
                          ),
                        ),
                        child: Text(
                          entry.value,
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          slider(
            '字号',
            'danmakuFontSize',
            settings.fontSize,
            12,
            28,
            16,
            settings.fontSize.round().toString(),
            (v) => settings.copyWith(fontSize: v),
          ),
          slider(
            '速度',
            'danmakuSpeed',
            settings.speed,
            .5,
            2,
            6,
            '${settings.speed.toStringAsFixed(2).replaceFirst(RegExp(r'0$'), '')}×',
            (v) => settings.copyWith(speed: v),
          ),
          const SizedBox(height: 8),
          Text('屏蔽类型', style: TextStyle(color: ink, fontSize: 13)),
          const SizedBox(height: 4),
          Row(
            children: [
              mode(
                '滚动',
                settings.blockScroll,
                settings.copyWith(blockScroll: !settings.blockScroll),
              ),
              const SizedBox(width: 6),
              mode(
                '顶部',
                settings.blockTop,
                settings.copyWith(blockTop: !settings.blockTop),
              ),
              const SizedBox(width: 6),
              mode(
                '底部',
                settings.blockBottom,
                settings.copyWith(blockBottom: !settings.blockBottom),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text('选中的类型将不再显示', style: TextStyle(color: muted, fontSize: 11)),
          const SizedBox(height: 12),
          Text('时间轴微调', style: TextStyle(color: ink, fontSize: 13)),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  key: const ValueKey('danmakuOffsetMinus'),
                  onPressed: settings.timeOffsetSeconds > -10
                      ? () => _save(
                          context,
                          settings.copyWith(
                            timeOffsetSeconds: (settings.timeOffsetSeconds - .5)
                                .clamp(-10, 10),
                          ),
                        )
                      : null,
                  style: OutlinedButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, 36),
                    foregroundColor: ink,
                    side: BorderSide(color: muted.withValues(alpha: .3)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(6),
                    ),
                  ),
                  child: const Text('-0.5s', style: TextStyle(fontSize: 12)),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Tooltip(
                  message: '点击归零',
                  child: OutlinedButton(
                    key: const ValueKey('danmakuOffsetReset'),
                    onPressed: () =>
                        _save(context, settings.copyWith(timeOffsetSeconds: 0)),
                    style: OutlinedButton.styleFrom(
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(0, 36),
                      foregroundColor: settings.timeOffsetSeconds != 0
                          ? accent
                          : ink,
                      backgroundColor: settings.timeOffsetSeconds != 0
                          ? accent.withValues(alpha: .13)
                          : Colors.transparent,
                      side: BorderSide(
                        color: settings.timeOffsetSeconds != 0
                            ? accent
                            : muted.withValues(alpha: .3),
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6),
                      ),
                    ),
                    child: Text(
                      '${settings.timeOffsetSeconds > 0 ? '+' : ''}${settings.timeOffsetSeconds.toStringAsFixed(1)}s',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: OutlinedButton(
                  key: const ValueKey('danmakuOffsetPlus'),
                  onPressed: settings.timeOffsetSeconds < 10
                      ? () => _save(
                          context,
                          settings.copyWith(
                            timeOffsetSeconds: (settings.timeOffsetSeconds + .5)
                                .clamp(-10, 10),
                          ),
                        )
                      : null,
                  style: OutlinedButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, 36),
                    foregroundColor: ink,
                    side: BorderSide(color: muted.withValues(alpha: .3)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(6),
                    ),
                  ),
                  child: const Text('+0.5s', style: TextStyle(fontSize: 12)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '正值延后出现 · 负值提前出现 · 点中间归零',
            style: TextStyle(color: muted, fontSize: 11),
          ),
          const SizedBox(height: 12),
          Text('同屏密度', style: TextStyle(color: ink, fontSize: 13)),
          const SizedBox(height: 6),
          LayoutBuilder(
            builder: (context, constraints) => Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                for (final (count, label) in const [
                  (12, '稀疏(12)'),
                  (24, '适中(24)'),
                  (48, '较密(48)'),
                  (0, '不限(0)'),
                ])
                  SizedBox(
                    width: (constraints.maxWidth - 15) / 4,
                    child: Semantics(
                      selected: settings.maxOnScreen == count,
                      child: OutlinedButton(
                        key: ValueKey('danmakuDensity$count'),
                        onPressed: () => _save(
                          context,
                          settings.copyWith(maxOnScreen: count),
                        ),
                        style: OutlinedButton.styleFrom(
                          padding: EdgeInsets.zero,
                          minimumSize: const Size(0, 36),
                          foregroundColor: settings.maxOnScreen == count
                              ? accent
                              : ink,
                          backgroundColor: settings.maxOnScreen == count
                              ? accent.withValues(alpha: .13)
                              : Colors.transparent,
                          side: BorderSide(
                            color: settings.maxOnScreen == count
                                ? accent
                                : muted.withValues(alpha: .3),
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(6),
                          ),
                        ),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 2),
                            child: Text(
                              label,
                              style: const TextStyle(fontSize: 11),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              key: const ValueKey('danmakuResetDisplay'),
              onPressed: () => _save(
                context,
                DanmakuSettings(
                  enabled: settings.enabled,
                  blockKeywords: settings.blockKeywords,
                ),
              ),
              child: const Text('恢复默认显示', style: TextStyle(fontSize: 12)),
            ),
          ),
        ],
      ),
    );
  }
}

enum DanmakuIconKind { on, off, settings }

/// The open corner of the same caption frame carries a status or settings mark.
/// Labels and tap targets belong to the buttons, independent of the artwork.
class DanmakuControlIcon extends StatelessWidget {
  const DanmakuControlIcon(this.kind, {super.key});
  final DanmakuIconKind kind;

  @override
  Widget build(BuildContext context) {
    final side = AppLayout.isWindows(context) ? 24.0 : 20.0;
    return CustomPaint(
      key: ValueKey(switch (kind) {
        DanmakuIconKind.on => 'danmakuOnIcon',
        DanmakuIconKind.off => 'danmakuOffIcon',
        DanmakuIconKind.settings => 'danmakuSettingsIcon',
      }),
      size: Size.square(side),
      painter: _DanmakuIconPainter(kind),
    );
  }
}

class _DanmakuIconPainter extends CustomPainter {
  const _DanmakuIconPainter(this.kind);
  final DanmakuIconKind kind;

  // Draw the strokes of 弹 at icon scale, without a dependency on platform
  // font hinting, character fallback or accessibility text scaling.
  static final _letter = Path()
    ..moveTo(4.9, 6.8)
    ..lineTo(8, 6.8)
    ..lineTo(8, 9.8)
    ..lineTo(5.3, 9.8)
    ..lineTo(5, 12.6)
    ..lineTo(8.2, 12.6)
    ..lineTo(7.9, 15.6)
    ..quadraticBezierTo(7.8, 16.8, 6, 16.4)
    ..moveTo(10.9, 5.9)
    ..lineTo(11.8, 7.2)
    ..moveTo(15.7, 5.9)
    ..lineTo(14.8, 7.2)
    ..addRect(const Rect.fromLTRB(10.2, 8.5, 16.3, 12.9))
    ..moveTo(10.3, 10.7)
    ..lineTo(16.2, 10.7)
    ..moveTo(9.6, 15)
    ..lineTo(15.9, 15)
    ..moveTo(13.2, 8.5)
    ..lineTo(13.2, 17);
  static final _frame = Path()
    ..moveTo(12.7, 20.1)
    ..lineTo(4.8, 20.1)
    ..quadraticBezierTo(1.3, 20.1, 1.3, 16.6)
    ..lineTo(1.3, 6.4)
    ..quadraticBezierTo(1.3, 2.9, 4.8, 2.9)
    ..lineTo(17.6, 2.9)
    ..quadraticBezierTo(21.1, 2.9, 21.1, 6.4)
    ..lineTo(21.1, 12.2);
  static final _check = Path()
    ..moveTo(15.5, 19)
    ..lineTo(18.1, 21.5)
    ..lineTo(23, 15.8);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = AppColors.theaterInk;
    canvas.drawPath(_frame, stroke);
    canvas.drawPath(_letter, stroke..strokeWidth = 1.25);
    switch (kind) {
      case DanmakuIconKind.on:
        canvas.drawPath(
          _check,
          stroke
            ..color = const Color(0xff65c9ff)
            ..strokeWidth = 2.4,
        );
      case DanmakuIconKind.off:
        canvas.drawLine(
          const Offset(16.2, 21.6),
          const Offset(22.2, 15.6),
          stroke
            ..strokeWidth = 2.1
            ..color = AppColors.primary2,
        );
      case DanmakuIconKind.settings:
        canvas.translate(19.6, 19);
        canvas.drawCircle(Offset.zero, 2.8, stroke..strokeWidth = 1.7);
        for (var i = 0; i < 6; i++) {
          canvas.drawLine(const Offset(0, -3), const Offset(0, -3.9), stroke);
          canvas.rotate(math.pi / 3);
        }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DanmakuIconPainter oldDelegate) =>
      oldDelegate.kind != kind;
}

/// Quick toggle with a 40px touch target, also used by the portrait player.
class DanmakuQuickSwitch extends StatelessWidget {
  const DanmakuQuickSwitch({
    super.key,
    required this.enabled,
    required this.onChanged,
  });
  final bool enabled;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final toggle = onChanged == null ? null : () => onChanged!(!enabled);
    final indicator = DanmakuControlIcon(
      enabled ? DanmakuIconKind.on : DanmakuIconKind.off,
    );
    return Semantics(
      key: const ValueKey('playerDanmakuQuickToggle'),
      label: '弹幕开关',
      toggled: enabled,
      enabled: toggle != null,
      onTap: toggle,
      child: Tooltip(
        message: enabled ? '关闭弹幕' : '开启弹幕',
        excludeFromSemantics: true,
        child: ExcludeSemantics(
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: toggle,
            child: SizedBox(
              width: 40,
              height: 40,
              child: Center(child: indicator),
            ),
          ),
        ),
      ),
    );
  }
}
