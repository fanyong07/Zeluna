part of 'catalog_page.dart';

class _FilterSelection {
  String type = '全部';
  List<String> tags = const [];
  String region = '全部';
  String language = '全部';
  String year = '全部';
  int? quarter;
  _PlaybackFilter playback = _PlaybackFilter.all;

  int? get yearNumber => int.tryParse(year.replaceAll('年', ''));
  List<String> get summary => [
    if (type != '全部') type,
    ...tags,
    if (region != '全部') region,
    if (language != '全部') language,
    if (year != '全部') year,
    if (quarter != null) _quarters[quarter!],
    if (playback != _PlaybackFilter.all) playback.label,
  ];
  void reset() {
    type = region = language = year = '全部';
    tags = const [];
    quarter = null;
    playback = _PlaybackFilter.all;
  }
}

const _quarters = ['全部', '1–3月', '4–6月', '7–9月', '10–12月'];
const _filmGenres = [
  '剧情',
  '动作',
  '科幻',
  '奇幻',
  '冒险',
  '喜剧',
  '悬疑',
  '爱情',
  '犯罪',
  '惊悚',
  '恐怖',
  '家庭',
  '音乐',
  '战争',
  '历史',
  '纪录',
  '西部',
  '电视电影',
];

class _FilterPanel extends ConsumerWidget {
  const _FilterPanel({
    required this.selection,
    required this.subjects,
    required this.update,
    required this.kind,
    required this.onAnimatedFilms,
  });
  final _FilterSelection selection;
  final List<AnimeSubject> subjects;
  final ValueChanged<VoidCallback> update;
  final MetadataHubKind kind;
  final VoidCallback onAnimatedFilms;

  List<String> get _genres => switch (kind) {
    MetadataHubKind.anime => const [
      '奇幻',
      '喜剧',
      '科幻',
      '音乐',
      '恋爱',
      '冒险',
      '战斗',
      '悬疑',
      '运动',
      '剧情',
      '推理',
      '机战',
      '魔法',
      '日常',
      '历史',
      '恐怖',
      '战争',
      '动作',
      '搞笑',
      '偶像',
      '百合',
      '后宫',
    ],
    MetadataHubKind.series => const [
      '美剧',
      '韩剧',
      '日剧',
      '英剧',
      '剧情',
      '犯罪',
      '悬疑',
      '喜剧',
      '动作冒险',
      '科幻奇幻',
      '家庭',
      '纪录',
      '儿童',
      '战争政治',
      '真人秀',
      '脱口秀',
      '新闻',
      '西部',
      '肥皂剧',
    ],
    MetadataHubKind.movie => _filmGenres,
    MetadataHubKind.animatedFilm => const [
      '奇幻',
      '爱情',
      '冒险',
      '科幻',
      '家庭',
      '喜剧',
      '剧情',
      '动作',
      '音乐',
      '悬疑',
      '惊悚',
      '恐怖',
      '历史',
      '战争',
      '犯罪',
      '西部',
      '纪录',
      '电视电影',
    ],
  };

  bool get _anime => kind == MetadataHubKind.anime;
  List<String> get _quickTags => _anime
      ? const [
          '校园',
          '青春',
          '日常',
          '治愈',
          '乐队',
          '热血',
          '异世界',
          '穿越',
          '原创',
          '漫画改',
          'TV',
          'OVA',
          '轻小说改',
        ]
      : const [
          '成长',
          '友情',
          '校园',
          '时间旅行',
          '平行世界',
          '复仇',
          '侦探',
          '魔法',
          '人工智能',
          '小说改编',
        ];

  Future<void> _chooseTags(BuildContext context, WidgetRef ref) async {
    final before = ref.read(animeControllerProvider).requireValue;
    final scope = _catalogScope(before);
    final result = await showDialog<List<String>>(
      context: context,
      useRootNavigator: false,
      builder: (_) => _CatalogTagPicker(
        bangumi: _anime,
        initial: selection.tags,
        subjects: subjects,
        scope: scope,
      ),
    );
    if (!context.mounted ||
        result == null ||
        listEquals(selection.tags, result)) {
      return;
    }
    final current = ref.read(animeControllerProvider).value;
    if (current == null || _catalogScope(current) != scope) return;
    if (_anime && result.any(theatricalTags.contains)) {
      onAnimatedFilms();
      return;
    }
    final visibility = ContentVisibility(
      showRestricted: current.showRestrictedContent,
    );
    if (result.every((tag) => validCatalogTag(tag, visibility))) {
      update(() => selection.tags = result);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final windows = AppLayout.isWindows(context);
    final compact = !windows && MediaQuery.sizeOf(context).width < 760;
    final scheme = Theme.of(context).colorScheme;
    final year = DateTime.now().year;
    final tags = selection.tags;
    final summary = selection.summary;
    final rows = <Widget>[
      _FilterRow(
        label: '题材',
        values: ['全部', ..._genres],
        selected: {selection.type},
        onChanged: (v) => update(() {
          selection.type = v;
          if (isRegionCatalogGenre(v)) selection.region = '全部';
        }),
      ),
      _FilterRow(
        label: '标签',
        values: {'全部', ...tags, ..._quickTags}.toList(),
        selected: tags.isEmpty ? {'全部'} : tags.toSet(),
        more: () => _chooseTags(context, ref),
        onChanged: (v) {
          if (v != '全部' && !tags.contains(v) && tags.length >= maxCatalogTags) {
            _showToast(context, '最多可以同时选 $maxCatalogTags 个标签');
            return;
          }
          update(
            () => selection.tags = v == '全部'
                ? []
                : tags.contains(v)
                ? ([...tags]..remove(v))
                : [...tags, v],
          );
        },
      ),
      _FilterRow(
        label: '地区',
        values: _anime
            ? const [
                '全部',
                '日本',
                '中国',
                '国产',
                '欧美',
                '美国',
                '韩国',
                '英国',
                '法国',
                '台湾',
                '香港',
                '加拿大',
                '德国',
                '意大利',
              ]
            : {
                '全部',
                '中国大陆',
                '日本',
                '美国',
                '韩国',
                '英国',
                ...catalogRegions.keys,
              }.toList(),
        selected: {selection.region},
        onChanged: (v) => update(() {
          selection.region = v;
          if (isRegionCatalogGenre(selection.type)) selection.type = '全部';
        }),
      ),
      _FilterRow(
        label: '语言',
        values: _anime
            ? const ['全部', '日语', '国语', '英语', '韩语', '其他']
            : const ['全部', '英语', '国语', '日语', '韩语', '其他'],
        selected: {selection.language},
        onChanged: (v) => update(() => selection.language = v),
        allInline: true,
      ),
      _FilterRow(
        label: '年份',
        values: ['全部', for (var y = year; y >= 1900; y--) '$y年'],
        selected: {selection.year},
        onChanged: (v) => update(() {
          selection.year = v;
          if (v == '全部') selection.quarter = null;
        }),
      ),
      _FilterRow(
        label: '季度',
        values: _quarters,
        selected: {_quarters[selection.quarter ?? 0]},
        allInline: true,
        onChanged: (v) => update(() {
          selection.quarter = v == '全部' ? null : _quarters.indexOf(v);
          if (selection.quarter != null && selection.year == '全部') {
            selection.year = '$year年';
          }
        }),
      ),
      _FilterRow(
        label: '播放',
        values: [for (final p in _PlaybackFilter.values) p.label],
        selected: {selection.playback.label},
        allInline: true,
        onChanged: (v) => update(
          () => selection.playback = _PlaybackFilter.values.firstWhere(
            (p) => p.label == v,
          ),
        ),
      ),
    ];
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: windows ? 12 : 8,
        vertical: windows ? 7 : 4,
      ),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadius.md),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final scale = math.max(
            1.0,
            MediaQuery.textScalerOf(context).scale(13) / 13,
          );
          final wide = constraints.maxWidth >= (windows ? 858 : 910) * scale;
          Widget pair(int a, int b, {int left = 6, int right = 4}) => Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: left, child: rows[a]),
              const SizedBox(width: 16),
              Expanded(flex: right, child: rows[b]),
            ],
          );
          if (compact) {
            return Column(
              children: [
                rows[0],
                rows[1],
                Theme(
                  data: Theme.of(
                    context,
                  ).copyWith(dividerColor: Colors.transparent),
                  child: ExpansionTile(
                    key: const ValueKey('mobileMetadataFilters'),
                    dense: true,
                    visualDensity: VisualDensity.compact,
                    tilePadding: const EdgeInsets.symmetric(horizontal: 4),
                    childrenPadding: const EdgeInsets.only(bottom: 6),
                    title: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '更多筛选',
                            style: Theme.of(context).textTheme.labelLarge,
                          ),
                        ),
                        if (summary.isNotEmpty)
                          IconButton(
                            tooltip: '重置筛选',
                            visualDensity: VisualDensity.compact,
                            onPressed: () => update(selection.reset),
                            icon: const Icon(
                              Icons.restart_alt_rounded,
                              size: 18,
                            ),
                          ),
                      ],
                    ),
                    subtitle: summary.isEmpty
                        ? null
                        : Text(
                            summary.join(' · '),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                    children: rows.skip(2).toList(),
                  ),
                ),
              ],
            );
          }
          return Column(
            children: [
              if (wide) ...[
                pair(0, 3, left: 55, right: 45),
                rows[1],
                pair(2, 5, left: 55, right: 45),
                pair(4, 6, left: 55, right: 45),
              ] else ...[
                rows[0],
                rows[1],
                rows[2],
                rows[4],
                if (constraints.maxWidth >= 730 * scale)
                  pair(3, 6, left: 65, right: 35)
                else ...[
                  rows[3],
                  rows[6],
                ],
                rows[5],
              ],
              if (!windows && summary.isNotEmpty)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: () => update(selection.reset),
                    child: const Text('重置筛选'),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _FilterRow extends StatelessWidget {
  const _FilterRow({
    required this.label,
    required this.values,
    required this.selected,
    required this.onChanged,
    this.more,
    this.allInline = false,
  });
  final String label;
  final List<String> values;
  final Set<String> selected;
  final ValueChanged<String> onChanged;
  final VoidCallback? more;
  final bool allInline;

  Future<void> _choose(BuildContext context) async {
    final chosen = await showDialog<String>(
      context: context,
      useRootNavigator: false,
      builder: (dialog) => AlertDialog(
        title: Text('选择$label'),
        content: SizedBox(
          width: 540,
          child: SingleChildScrollView(
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final value in values)
                  ChoiceChip(
                    label: Text(value),
                    selected: selected.contains(value),
                    onSelected: (_) => Navigator.pop(dialog, value),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (context.mounted && chosen != null && !selected.contains(chosen)) {
      onChanged(chosen);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final windows = AppLayout.isWindows(context);
    return LayoutBuilder(
      key: ValueKey('catalog-filter-$label'),
      builder: (context, constraints) {
        final scale = math.max(
          1.0,
          MediaQuery.textScalerOf(context).scale(13) / 13,
        );
        final compact = !windows && constraints.maxWidth < 620;
        final capacity =
            ((constraints.maxWidth - 126) / (scale * (label == '年份' ? 64 : 60)))
                .floor()
                .clamp(3, 14);
        final visible = compact
            ? _mobileOptions(context, constraints.maxWidth)
            : allInline
            ? values
            : {...values.take(capacity), ...selected}.toList();
        final trailing = more != null || visible.length < values.length;
        final action = TextButton(
          onPressed: more ?? () => _choose(context),
          style: TextButton.styleFrom(
            minimumSize: const Size(0, 36),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            textStyle: Theme.of(context).textTheme.labelLarge,
          ),
          child: Text(
            label == '标签' ? '更多标签' : '更多',
            semanticsLabel: '更多$label',
          ),
        );
        if (windows) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _WindowsFilterRow(
                  title: label,
                  values: visible,
                  selected: selected,
                  onChanged: (v) {
                    if (label == '标签' || !selected.contains(v)) onChanged(v);
                  },
                ),
              ),
              if (trailing) action,
            ],
          );
        }
        final chips = <Widget>[
          for (final value in visible)
            FilterChip(
              label: Text(value, overflow: TextOverflow.ellipsis, maxLines: 1),
              selected: selected.contains(value),
              onSelected: (_) {
                if (label == '标签' || !selected.contains(value)) {
                  onChanged(value);
                }
              },
              showCheckmark: false,
              backgroundColor: scheme.surfaceContainerLow,
              selectedColor: scheme.primary,
              side: BorderSide.none,
              labelStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
                color: selected.contains(value)
                    ? scheme.onPrimary
                    : scheme.onSurface,
                fontWeight: selected.contains(value)
                    ? FontWeight.w700
                    : FontWeight.w500,
              ),
              padding: const EdgeInsets.symmetric(horizontal: 1, vertical: 4),
              labelPadding: const EdgeInsets.symmetric(horizontal: 8),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
        ];
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 7, 8, 0),
                child: Text(
                  label,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Expanded(
                child: Wrap(
                  key: compact ? ValueKey('mobileFilter-$label') : null,
                  spacing: compact ? 0 : 4,
                  runSpacing: 4,
                  children: chips,
                ),
              ),
              if (trailing) action,
            ],
          ),
        );
      },
    );
  }

  // Show only whole chips before the fixed "more" action. Keep the selected
  // values in the preview whenever possible, including older years.
  List<String> _mobileOptions(BuildContext context, double width) {
    final size = MediaQuery.textScalerOf(
      context,
    ).scale(Theme.of(context).textTheme.labelLarge?.fontSize ?? 14);
    double chipWidth(String value) =>
        19 +
        value.runes.fold<double>(0, (n, r) => n + (r < 128 ? 0.62 : 1)) * size;
    var available = width - 14 - 2 * size;
    if (allInline &&
        values.fold<double>(0, (n, v) => n + chipWidth(v)) <= available) {
      return values;
    }
    available -= 14 + (label == '标签' ? 4 : 2) * size;
    final result = <String>[];
    for (final v in {'全部', ...selected, ...values}) {
      final w = chipWidth(v);
      if (w > available && result.isNotEmpty) break;
      result.add(v);
      available -= w;
    }
    return result;
  }
}
