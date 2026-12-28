import 'package:flutter/material.dart';

import 'app_chrome.dart';

/// Both the profile and the settings hub present a title and current value.
/// Profile entries on phones sit in one group, while hub entries keep a card.
class SettingsShortcut extends StatelessWidget {
  const SettingsShortcut({
    super.key,
    required this.icon,
    required this.accent,
    required this.title,
    required this.value,
    required this.onTap,
    this.hub = false,
  });

  final IconData icon;
  final Color accent;
  final String title;
  final String value;
  final VoidCallback onTap;
  final bool hub;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = context.isDarkMode;
    final compact = MediaQuery.sizeOf(context).width < 760;
    final grouped = !hub && compact;
    final padding = hub
        ? EdgeInsets.symmetric(
            horizontal: compact ? 12 : 16,
            vertical: compact ? 12 : 15,
          )
        : EdgeInsets.symmetric(
            horizontal: compact ? 4 : 12,
            vertical: compact ? 11 : 10,
          );
    final radius = BorderRadius.circular(AppRadius.md);
    return Material(
      color: grouped
          ? Colors.transparent
          : scheme.surfaceContainerHigh.withValues(
              alpha: dark ? (hub ? 0.56 : 0.58) : 0.72,
            ),
      borderRadius: grouped ? radius : null,
      shape: grouped
          ? null
          : RoundedRectangleBorder(
              borderRadius: radius,
              side: BorderSide(
                color: scheme.outlineVariant.withValues(
                  alpha: hub ? 0.48 : 0.45,
                ),
              ),
            ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: padding,
          child: Row(
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: dark ? 0.18 : 0.12),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: accent.withValues(
                      alpha: dark ? (hub ? 0.34 : 0.32) : 0.22,
                    ),
                  ),
                ),
                child: SizedBox.square(
                  dimension: compact ? 38 : (hub ? 42 : 36),
                  child: Icon(
                    icon,
                    color: accent,
                    size: hub && !compact ? 22 : 20,
                  ),
                ),
              ),
              SizedBox(width: hub && !compact ? 14 : 12),
              Expanded(
                child: Column(
                  mainAxisSize: hub ? MainAxisSize.max : MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    SizedBox(height: hub ? 3 : 2),
                    Text(
                      value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (hub && compact) const SizedBox(width: 8),
              if (!hub || compact)
                Icon(
                  Icons.chevron_right_rounded,
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.65),
                  size: 20,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

Widget settingsGrid(List<SettingsShortcut> tiles) => LayoutBuilder(
  builder: (context, constraints) {
    final width = constraints.maxWidth;
    final hub = tiles.firstOrNull?.hub ?? false;
    if (!hub && tiles.isNotEmpty && AppLayout.isWindows(context)) {
      // Each profile group fills its own rows. Split four as 2+2, not 3+1.
      const gap = 8.0;
      final scale = MediaQuery.textScalerOf(context).scale(14);
      final minWidth = 192 + (scale - 14).clamp(0.0, 14.0) * 7;
      final capacity = ((width + gap) / (minWidth + gap)).floor().clamp(
        1,
        tiles.length,
      );
      final rows = (tiles.length / capacity).ceil();
      final columns = (tiles.length / rows).ceil();
      return Column(
        spacing: gap,
        children: [
          for (var i = 0; i < tiles.length; i += columns)
            Row(
              spacing: gap,
              children: [
                for (final tile in tiles.skip(i).take(columns))
                  Expanded(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 76),
                      child: tile,
                    ),
                  ),
              ],
            ),
        ],
      );
    }
    final columns = hub
        ? (width >= 1080
              ? 4
              : width >= 760
              ? 3
              : 2)
        : (width / 195).floor().clamp(3, 5);
    final gap = hub ? 12.0 : 8.0;
    return GridView.count(
      crossAxisCount: columns,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      mainAxisSpacing: gap,
      crossAxisSpacing: gap,
      childAspectRatio: hub ? 2.5 : 3.15,
      children: tiles,
    );
  },
);

class SettingsMetricRow extends StatelessWidget {
  const SettingsMetricRow({
    super.key,
    required this.items,
    this.boxKey,
    this.borderColor,
  });

  final List<(String, int)> items;
  final Key Function(String label)? boxKey;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final box = BoxDecoration(
      color: theme.colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(8),
      border: Border.all(
        color: borderColor ?? theme.colorScheme.outlineVariant,
      ),
    );
    final number = theme.textTheme.headlineSmall?.copyWith(
      color: context.ink,
      fontWeight: FontWeight.w900,
    );
    final caption = theme.textTheme.bodySmall?.copyWith(
      color: context.inkMuted,
    );
    return Row(
      children: [
        for (final (index, (label, count)) in items.indexed) ...[
          if (index > 0) const SizedBox(width: 10),
          Expanded(
            child: DecoratedBox(
              key: boxKey?.call(label),
              decoration: box,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: Column(
                  spacing: 2,
                  children: [
                    Text('$count', style: number),
                    Text(label, style: caption),
                  ],
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// A rail has an optional leading icon and a trailing value. Links use a
/// count, category selectors a badge, and device status is read-only.
class SettingsRailRow extends StatelessWidget {
  const SettingsRailRow({
    super.key,
    required this.title,
    required this.value,
    this.icon,
    this.onTap,
    this.selected,
  });

  final String title;
  final String value;
  final IconData? icon;
  final VoidCallback? onTap;
  final bool? selected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final readOnly = onTap == null;
    final row = Padding(
      padding: readOnly
          ? const EdgeInsets.only(bottom: 12)
          : const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          if (icon != null) ...[
            Icon(
              icon,
              color: readOnly ? context.inkMuted : theme.colorScheme.primary,
            ),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Text(
              title,
              maxLines: readOnly ? 1 : null,
              overflow: readOnly ? TextOverflow.ellipsis : null,
              style: theme.textTheme.labelLarge?.copyWith(
                color: selected == false ? context.inkMuted : context.ink,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          if (selected case final active?)
            SmallBadge(label: value, active: active)
          else
            Text(
              value,
              style: readOnly
                  ? theme.textTheme.bodySmall?.copyWith(
                      color: value == '在线' || value == '已登录'
                          ? AppColors.success
                          : context.inkMuted,
                    )
                  : theme.textTheme.labelLarge?.copyWith(
                      color: context.inkMuted,
                      fontWeight: FontWeight.w900,
                    ),
            ),
        ],
      ),
    );
    if (readOnly) return row;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: row,
    );
  }
}

/// A desktop rail is built only when the chrome has room to display it.
class SettingsStatusRail extends StatelessWidget {
  const SettingsStatusRail({
    super.key,
    required this.title,
    this.subtitle,
    required this.values,
    required this.noteTitle,
    required this.notes,
    this.highlight = false,
    this.accent,
  });

  final String title;
  final String? subtitle;
  final List<(IconData?, String, String)> values;
  final String noteTitle;
  final List<String> notes;
  final bool highlight;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tint = accent ?? theme.colorScheme.primary;
    final heading = theme.textTheme.labelLarge?.copyWith(
      color: context.ink,
      fontWeight: FontWeight.w800,
    );
    final body = theme.textTheme.bodySmall?.copyWith(color: context.inkMuted);
    return settingsRail([
      settingsPanel(
        title,
        [
          for (final (icon, label, value) in values)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Row(
                children: [
                  if (icon != null) ...[
                    Icon(icon, color: tint, size: 18),
                    const SizedBox(width: 8),
                  ],
                  Expanded(child: Text(label, style: heading)),
                  SmallBadge(label: value, active: highlight),
                ],
              ),
            ),
        ],
        subtitle: subtitle,
        gap: 14,
      ),
      const SizedBox(height: 14),
      settingsPanel(noteTitle, [
        for (final note in notes)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 8,
              children: [
                Icon(Icons.check_circle_outline, size: 16, color: tint),
                Expanded(child: Text(note, style: body)),
              ],
            ),
          ),
      ]),
    ]);
  }
}

Widget settingsRail(List<Widget> panels) => ListView(
  padding: const EdgeInsets.fromLTRB(0, 6, 20, 24),
  children: panels,
);

Widget settingsPanel(
  String title,
  List<Widget> rows, {
  String? subtitle,
  double gap = 12,
  bool center = false,
}) => AppPanel(
  child: Column(
    crossAxisAlignment: center
        ? CrossAxisAlignment.center
        : CrossAxisAlignment.start,
    children: [
      SectionTitle(title: title, subtitle: subtitle),
      SizedBox(height: gap),
      ...rows,
    ],
  ),
);
