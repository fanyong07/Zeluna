part of 'catalog_page.dart';

/// A draft lives inside this modal. Changing the account or content boundary
/// invalidates both the draft and the search input, even before Apply is tapped.
class _CatalogTagPicker extends ConsumerStatefulWidget {
  const _CatalogTagPicker({
    required this.bangumi,
    required this.initial,
    required this.subjects,
    required this.scope,
  });
  final bool bangumi;
  final List<String> initial;
  final List<AnimeSubject> subjects;
  final Object scope;

  @override
  ConsumerState<_CatalogTagPicker> createState() => _CatalogTagPickerState();
}

class _CatalogTagPickerState extends ConsumerState<_CatalogTagPicker> {
  final _search = TextEditingController();
  final _groupScroll = ScrollController();
  final _activeGroup = GlobalKey();
  late final _selected = widget.initial.toSet();
  late final ContentVisibility _visibility;
  late final Map<String, List<String>> _groups;
  String? _section;
  String _term = '';
  bool _showSections = false;

  @override
  void initState() {
    super.initState();
    final state = ref.read(animeControllerProvider).requireValue;
    _visibility = ContentVisibility(
      showRestricted: state.showRestrictedContent,
    );
    final extra = _selected.followedBy(
      bangumiCommunityTags(
        widget.subjects.followedBy(state.homeFeed.index),
        _visibility,
      ),
    );
    _groups = catalogTagGroups(
      bangumi: widget.bangumi,
      visibility: _visibility,
      suggestions: extra.where(
        (v) =>
            !_isInternalMetadataLabel(v) &&
            !const {'tmdb', 'imdb'}.contains(v.toLowerCase()),
      ),
    );
  }

  @override
  void dispose() {
    _search.dispose();
    _groupScroll.dispose();
    super.dispose();
  }

  void _toggle(String tag) {
    if (!validCatalogTag(tag, _visibility)) return;
    setState(() {
      if (!_selected.remove(tag) && _selected.length < maxCatalogTags) {
        _selected.add(tag);
      }
    });
  }

  Widget _choice(String value, {bool custom = false}) {
    final active = _selected.contains(value);
    final available = active || _selected.length < maxCatalogTags;
    return FilterChip(
      key: ValueKey('catalog-choice-$value'),
      label: Text(
        custom ? '使用「$value」' : value,
        overflow: TextOverflow.ellipsis,
      ),
      selected: active,
      onSelected: available ? (_) => _toggle(value) : null,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
  }

  Widget _choices(BuildContext context, String group) {
    final needle = _term.toLowerCase();
    final all = _groups.values.expand((items) => items);
    final matching = needle.isEmpty
        ? _groups[group]!
        : all.where((value) => value.toLowerCase().contains(needle)).toList();
    final film =
        widget.bangumi &&
        (theatricalTags.contains(_term) ||
            (_term.isEmpty && group == '形式') ||
            (_term.isNotEmpty &&
                theatricalTags.any((value) => value.contains(_term))));
    final exact =
        widget.bangumi &&
        !theatricalTags.contains(_term) &&
        validCatalogTag(_term, _visibility) &&
        !_isInternalMetadataLabel(_term) &&
        !matching.any((tag) => tag.toLowerCase() == needle);
    return SingleChildScrollView(
      key: ValueKey((group, _term)),
      primary: false,
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
      child: Wrap(
        spacing: 8,
        runSpacing: 9,
        children: [
          if (exact) _choice(_term, custom: true),
          if (film)
            ActionChip(
              label: const Text('剧场版 · 动画电影'),
              avatar: const Icon(Icons.movie_filter_outlined, size: 17),
              onPressed: () => Navigator.pop(context, ['剧场版']),
            ),
          for (final value in matching) _choice(value),
          if (matching.isEmpty && !exact && !film)
            Text('没有匹配的标签', style: Theme.of(context).textTheme.bodyMedium),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scope = ref.watch(
      animeControllerProvider.select(
        (s) => s.value == null ? null : _catalogScope(s.value!),
      ),
    );
    if (widget.scope != scope) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ModalRoute.isCurrentOf(context) == true) {
          Navigator.pop(context);
        }
      });
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final group = _section ?? _groups.keys.first;
    final width = MediaQuery.sizeOf(context).width;
    final phone = width < 620;
    return Dialog(
      insetPadding: EdgeInsets.symmetric(
        horizontal: phone ? 10 : 32,
        vertical: phone ? 14 : 32,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: 780,
        height: phone ? 620 : 570,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: phone ? 14 : 22,
            vertical: 12,
          ),
          child: LayoutBuilder(
            builder: (context, box) {
              final wide = box.maxWidth >= 580;
              final short = box.maxHeight < 345;
              final sections = [
                for (final entry in _groups.entries)
                  Padding(
                    padding: wide
                        ? const EdgeInsets.only(bottom: 3)
                        : const EdgeInsets.only(right: 6),
                    child: TextButton(
                      style: TextButton.styleFrom(
                        alignment: Alignment.centerLeft,
                        backgroundColor: group == entry.key
                            ? scheme.secondaryContainer
                            : null,
                        foregroundColor: group == entry.key
                            ? scheme.onSecondaryContainer
                            : scheme.onSurfaceVariant,
                        textStyle: theme.textTheme.labelLarge,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(9),
                        ),
                        minimumSize: const Size(0, 34),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 11,
                          vertical: 8,
                        ),
                      ),
                      key: group == entry.key ? _activeGroup : null,
                      onPressed: () {
                        setState(() {
                          _section = entry.key;
                          _showSections = false;
                        });
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          final active = _activeGroup.currentContext;
                          if (mounted && active != null) {
                            Scrollable.ensureVisible(active, alignment: 0.35);
                          }
                        });
                      },
                      child: Text(entry.key),
                    ),
                  ),
              ];
              final choices = _choices(context, group);
              final search = TextField(
                key: const ValueKey('catalog-tag-search'),
                controller: _search,
                textInputAction: TextInputAction.search,
                onChanged: (v) => setState(() {
                  _term = v.trim();
                  _showSections = false;
                }),
                onSubmitted: (_) => FocusScope.of(context).unfocus(),
                decoration: InputDecoration(
                  hintText: widget.bangumi ? '搜索或输入完整标签' : '搜索标签',
                  hintStyle: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                  prefixIcon: const Icon(Icons.search_rounded, size: 20),
                  suffixIcon: _search.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清除输入',
                          icon: const Icon(Icons.clear_rounded, size: 18),
                          onPressed: () => setState(() {
                            _term = '';
                            _search.clear();
                          }),
                        ),
                  isDense: true,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              );
              final footer = Row(
                children: [
                  TextButton(
                    onPressed: _selected.isEmpty
                        ? null
                        : () => setState(_selected.clear),
                    child: const Text('清空'),
                  ),
                  Expanded(
                    child: Text(
                      '已选 ${_selected.length} / $maxCatalogTags',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, _selected.toList()),
                    child: const Text('应用'),
                  ),
                ],
              );
              final close = IconButton(
                tooltip: '关闭标签选择',
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close_rounded),
              );
              // A landscape phone with the keyboard visible can be shorter than
              // the header. Keep every control reachable by scrolling.
              if (box.maxHeight < 205) {
                return ListView(
                  children: [
                    Row(
                      children: [
                        Expanded(child: search),
                        close,
                      ],
                    ),
                    choices,
                    footer,
                  ],
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!short) ...[
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '选择标签',
                            style: theme.textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        close,
                      ],
                    ),
                    const SizedBox(height: 6),
                    search,
                  ] else
                    Row(
                      children: [
                        Expanded(child: search),
                        close,
                      ],
                    ),
                  if (!short && _selected.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            for (final value in _selected)
                              Padding(
                                padding: const EdgeInsets.only(right: 6),
                                child: InputChip(
                                  label: Text(value),
                                  onDeleted: () => _toggle(value),
                                  deleteIconColor: scheme.primary,
                                  visualDensity: VisualDensity.compact,
                                  materialTapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  const SizedBox(height: 10),
                  if (!wide && !short && _term.isEmpty)
                    Row(
                      children: [
                        Expanded(
                          child: _showSections
                              ? Text('标签分组', style: theme.textTheme.titleSmall)
                              : SingleChildScrollView(
                                  scrollDirection: Axis.horizontal,
                                  primary: false,
                                  child: Row(children: sections),
                                ),
                        ),
                        IconButton(
                          tooltip: _showSections ? '收起分组' : '全部分组',
                          visualDensity: VisualDensity.compact,
                          onPressed: () =>
                              setState(() => _showSections = !_showSections),
                          icon: Icon(
                            _showSections
                                ? Icons.keyboard_arrow_up_rounded
                                : Icons.grid_view_rounded,
                            size: 18,
                          ),
                        ),
                      ],
                    ),
                  Expanded(
                    child: wide && _term.isEmpty
                        ? Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SizedBox(
                                width: 148,
                                child: Scrollbar(
                                  thumbVisibility: true,
                                  controller: _groupScroll,
                                  child: SingleChildScrollView(
                                    controller: _groupScroll,
                                    padding: const EdgeInsets.only(right: 10),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: sections,
                                    ),
                                  ),
                                ),
                              ),
                              const VerticalDivider(width: 28),
                              Expanded(child: choices),
                            ],
                          )
                        : _showSections && !short && _term.isEmpty
                        ? SingleChildScrollView(
                            primary: false,
                            child: Wrap(runSpacing: 6, children: sections),
                          )
                        : choices,
                  ),
                  const Divider(height: 14),
                  footer,
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
