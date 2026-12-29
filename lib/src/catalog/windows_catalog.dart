part of 'catalog_page.dart';

EdgeInsets _windowsListInsets(
  BuildContext context, {
  double top = 12,
  double bottom = 24,
}) {
  final gutter = AppLayout.windowsGutter(context);
  return EdgeInsets.fromLTRB(gutter, top, gutter, bottom);
}

class _WindowsTabs extends StatelessWidget {
  const _WindowsTabs({
    required this.labels,
    required this.selected,
    required this.onChanged,
  });
  final List<String> labels;
  final int selected;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: 42,
      child: SingleChildScrollView(
        primary: false,
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (index, label) in labels.indexed)
              Padding(
                padding: EdgeInsets.only(
                  right: index == labels.length - 1 ? 0 : 10,
                ),
                child: Semantics(
                  button: true,
                  selected: index == selected,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(9),
                    onTap: () => onChanged(index),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const SizedBox(height: 4),
                          Text(
                            label,
                            maxLines: 1,
                            textScaler: MediaQuery.textScalerOf(
                              context,
                            ).clamp(maxScaleFactor: 1.45),
                            style: Theme.of(context).textTheme.titleSmall
                                ?.copyWith(
                                  color: index == selected
                                      ? scheme.primary
                                      : scheme.onSurfaceVariant,
                                  fontWeight: index == selected
                                      ? FontWeight.w800
                                      : FontWeight.w500,
                                  fontSize: 15,
                                  height: 1.3,
                                ),
                          ),
                          const SizedBox(height: 5),
                          Container(
                            width: 20,
                            height: 3,
                            decoration: BoxDecoration(
                              color: index == selected
                                  ? scheme.primary
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(3),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _WindowsCatalogHeader extends StatelessWidget {
  const _WindowsCatalogHeader({
    required this.kind,
    required this.selected,
    required this.onSort,
    required this.filters,
    required this.expanded,
    required this.onToggle,
    required this.onReset,
  });

  final MetadataHubKind kind;
  final CatalogSortMode selected;
  final ValueChanged<CatalogSortMode> onSort;
  final _FilterSelection filters;
  final bool expanded;
  final VoidCallback onToggle;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final current = [
      if (filters.type != '全部') filters.type,
      if (filters.language != '全部') filters.language,
      if (filters.year != '全部') filters.year,
      if (filters.playback != _PlaybackFilter.all) filters.playback.label,
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 540;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text(
                  kind.destination.label,
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontSize: compact ? 17 : 20,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                SizedBox(width: compact ? 10 : 20),
                Expanded(
                  child: _WindowsTabs(
                    labels: [
                      for (final mode in CatalogSortMode.values) mode.label,
                    ],
                    selected: selected.index,
                    onChanged: (i) => onSort(CatalogSortMode.values[i]),
                  ),
                ),
                if (current.isNotEmpty)
                  IconButton(
                    icon: const Icon(Icons.restart_alt_rounded, size: 18),
                    tooltip: '重置筛选',
                    onPressed: onReset,
                  ),
                TextButton.icon(
                  key: const ValueKey('windowsFilters'),
                  onPressed: onToggle,
                  icon: Icon(
                    expanded
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.tune_rounded,
                    size: 18,
                  ),
                  label: Text(expanded ? '收起' : '筛选'),
                ),
              ],
            ),
            if (current.isNotEmpty && !expanded)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  current.join('  ·  '),
                  style: theme.textTheme.bodySmall,
                ),
              ),
          ],
        );
      },
    );
  }
}

class _WindowsFilterRow extends StatelessWidget {
  const _WindowsFilterRow({
    required this.title,
    required this.values,
    required this.selected,
    required this.onChanged,
  });
  final String title;
  final List<String> values;
  final String selected;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 54,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(
                title,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
          Expanded(
            child: Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                for (final value in values)
                  Semantics(
                    selected: selected == value,
                    button: true,
                    child: Material(
                      color: selected == value
                          ? scheme.primary.withValues(
                              alpha: context.isDarkMode ? .16 : .10,
                            )
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: () {
                          if (value != selected) onChanged(value);
                        },
                        child: Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: value.endsWith('年') ? 8 : 10,
                            vertical: 6,
                          ),
                          child: Text(
                            value.endsWith('年')
                                ? value.substring(0, value.length - 1)
                                : value,
                            semanticsLabel: value,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: selected == value
                                  ? scheme.primary
                                  : scheme.onSurface,
                              fontSize: 13,
                              fontWeight: selected == value
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
