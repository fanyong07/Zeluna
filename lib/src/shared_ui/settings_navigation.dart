import 'package:flutter/material.dart';

import 'app_chrome.dart';

/// Both the profile and the settings hub present a title and current value.
/// Profile entries on phones sit in one group, while hub entries keep a card.
class SettingsShortcut extends StatelessWidget {
  const SettingsShortcut.hub({
    super.key,
    required this.icon,
    required this.accent,
    required this.title,
    required this.value,
    required this.onTap,
  }) : _hub = true;

  const SettingsShortcut.profile({
    super.key,
    required this.icon,
    required this.accent,
    required this.title,
    required this.value,
    required this.onTap,
  }) : _hub = false;

  final IconData icon;
  final Color accent;
  final String title;
  final String value;
  final VoidCallback onTap;
  final bool _hub;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = context.isDarkMode;
    final compact = MediaQuery.sizeOf(context).width < 760;
    final grouped = !_hub && compact;
    final padding = _hub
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
              alpha: dark ? (_hub ? 0.56 : 0.58) : 0.72,
            ),
      borderRadius: grouped ? radius : null,
      shape: grouped
          ? null
          : RoundedRectangleBorder(
              borderRadius: radius,
              side: BorderSide(
                color: scheme.outlineVariant.withValues(
                  alpha: _hub ? 0.48 : 0.45,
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
                      alpha: dark ? (_hub ? 0.34 : 0.32) : 0.22,
                    ),
                  ),
                ),
                child: SizedBox.square(
                  dimension: compact ? 38 : (_hub ? 42 : 36),
                  child: Icon(
                    icon,
                    color: accent,
                    size: _hub && !compact ? 22 : 20,
                  ),
                ),
              ),
              SizedBox(width: _hub && !compact ? 14 : 12),
              Expanded(
                child: Column(
                  mainAxisSize: _hub ? MainAxisSize.max : MainAxisSize.min,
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
                    SizedBox(height: _hub ? 3 : 2),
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
              if (_hub && compact) const SizedBox(width: 8),
              if (!_hub || compact)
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
                  children: [
                    Text('$count', style: number),
                    const SizedBox(height: 2),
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
    Widget panel(Widget header, double gap, List<Widget> rows) => AppPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          header,
          SizedBox(height: gap),
          ...rows,
        ],
      ),
    );
    return ListView(
      padding: const EdgeInsets.fromLTRB(0, 6, 20, 24),
      children: [
        panel(SectionTitle(title: title, subtitle: subtitle), 14, [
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
        ]),
        const SizedBox(height: 14),
        panel(SectionTitle(title: noteTitle), 12, [
          for (final note in notes)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.check_circle_outline, size: 16, color: tint),
                  const SizedBox(width: 8),
                  Expanded(child: Text(note, style: body)),
                ],
              ),
            ),
        ]),
      ],
    );
  }
}
