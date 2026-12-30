import 'dart:async';
import 'package:flutter/gestures.dart';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show SynchronousFuture, listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app/async_anime_gate.dart';
import '../core/identity/stable_identity.dart' show stableEpisodeKey;
import '../data/anime_controller.dart';
import '../data/async_single_flight.dart';
import '../data/episode_schedule_provider.dart';
import '../data/media_download_task.dart';
import '../data/playback_backend_endpoint.dart';
import '../data/chinese_text.dart';
import '../downloads/batch_download_sheet.dart';
import '../downloads/download_network_guard.dart';
import '../domain/anime_models.dart';
import '../domain/episode_matching.dart';
import '../domain/episode_schedule.dart';
import '../domain/subject_content_type.dart';
import '../library/following_update_tracker.dart';
import '../accounts/local_account_repository.dart' show AccountException;
import '../shared_ui/app_chrome.dart';
import '../shared_ui/app_interactions.dart';
import '../shared_ui/app_navigation.dart';
import '../shared_ui/poster_card.dart';
import '../shared_ui/windows_poster_grid.dart';
import '../sources/external_source_adapters.dart';
import 'anime_cover_grid.dart';
import 'catalog_controller.dart';
import 'content_visibility.dart';
import 'subject_playability.dart';
import 'search_ranking.dart';
import '../shared_ui/skeleton.dart';

part 'history_playback.dart';
part 'windows_detail.dart';
part 'windows_catalog.dart';

const _internalMetadataProviderNames = <String>[
  'Internet Archive',
  'Archive.org',
  'Wikimedia Commons',
  'MyAnimeList',
  'Bangumi',
  'AniList',
  'Jikan',
  'Kitsu',
  'Cinemeta',
  'TVMaze',
  'Wikidata',
  'Wikimedia',
  'PeerTube',
  'Archive',
];

final _internalMetadataProviderPattern = RegExp(
  _internalMetadataProviderNames.map(RegExp.escape).join('|'),
  caseSensitive: false,
);

bool _isInternalMetadataLabel(String value) {
  return _internalMetadataProviderPattern.hasMatch(value.trim());
}

String _publicMetadataValue(String value, {String fallback = ''}) {
  final normalized = value.trim();
  if (normalized.isEmpty || _isInternalMetadataLabel(normalized)) {
    return fallback;
  }
  return normalized;
}

final _attribution = RegExp(
  '来自\\s*(?:${_internalMetadataProviderNames.map(RegExp.escape).join('|')})\\s*的',
  caseSensitive: false,
);

String _publicSummary(String value) {
  var normalized = value.trim();
  if (normalized.isEmpty) return '内容资料正在完善。';

  normalized = normalized
      .replaceAll(_attribution, '')
      .replaceAll(_internalMetadataProviderPattern, '')
      .replaceAll(RegExp(r'\s*[/+|]\s*'), ' ')
      .replaceAll(RegExp(r'\s{2,}'), ' ')
      .replaceFirst(RegExp(r'^[\s、，。:：;；·-]+'), '')
      .trim();
  return normalized.isEmpty ? '内容资料正在完善。' : normalized;
}

bool _preferChineseMetadata(BuildContext context) {
  return ProviderScope.containerOf(
        context,
      ).read(animeControllerProvider).value?.services.preferBangumiChinese ??
      true;
}

AnimeSubject _publicSubjectMetadata(
  BuildContext context,
  AnimeSubject subject,
) {
  final contentType = subjectContentTypeOf(subject);
  final isAnime = contentType == SubjectContentType.anime;
  final preferChinese = _preferChineseMetadata(context);
  final platformFallback = switch (contentType) {
    SubjectContentType.anime => '番剧',
    SubjectContentType.series => '剧集',
    SubjectContentType.movie => '电影',
  };
  final publicPlatform = _publicPlatformLabel(
    subject.platform,
    fallback: platformFallback,
  );
  String? publicGenre(String raw) {
    final label = tmdbGenreLabel(raw);
    if (label.isEmpty || _isInternalMetadataLabel(label)) return null;
    if (preferChinese && isAnime && !isLikelyChineseTitle(label)) return null;
    return label;
  }

  return AnimeSubject(
    id: subject.id,
    restrictedContent: subject.isRestricted,
    title: subject.title,
    originalTitle: subject.originalTitle,
    summary: preferChinese && isAnime && !isLikelyChineseText(subject.summary)
        ? '暂无中文简介。'
        : _publicSummary(subject.summary),
    coverUrl: subject.coverUrl,
    bannerUrl: subject.bannerUrl,
    date: subject.date,
    platform:
        contentType == SubjectContentType.movie &&
            publicPlatform.trim().toUpperCase() == 'TV'
        ? '电影'
        : publicPlatform,
    language: subject.language,
    region: _publicMetadataValue(subject.region),
    status: _publicStatusLabel(subject.status),
    categories: [
      for (final item in subject.categories)
        if (publicGenre(item.name) case final name?)
          AnimeCategory(name: name, count: item.count, imageUrl: item.imageUrl),
    ],
    tags: [
      for (final item in subject.tags)
        if (publicGenre(item.name) case final name?)
          AnimeTag(name: name, count: item.count, imageUrl: item.imageUrl),
    ],
    totalEpisodes: subject.totalEpisodes,
    ratingScore: subject.ratingScore,
    ratingRank: subject.ratingRank,
    ratingTotal: subject.ratingTotal,
    source: subject.source,
  );
}

/// Platform arrives in English from several feeds -- TMDB sends "Movie", TVMaze
/// sends "Scripted", and 14 fallback paths hardcode `platform: 'Scripted'`. The
/// old code only substituted a fallback when the field was *empty*, so a
/// non-empty English token printed as-is on hero badges while the metadata line
/// beside it said 电影.
String _publicPlatformLabel(String raw, {String fallback = ''}) {
  final normalized = raw.trim().toLowerCase().replaceAll(' ', '_');
  const labels = <String, String>{
    'scripted': '剧集',
    'series': '剧集',
    'tv_series': '剧集',
    'tv_show': '剧集',
    'miniseries': '剧集',
    'mini_series': '剧集',
    'documentary': '纪录片',
    'reality': '真人秀',
    'talk_show': '访谈',
    'variety': '综艺',
    'movie': '电影',
    'film': '电影',
    'ova': 'OVA',
    'ona': 'ONA',
    'tv': 'TV',
    'web': '网络',
    'animation': '动画',
  };
  final mapped = labels[normalized];
  if (mapped != null) return mapped;
  return _publicMetadataValue(raw, fallback: fallback);
}

/// Raw feed statuses arrive in English ("aired", "releasing"); the UI
/// speaks Chinese. Unknown values fall through to the generic sanitizer.
String _publicStatusLabel(String raw) {
  final normalized = raw.trim().toLowerCase().replaceAll(' ', '_');
  const labels = <String, String>{
    'aired': '已完结',
    'finished': '已完结',
    'finished_airing': '已完结',
    'complete': '已完结',
    'completed': '已完结',
    'ended': '已完结',
    'airing': '连载中',
    'currently_airing': '连载中',
    'releasing': '连载中',
    'ongoing': '连载中',
    'returning_series': '连载中',
    'upcoming': '即将播出',
    'not_yet_released': '即将播出',
    'not_yet_aired': '即将播出',
    'planned': '即将播出',
    'cancelled': '已取消',
    'canceled': '已取消',
    'hiatus': '休止中',
    'released': '已上映',
  };
  return labels[normalized] ?? _publicMetadataValue(raw);
}

extension _CatalogNavigation on BuildContext {
  void _cancelResume() => ProviderScope.containerOf(
    this,
    listen: false,
  ).read(_resumeGate.notifier).cancel();

  void openDetail(AnimeSubject subject, {PosterPreview? preview}) {
    final owner = ProviderScope.containerOf(
      this,
      listen: false,
    ).read(animeControllerProvider.notifier);
    if (!owner.canAccessSubject(subject)) return;
    _cancelResume();
    Navigator.of(this).push(_detailRoute(subject, preview));
  }

  void openCatalogRoute(String path) {
    _cancelResume();
    push(path);
  }

  void openSearch(String keyword, [SubjectContentType? scope]) {
    final query = keyword.trim();
    if (query.isEmpty) return;
    _cancelResume();
    Navigator.of(this).push(
      MaterialPageRoute(
        builder: (_) => SearchPage(keyword: query, scope: scope),
      ),
    );
  }
}

// Progress belongs to the small history widgets, not the poster grids.
final _visibleContentScope = animeControllerProvider.select(
  (async) => async.value?.contentScope ?? (false, 0),
);

Object _catalogScope(AnimeState state) => (
  state.accountSession.current?.id,
  state.contentScope,
  state.services.activeBackendUri,
  state.services.mediaMetadataEnabled,
  state.homePreferences.personalizedRecommendations,
);

Object _catalogPreferences(AnimeState state) => (
  state.history.isEmpty,
  state.recommendationEpoch,
  state.services.preferBangumiChinese,
  _catalogScope(state),
);

final _latestEntry = animeControllerProvider.select(
  (state) => state.value?.history.firstOrNull,
);

class CatalogPage extends ConsumerStatefulWidget {
  const CatalogPage({super.key});

  @override
  ConsumerState<CatalogPage> createState() => _CatalogPageState();
}

class _CatalogPageState extends ConsumerState<CatalogPage> {
  AnimeHomeTab _tab = AnimeHomeTab.recommended;
  bool _showFilters = false;
  final _filters = _FilterSelection();
  final _searchController = TextEditingController();

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AsyncAnimeGate(
      select: _catalogPreferences,
      builder: (context, state) {
        final windows = AppLayout.isWindows(context);
        final desktop =
            MediaQuery.sizeOf(context).width >= AppBreakpoints.desktop;
        final schedule = AppIconButton(
          icon: Icons.calendar_month_outlined,
          tooltip: '新番时间表',
          size: 40,
          onPressed: () => context.openCatalogRoute('/schedule'),
        );
        return AppChrome(
          active: ChromeDestination.home,
          searchController: _searchController,
          onSearch: context.openSearch,
          onOpenSuggestion: context.openDetail,
          trailing: desktop || windows ? null : schedule,
          compactAction: windows ? null : schedule,
          windowsTabs: windows
              ? _WindowsTabs(
                  labels: [for (final tab in AnimeHomeTab.values) tab.label],
                  selected: _tab.index,
                  onChanged: (index) => _selectTab(AnimeHomeTab.values[index]),
                )
              : null,
          bottomPlayer: state.history.isEmpty ? null : const _MiniNowPlaying(),
          child: _body(state),
        );
      },
    );
  }

  void _selectTab(AnimeHomeTab tab) {
    if (tab == _tab) return;
    ref.read(_resumeGate.notifier).cancel();
    zelunaSelectionHaptic();
    setState(() => _tab = tab);
  }

  Widget _body(AnimeState state) {
    final windows = AppLayout.isWindows(context);
    final compact = MediaQuery.sizeOf(context).width < 760;
    final gutter = windows
        ? AppLayout.windowsGutter(context)
        : (compact ? 12.0 : 20.0);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        gutter,
        windows
            ? (MediaQuery.sizeOf(context).width >= 1210 ? 16 : 4)
            : compact
            ? 6
            : 8,
        gutter,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!windows) ...[
            _HomeCategoryBar(selected: _tab, onChanged: _selectTab),
            const SizedBox(height: 10),
          ],
          Expanded(
            child: Consumer(
              builder: (context, ref, _) {
                final feed = ref.watch(
                  animeControllerProvider.select(
                    (state) => state.value?.homeFeed,
                  ),
                );
                if (feed == null) return const SizedBox.shrink();
                final retryAnime = ref.watch(
                  animeControllerProvider.select(
                    (s) => s.value?.animeHomeUnavailable == true,
                  ),
                );
                if (retryAnime &&
                    (_tab == AnimeHomeTab.recent ||
                        _tab == AnimeHomeTab.browse)) {
                  return const Center(child: _RetryAnimeHome());
                }
                return switch (_tab) {
                  AnimeHomeTab.recent => RefreshIndicator(
                    onRefresh: _refreshHome,
                    child: _SubjectGrid(subjects: feed.recent),
                  ),
                  AnimeHomeTab.recommended => _RecommendTab(
                    onVisible: ref
                        .read(animeControllerProvider.notifier)
                        .noteHomeDisplayed,
                    key: ValueKey((
                      state.accountSession.current?.id,
                      state.contentScope,
                    )),
                    feed: feed,
                    retryAnime: retryAnime,
                    hasHistory: state.history.isNotEmpty,
                    personalizedRecommendations:
                        state.homePreferences.personalizedRecommendations,
                    onRefresh: _refreshHome,
                    onRotate: () {
                      zelunaSelectionHaptic();
                      ref
                          .read(animeControllerProvider.notifier)
                          .rotateRecommendations();
                    },
                    onNotInterested: (subject) => ref
                        .read(animeControllerProvider.notifier)
                        .markRecommendationNotInterested(subject),
                  ),
                  AnimeHomeTab.browse => _indexTab(feed.index),
                  AnimeHomeTab.category || AnimeHomeTab.tag => _TileCloud(
                    feed: feed,
                    tags: _tab == AnimeHomeTab.tag,
                  ),
                };
              },
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _refreshHome() async {
    await ref.read(animeControllerProvider.notifier).refreshHome();
  }

  Widget _indexTab(List<AnimeSubject> subjects) {
    final scheme = Theme.of(context).colorScheme;
    final year = _filters.yearNumber?.toString();
    final filtered = _filters.active
        ? subjects
              .where((subject) {
                // 剧场版 is a content type, not a genre, so an exact categories match
                // would never hit it -- the same reason 正篇/特别篇 were dropped from the
                // filter row entirely.
                final typeOk = switch (_filters.type) {
                  '全部' => true,
                  '剧场版' => subjectMatchesContentType(
                    subject,
                    SubjectContentType.movie,
                  ),
                  _ => subject.categories.any(
                    (item) => item.name == _filters.type,
                  ),
                };
                final languageOk =
                    _filters.language == '全部' ||
                    subject.language == _filters.language;
                final yearOk = year == null || subject.year == year;
                return typeOk && languageOk && yearOk;
              })
              .toList(growable: false)
        : subjects;
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: AppPanel(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
            child: Column(
              children: [
                InkWell(
                  onTap: () => setState(() => _showFilters = !_showFilters),
                  borderRadius: BorderRadius.circular(8),
                  child: Row(
                    children: [
                      Icon(Icons.tune, color: scheme.onSurface, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '类型 · 语言 · 年份',
                          style: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(
                                color: scheme.onSurface,
                                fontWeight: FontWeight.w800,
                              ),
                        ),
                      ),
                      Icon(
                        _showFilters
                            ? Icons.keyboard_arrow_up
                            : Icons.keyboard_arrow_down,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
                if (_showFilters)
                  _FilterPanel(selection: _filters, update: setState),
              ],
            ),
          ),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 14)),
        _SubjectGridSliver(subjects: filtered),
        const SliverToBoxAdapter(child: SizedBox(height: 120)),
      ],
    );
  }
}

class SubjectListPage extends ConsumerStatefulWidget {
  const SubjectListPage({
    super.key,
    required this.title,
    required this.loader,
    this.subtitle,
  });

  final String title;
  final String? subtitle;
  final Future<List<AnimeSubject>> Function(WidgetRef ref) loader;

  @override
  ConsumerState<SubjectListPage> createState() => _SubjectListPageState();
}

class _SubjectListPageState extends ConsumerState<SubjectListPage> {
  late Future<List<AnimeSubject>> _subjectsFuture;

  @override
  void initState() {
    super.initState();
    _subjectsFuture = _loadSubjects();
  }

  @override
  void didUpdateWidget(covariant SubjectListPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.title != widget.title ||
        oldWidget.subtitle != widget.subtitle ||
        !identical(oldWidget.loader, widget.loader)) {
      _subjectsFuture = _loadSubjects();
    }
  }

  Future<List<AnimeSubject>> _loadSubjects() {
    if (!ref
        .read(animeControllerProvider.notifier)
        .canShowSearchTerm(widget.title)) {
      return Future.value(const []);
    }
    return Future<List<AnimeSubject>>.sync(() => widget.loader(ref));
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(_visibleContentScope, (_, _) {
      setState(() => _subjectsFuture = _loadSubjects());
    });
    final owner = ref.read(animeControllerProvider.notifier);
    if (!owner.canShowSearchTerm(widget.title)) {
      return const UnavailableContentPage();
    }
    return AppChrome(
      active: ChromeDestination.home,
      title: widget.subtitle == null
          ? widget.title
          : '${widget.subtitle}：${widget.title}',
      showSearch: false,
      onBack: () => safeNavigateBack(context),
      // The right rail here used to be _StaticFilterRail: two panels of
      // hardcoded SmallBadge chips with no onTap. They looked like filter and
      // sort controls, could not be operated, and duplicated the real sort
      // dropdown. Dropped rather than left as decoration.
      child: FutureBuilder<List<AnimeSubject>>(
        future: _subjectsFuture,
        builder: (context, snapshot) {
          final subjects =
              snapshot.data
                  ?.where(owner.canAccessSubject)
                  .toList(growable: false) ??
              const <AnimeSubject>[];
          if (snapshot.connectionState == ConnectionState.waiting) {
            return _SubjectListLoading(
              title: widget.title,
              subtitle: widget.subtitle,
            );
          }
          if (snapshot.hasError) {
            return SingleChildScrollView(
              child: _catalogLoadFailure(() {
                setState(() {
                  _subjectsFuture = _loadSubjects();
                });
              }),
            );
          }
          final compact = MediaQuery.sizeOf(context).width < 760;
          return Padding(
            padding: AppLayout.isWindows(context)
                ? _windowsListInsets(context, top: 4, bottom: 0)
                : EdgeInsets.fromLTRB(
                    compact ? 14 : 24,
                    compact ? 0 : 6,
                    compact ? 14 : 0,
                    24,
                  ),
            child: _SubjectResultView(subjects: subjects, title: widget.title),
          );
        },
      ),
    );
  }
}

Widget _catalogLoadFailure(VoidCallback retry) => Column(
  children: [
    const EmptyState(
      icon: Icons.cloud_off_outlined,
      title: '片库暂时加载失败',
      message: '这不代表没有作品。请检查网络后重试。',
    ),
    TextButton(onPressed: retry, child: const Text('重试')),
  ],
);

class _SubjectListLoading extends StatelessWidget {
  const _SubjectListLoading({required this.title, required this.subtitle});

  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final compact = MediaQuery.sizeOf(context).width < 760;
    return KeyedSubtree(
      key: const ValueKey('subject-list-loading'),
      child: PosterGridSkeleton(
        count: 12,
        padding: AppLayout.isWindows(context)
            ? _windowsListInsets(context)
            : EdgeInsets.fromLTRB(compact ? 14 : 24, 12, compact ? 14 : 8, 24),
      ),
    );
  }
}

enum MetadataHubKind {
  anime(ChromeDestination.anime, SubjectContentType.anime),
  series(ChromeDestination.series, SubjectContentType.series),
  movie(ChromeDestination.movie, SubjectContentType.movie);

  const MetadataHubKind(this.destination, this.contentType);
  final ChromeDestination destination;
  final SubjectContentType contentType;
}

enum _PlaybackFilter {
  all('全部'),
  playable('可播放');

  const _PlaybackFilter(this.label);

  final String label;
}

// A new listing owns every cursor, row and pending request for one query.
// Changing filters replaces the listing, so stale completions cannot mutate it.
class _CatalogListing {
  _CatalogListing(this.query, this.playable, this.scope, this.epoch);
  final int epoch;

  final CatalogQuery query;
  final bool playable;
  final Object scope;
  final _consumed = <String>{};
  final _rows = <String, AnimeSubject>{};
  final _downranked = <String>{};
  late Future<List<AnimeSubject>> result;
  String? next;
  bool refreshing = false;
  bool loadingMore = false;
  bool retry = false;
  int stagnantPages = 0;
  bool get needsAction => retry || stagnantPages >= 3;

  bool get paged =>
      playable ||
      query.sort != CatalogSortMode.recommended ||
      query.genre != '全部' ||
      query.language != '全部' ||
      query.year != null;

  bool accepts(AnimeSubject subject) =>
      catalogSubjectMatchesQuery(subject, query) &&
      (!playable || hasCatalogPlaybackCandidate(subject));

  List<AnimeSubject> append(CatalogPageResult page, [String? cursor]) {
    final previousCount = _rows.length;
    for (final subject in page.subjects) {
      if (accepts(subject)) {
        _rows[subject.identityKey] = subject;
      } else {
        _rows.remove(subject.identityKey);
      }
    }
    // Cursors can advance indefinitely without adding a visible result.
    stagnantPages = _rows.length > previousCount ? 0 : stagnantPages + 1;
    if (cursor != null) _consumed.add(cursor);
    next = _consumed.contains(page.nextCursor) ? null : page.nextCursor;
    return _ordered();
  }

  List<AnimeSubject> _ordered() {
    if (_downranked.isEmpty) return _rows.values.toList(growable: false);
    return [
      for (final entry in _rows.entries)
        if (!_downranked.contains(entry.key)) entry.value,
      for (final key in _downranked) ?_rows[key],
    ];
  }

  void downrank(AnimeSubject subject, {bool undo = false}) {
    if (undo) {
      _downranked.remove(subject.identityKey);
    } else {
      _downranked.add(subject.identityKey);
    }
    result = SynchronousFuture(_ordered());
  }
}

class MetadataHubPage extends ConsumerStatefulWidget {
  const MetadataHubPage({super.key, required this.kind});

  final MetadataHubKind kind;

  @override
  ConsumerState<MetadataHubPage> createState() => _MetadataHubPageState();
}

class _MetadataHubPageState extends ConsumerState<MetadataHubPage> {
  var _filters = _FilterSelection();
  bool? _showWindowsFilters;
  CatalogSortMode _sortMode = CatalogSortMode.recommended;
  _CatalogListing? _listing;
  bool _loadMoreCheckScheduled = false;
  final _scrollController = ScrollController();
  final _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_scheduleLoadMoreCheck);
    TabReselectBus.register(_active.route, _scrollToTop);
  }

  bool _visible(BuildContext context) =>
      TickerMode.valuesOf(context).enabled &&
      ModalRoute.isCurrentOf(context) != false;

  @override
  void didUpdateWidget(covariant MetadataHubPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.kind == widget.kind) return;
    TabReselectBus.unregister(oldWidget.kind.destination.route, _scrollToTop);
    TabReselectBus.register(_active.route, _scrollToTop);
    _listing = null;
    _sortMode = CatalogSortMode.recommended;
    _filters = _FilterSelection();
  }

  @override
  void dispose() {
    TabReselectBus.unregister(_active.route, _scrollToTop);
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _scrollToTop() {
    if (!mounted) return;
    scrollControllerToTop(
      _scrollController,
      reduceMotion: MediaQuery.disableAnimationsOf(context),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AsyncAnimeGate(
      select: _catalogPreferences,
      builder: (context, state) {
        final refresh = AppLayout.isWindows(context)
            ? IconButton(
                tooltip: '刷新列表',
                onPressed: _reloadSubjects,
                icon: const Icon(Icons.refresh_rounded, size: 20),
              )
            : AppIconButton(
                icon: Icons.refresh_rounded,
                tooltip: '刷新列表',
                onPressed: _reloadSubjects,
              );
        final scope = _catalogScope(state);
        final listing =
            _listing != null &&
                _listing!.scope == scope &&
                (_listing!.paged ||
                    _listing!.epoch == state.recommendationEpoch)
            ? _listing!
            : _startListing(background: true);
        return AppChrome(
          active: _active,
          searchController: _searchController,
          searchScope: widget.kind.contentType,
          onSearch: (query) =>
              context.openSearch(query, widget.kind.contentType),
          onOpenSuggestion: context.openDetail,
          trailing: refresh,
          compactAction: refresh,
          bottomPlayer: state.history.isEmpty ? null : const _MiniNowPlaying(),
          child: FutureBuilder<List<AnimeSubject>>(
            key: ValueKey(listing.scope),
            future: listing.result,
            builder: (context, snapshot) {
              final subjects = snapshot.data ?? const <AnimeSubject>[];
              final loading =
                  snapshot.connectionState == ConnectionState.waiting;
              final compact = MediaQuery.sizeOf(context).width < 760;
              final windows = AppLayout.isWindows(context);
              final showFilters =
                  _showWindowsFilters ??
                  (!compact && MediaQuery.sizeOf(context).height >= 600);
              if (!loading && listing.next != null && _visible(context)) {
                _scheduleLoadMoreCheck();
              }
              return NotificationListener<ScrollMetricsNotification>(
                onNotification: (notification) {
                  if (notification.depth == 0 &&
                      notification.metrics.axis == Axis.vertical) {
                    _scheduleLoadMoreCheck();
                  }
                  return false;
                },
                child: Padding(
                  padding: windows
                      ? _windowsListInsets(context, top: 6, bottom: 0)
                      : EdgeInsets.fromLTRB(
                          compact ? 14 : 24,
                          compact ? 0 : 2,
                          compact ? 14 : 24,
                          24,
                        ),
                  child: RefreshIndicator(
                    onRefresh: _reloadSubjects,
                    child: CustomScrollView(
                      controller: _scrollController,
                      physics: const AlwaysScrollableScrollPhysics(),
                      slivers: [
                        if (windows) ...[
                          SliverToBoxAdapter(
                            child: _WindowsCatalogHeader(
                              kind: widget.kind,
                              selected: _sortMode,
                              onSort: _selectSortMode,
                              filters: _filters,
                              expanded: showFilters,
                              onToggle: () => setState(
                                () => _showWindowsFilters = !showFilters,
                              ),
                              onReset: () => _changeFilters(
                                () => _filters = _FilterSelection(),
                              ),
                            ),
                          ),
                          if (showFilters)
                            SliverToBoxAdapter(
                              child: _FilterPanel(
                                selection: _filters,
                                kind: widget.kind,
                                update: _changeFilters,
                              ),
                            ),
                          const SliverToBoxAdapter(child: SizedBox(height: 12)),
                        ] else ...[
                          SliverToBoxAdapter(
                            child: _MetadataHeader(kind: widget.kind),
                          ),
                          SliverToBoxAdapter(
                            child: SizedBox(height: compact ? 10 : 14),
                          ),
                          SliverToBoxAdapter(
                            child: _CatalogSortControl(
                              selected: _sortMode,
                              onChanged: _selectSortMode,
                            ),
                          ),
                          SliverToBoxAdapter(
                            child: SizedBox(height: compact ? 10 : 14),
                          ),
                          SliverToBoxAdapter(
                            child: _FilterPanel(
                              selection: _filters,
                              kind: widget.kind,
                              update: _changeFilters,
                            ),
                          ),
                          SliverToBoxAdapter(
                            child: SizedBox(height: compact ? 10 : 14),
                          ),
                        ],
                        if (loading)
                          const SliverToBoxAdapter(
                            child: SizedBox(
                              height: 360,
                              child: PosterGridSkeleton(count: 8),
                            ),
                          )
                        else if (snapshot.hasError)
                          SliverToBoxAdapter(
                            child: _catalogLoadFailure(_reloadSubjects),
                          )
                        else if (subjects.isEmpty)
                          SliverFillRemaining(
                            hasScrollBody: false,
                            child: EmptyState(
                              icon: _active.icon,
                              title: listing.next != null
                                  ? '继续查找匹配作品'
                                  : '${_active.label} 暂无结果',
                              message:
                                  listing.needsAction && listing.next != null
                                  ? '本次没有找到新作品，可以继续查找或调整筛选。'
                                  : listing.next != null
                                  ? '正在自动查找后面的结果，请稍候。'
                                  : _emptyMessage,
                              action:
                                  listing.next != null && listing.needsAction
                                  ? _moreAction(listing)
                                  : null,
                            ),
                          )
                        else
                          _SubjectGridSliver(
                            subjects: subjects,
                            showPlaybackAvailability: true,
                            onDismiss:
                                _sortMode == CatalogSortMode.recommended &&
                                    state
                                        .homePreferences
                                        .personalizedRecommendations
                                ? (subject) => _markMetadataNotInterested(
                                    listing,
                                    subject,
                                    subjects,
                                  )
                                : null,
                          ),
                        if (!loading &&
                            !snapshot.hasError &&
                            subjects.isNotEmpty &&
                            listing.next != null)
                          SliverToBoxAdapter(
                            child: Padding(
                              padding: const EdgeInsets.all(20),
                              child: Center(
                                child: listing.needsAction
                                    ? _moreAction(listing)
                                    : listing.loadingMore
                                    ? const Row(
                                        key: ValueKey('catalog-loading-more'),
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          SizedBox(
                                            width: 16,
                                            height: 16,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                            ),
                                          ),
                                          SizedBox(width: 10),
                                          Text('正在加载'),
                                        ],
                                      )
                                    : const SizedBox(height: 16),
                              ),
                            ),
                          ),
                        SliverToBoxAdapter(
                          child: SizedBox(height: windows ? 24 : 120),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }

  ChromeDestination get _active => widget.kind.destination;
  String get _emptyMessage {
    if (_filters.playback == _PlaybackFilter.playable) {
      return '当前筛选条件下没有可播放内容，切回“全部”能看到所有内容。';
    }
    if (isRegionCatalogGenre(_filters.type)) {
      return '当前片库没有识别为${_filters.type}的作品，换个分类或稍后刷新试试。';
    }
    return switch (widget.kind) {
      MetadataHubKind.anime => '这里还没有匹配的番剧，换个筛选条件或稍后刷新试试。',
      MetadataHubKind.series => '当前剧集资料里没有匹配条目，换个分类或年份试试。',
      MetadataHubKind.movie => '当前电影资料里没有匹配条目，换个分类或年份试试。',
    };
  }

  _CatalogListing _startListing({bool background = false}) {
    final listing = _listing = _CatalogListing(
      CatalogQuery(
        contentType: widget.kind.contentType,
        sort: _sortMode,
        genre: _filters.type,
        language: _filters.language,
        year: _filters.yearNumber,
      ),
      _filters.playback == _PlaybackFilter.playable,
      _catalogScope(ref.read(animeControllerProvider).requireValue),
      ref.read(animeControllerProvider).requireValue.recommendationEpoch,
    );
    final first = listing.result = _loadSubjects(listing)..ignore();
    if (background && !listing.paged) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted || listing != _listing || first != listing.result) {
          return;
        }
        try {
          final fresh = await _loadSubjects(listing, refresh: true);
          if (!mounted || listing != _listing || first != listing.result) {
            return;
          }
          setState(() {
            listing.result = SynchronousFuture(fresh);
          });
        } catch (_) {
          // Keep the cached result while the provider is unavailable.
        }
      });
    }
    return listing;
  }

  Future<List<AnimeSubject>> _loadSubjects(
    _CatalogListing listing, {
    bool refresh = false,
  }) async {
    final controller = ref.read(animeControllerProvider.notifier);
    if (listing.paged) {
      final query = catalogQueryForProvider(listing.query);
      return listing.append(await controller.queryCatalog(query));
    }
    final load = switch (widget.kind) {
      MetadataHubKind.anime => controller.discoverSubjects,
      MetadataHubKind.series => controller.seriesSubjects,
      MetadataHubKind.movie => controller.movieSubjects,
    };
    final subjects = await load(
      waitForRefresh: refresh,
      sort: listing.query.sort,
    );
    return subjects.where(listing.accepts).toList(growable: false);
  }

  void _changeFilters(VoidCallback change) {
    setState(() {
      change();
      _startListing();
    });
  }

  void _selectSortMode(CatalogSortMode value) {
    if (value != _sortMode) _changeFilters(() => _sortMode = value);
  }

  Widget _moreAction(_CatalogListing listing) => TextButton.icon(
    key: ValueKey(listing.retry ? 'catalog-retry-more' : 'catalog-continue'),
    onPressed: () => _loadMore(listing),
    icon: Icon(
      listing.retry ? Icons.refresh_rounded : Icons.expand_more_rounded,
    ),
    label: Text(listing.retry ? '加载失败，点击重试' : '继续查找'),
  );

  void _scheduleLoadMoreCheck() {
    if (_loadMoreCheckScheduled || _listing?.next == null) return;
    _loadMoreCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadMoreCheckScheduled = false;
      final listing = _listing;
      if (!mounted ||
          listing == null ||
          listing.needsAction ||
          !_visible(context) ||
          !_scrollController.hasClients) {
        return;
      }
      final position = _scrollController.position;
      if (position.hasContentDimensions && position.extentAfter <= 480) {
        unawaited(_loadMore(listing));
      }
    });
  }

  Future<void> _loadMore(_CatalogListing listing) async {
    final cursor = listing.next;
    if (listing != _listing || cursor == null || listing.loadingMore) return;
    setState(() {
      listing.loadingMore = true;
      if (listing.needsAction) listing.stagnantPages = 0;
      listing.retry = false;
    });
    try {
      final page = await ref
          .read(animeControllerProvider.notifier)
          .queryCatalog(catalogQueryForProvider(listing.query), cursor: cursor);
      if (!mounted || listing != _listing) return;
      listing.result = SynchronousFuture(listing.append(page, cursor));
    } catch (_) {
      listing.retry = true;
    } finally {
      if (mounted && listing == _listing) {
        setState(() => listing.loadingMore = false);
      }
    }
  }

  Future<void> _reloadSubjects() async {
    final previous = _listing;
    if (previous == null || previous.refreshing) return;
    previous.refreshing = true;
    try {
      if (!previous.paged) {
        await ref
            .read(animeControllerProvider.notifier)
            .invalidateMetadataCache(widget.kind.name);
        if (!mounted || previous != _listing) return;
      }
      // Keep the current rows and cursors intact until their replacement is ready.
      final next = _CatalogListing(
        previous.query,
        previous.playable,
        previous.scope,
        previous.epoch,
      );
      final fresh = await _loadSubjects(next, refresh: true);
      if (!mounted || previous != _listing) return;
      setState(() {
        next.result = SynchronousFuture(fresh);
        _listing = next;
      });
    } catch (_) {
      if (mounted && previous == _listing) {
        _showToast(context, '暂时无法刷新列表，请稍后重试。');
      }
    } finally {
      previous.refreshing = false;
    }
  }

  Future<void> _markMetadataNotInterested(
    _CatalogListing listing,
    AnimeSubject subject,
    List<AnimeSubject> subjects,
  ) async {
    if (!mounted || listing != _listing) return;
    final original = listing.result;
    setState(() {
      if (listing.paged) {
        listing.downrank(subject);
      } else {
        listing.result = SynchronousFuture([
          ...subjects.where((item) => !sameSubjectIdentity(item, subject)),
          subject,
        ]);
      }
    });
    final optimistic = listing.result;
    try {
      await ref
          .read(animeControllerProvider.notifier)
          .markRecommendationNotInterested(subject);
      if (!mounted ||
          listing != _listing ||
          listing.paged ||
          listing.result != optimistic) {
        return;
      }
      final refreshed = await _loadSubjects(listing);
      if (!mounted || listing != _listing || listing.result != optimistic) {
        return;
      }
      setState(() {
        listing.result = SynchronousFuture(refreshed);
      });
    } catch (_) {
      if (!mounted || listing != _listing) return;
      setState(() {
        if (listing.paged) {
          listing.downrank(subject, undo: true);
        } else if (listing.result == optimistic) {
          listing.result = original;
        }
      });
      _showToast(context, '暂时无法更新推荐偏好');
    }
  }
}

class _CatalogSortControl extends StatelessWidget {
  const _CatalogSortControl({required this.selected, required this.onChanged});

  final CatalogSortMode selected;
  final ValueChanged<CatalogSortMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final compact = MediaQuery.sizeOf(context).width < 760;
    final scheme = Theme.of(context).colorScheme;
    if (compact) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(AppRadius.sm),
        ),
        child: Row(
          children: [
            Icon(Icons.sort_rounded, size: 17, color: scheme.onSurfaceVariant),
            const SizedBox(width: 6),
            Text(
              '排序',
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
            const Spacer(),
            DropdownButtonHideUnderline(
              child: DropdownButton<CatalogSortMode>(
                key: const ValueKey('catalog-sort-dropdown'),
                value: selected,
                isDense: true,
                borderRadius: BorderRadius.circular(10),
                items: [
                  for (final mode in CatalogSortMode.values)
                    DropdownMenuItem(value: mode, child: Text(mode.label)),
                ],
                onChanged: (value) {
                  if (value != null) onChanged(value);
                },
              ),
            ),
          ],
        ),
      );
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: SegmentedButton<CatalogSortMode>(
        key: const ValueKey('catalog-sort-segmented'),
        segments: [
          for (final mode in CatalogSortMode.values)
            ButtonSegment(value: mode, label: Text(mode.label)),
        ],
        selected: {selected},
        showSelectedIcon: false,
        onSelectionChanged: (values) => onChanged(values.first),
        style: const ButtonStyle(
          visualDensity: VisualDensity(horizontal: -2, vertical: -2),
          padding: WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          ),
        ),
      ),
    );
  }
}

class _MetadataHeader extends ConsumerWidget {
  const _MetadataHeader({required this.kind});
  final MetadataHubKind kind;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final subject = kind == MetadataHubKind.anime
        ? ref.watch(
            animeControllerProvider.select(
              (state) => state.value?.history.firstOrNull?.subject,
            ),
          )
        : null;
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 2),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 16,
        runSpacing: 6,
        children: [
          Text(
            kind.destination.label,
            style: Theme.of(
              context,
            ).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800),
          ),
          if (subject != null)
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 300),
              child: TextButton.icon(
                onPressed: () => context.openDetail(subject),
                icon: const Icon(Icons.play_circle_outline_rounded, size: 18),
                label: Text(
                  '续看 ${subject.title}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _FilterSelection {
  String type = '全部';
  String language = '全部';
  String year = '全部';
  _PlaybackFilter playback = _PlaybackFilter.all;

  int? get yearNumber => int.tryParse(year.replaceAll('年', ''));
  bool get active =>
      type != '全部' ||
      language != '全部' ||
      year != '全部' ||
      playback != _PlaybackFilter.all;
}

class _FilterPanel extends StatelessWidget {
  const _FilterPanel({
    required this.selection,
    required this.update,
    this.kind,
  });
  final _FilterSelection selection;
  final ValueChanged<VoidCallback> update;
  final MetadataHubKind? kind;

  List<String> get _typeValues {
    return switch (kind) {
      // These are work genres. The local index handles 剧场版 as a film type.
      null => const ['全部', '动画', '剧场版', '奇幻', '喜剧', '冒险'],
      MetadataHubKind.anime => const [
        '全部',
        '动画',
        '奇幻',
        '喜剧',
        '冒险',
        '科幻',
        '校园',
        '音乐',
      ],
      MetadataHubKind.series => const [
        '全部',
        '美剧',
        '韩剧',
        '日剧',
        '英剧',
        '剧情',
        '犯罪',
        '动作',
        '科幻',
      ],
      MetadataHubKind.movie => const [
        '全部',
        '电影',
        '剧情',
        '动作',
        '科幻',
        '奇幻',
        '冒险',
        '喜剧',
      ],
    };
  }

  List<String> get _languageValues {
    return switch (kind) {
      null ||
      MetadataHubKind.anime => const ['全部', '日语', '国语', '英语', '韩语', '其他'],
      MetadataHubKind.series => const ['全部', '英语', '韩语', '日语', '国语', '其他'],
      MetadataHubKind.movie => const ['全部', '英语', '国语', '日语', '韩语', '其他'],
    };
  }

  @override
  Widget build(BuildContext context) {
    final _FilterSelection(:type, :language, :year, :playback) = selection;
    final years = [
      '全部',
      for (var y = DateTime.now().year; y >= 2013; y--) '$y年',
    ];
    final compact = MediaQuery.sizeOf(context).width < 760;
    final scheme = Theme.of(context).colorScheme;
    final rows = <Widget>[
      _FilterRow(
        label: '类型',
        values: _typeValues,
        selected: type,
        onChanged: (value) => update(() => selection.type = value),
      ),
      _FilterRow(
        label: '语言',
        values: _languageValues,
        selected: language,
        onChanged: (value) => update(() => selection.language = value),
      ),
      _FilterRow(
        label: '年份',
        values: years,
        selected: year,
        onChanged: (value) => update(() => selection.year = value),
      ),
      if (kind != null)
        _FilterRow(
          label: '播放',
          values: _PlaybackFilter.values
              .map((value) => value.label)
              .toList(growable: false),
          selected: playback.label,
          onChanged: (value) => update(() {
            selection.playback = _PlaybackFilter.values.firstWhere(
              (item) => item.label == value,
            );
          }),
        ),
    ];
    if (AppLayout.isWindows(context)) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final fontScale = MediaQuery.textScalerOf(context).scale(13) / 13;
            if (rows.length != 4 ||
                constraints.maxWidth < 1270 * math.max(1, fontScale)) {
              return Column(children: rows);
            }
            // Keep the longest option set (years) in the wider column.
            final left = math.max(
              824.0 * fontScale,
              constraints.maxWidth * .56,
            );
            return Column(
              children: [
                for (final pair in [(0, 1), (2, 3)])
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(width: left, child: rows[pair.$1]),
                      const SizedBox(width: 24),
                      Expanded(child: rows[pair.$2]),
                    ],
                  ),
              ],
            );
          },
        ),
      );
    }
    if (kind == null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
        child: Column(children: rows),
      );
    }
    return Column(
      children: [
        if (compact) ...[
          rows.first,
          Theme(
            data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
              key: const ValueKey('mobileMetadataFilters'),
              dense: true,
              visualDensity: VisualDensity.compact,
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(bottom: 6),
              title: Text(
                '更多筛选',
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              subtitle:
                  language == '全部' &&
                      year == '全部' &&
                      playback == _PlaybackFilter.all
                  ? null
                  : Text('$language · $year · ${playback.label}'),
              children: rows.skip(1).toList(growable: false),
            ),
          ),
        ] else
          ...rows,
        Divider(
          height: 1,
          thickness: 0.75,
          color: scheme.outlineVariant.withValues(alpha: 0.6),
        ),
      ],
    );
  }
}

class SchedulePage extends ConsumerStatefulWidget {
  const SchedulePage({super.key});

  static const _weekdays = [
    (0, '周日'),
    (1, '周一'),
    (2, '周二'),
    (3, '周三'),
    (4, '周四'),
    (5, '周五'),
    (6, '周六'),
  ];

  @override
  ConsumerState<SchedulePage> createState() => _SchedulePageState();
}

class _SchedulePageState extends ConsumerState<SchedulePage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  late final ValueNotifier<int> _selectedDay;
  bool _daysInitialized = false;
  late Future<Map<int, List<AnimeSubject>>> _scheduleFuture;
  final _schedule = AsyncSingleFlight<(), Map<int, List<AnimeSubject>>>();
  final _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _scheduleFuture = _requestSchedule(refresh: false)..ignore();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_daysInitialized) return;
    _daysInitialized = true;
    _tabController = TabController(
      length: SchedulePage._weekdays.length,
      vsync: this,
      initialIndex: DateTime.now().weekday % 7,
      animationDuration: AppLayout.isWindows(context) ? Duration.zero : null,
    );
    _selectedDay = ValueNotifier(_tabController.index);
    _tabController.animation!.addListener(_trackDay);
  }

  void _trackDay() {
    _selectedDay.value = _tabController.animation!.value.round().clamp(
      0,
      _tabController.length - 1,
    );
  }

  Future<void> _refreshSchedule() {
    final future = _requestSchedule();
    setState(() {
      _scheduleFuture = future;
    });
    // FutureBuilder owns failure display for both refresh gestures.
    return future.then<void>((_) {}, onError: (_, _) {});
  }

  Future<Map<int, List<AnimeSubject>>> _requestSchedule({
    bool refresh = true,
  }) => _schedule.run((), () async {
    await ref.read(animeControllerProvider.future);
    if (!mounted) return const <int, List<AnimeSubject>>{};
    final load = ref.read(animeControllerProvider.notifier).weeklySchedule;
    return refresh ? CatalogController.refreshWeeklySchedule(load) : load();
  });

  @override
  void dispose() {
    _tabController.animation!.removeListener(_trackDay);
    _selectedDay.dispose();
    _tabController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(_visibleContentScope, (_, _) {
      _schedule.clear();
      setState(
        () => _scheduleFuture = _requestSchedule(refresh: false)..ignore(),
      );
    });
    final desktop =
        AppLayout.isWindows(context) ||
        MediaQuery.sizeOf(context).width >= AppBreakpoints.desktop;
    final refresh = AppLayout.isWindows(context)
        ? IconButton(
            tooltip: '刷新时间表',
            onPressed: _refreshSchedule,
            icon: const Icon(Icons.refresh_rounded, size: 20),
          )
        : AppIconButton(
            icon: Icons.refresh_rounded,
            tooltip: '刷新时间表',
            onPressed: _refreshSchedule,
          );
    return AppChrome(
      active: ChromeDestination.schedule,
      title: '新番时间表',
      showSearch: desktop,
      searchController: desktop ? _searchController : null,
      onSearch: desktop ? context.openSearch : null,
      onOpenSuggestion: desktop ? context.openDetail : null,
      trailing: refresh,
      compactAction: refresh,
      onBack: desktop ? null : () => safeNavigateBack(context),
      rightRail: AsyncAnimeGate(
        select: (state) => (
          state.following,
          state.favorites.length,
          state.history,
          state.services.preferBangumiChinese,
        ),
        builder: (context, state) => _ScheduleRightRail(state: state),
      ),
      child: FutureBuilder<Map<int, List<AnimeSubject>>>(
        key: ValueKey(ref.watch(_visibleContentScope)),
        future: _scheduleFuture,
        builder: (context, snapshot) {
          final schedule = snapshot.data ?? const <int, List<AnimeSubject>>{};
          final compact = MediaQuery.sizeOf(context).width < 760;
          return Padding(
            padding: AppLayout.isWindows(context)
                ? _windowsListInsets(context, bottom: 0)
                : EdgeInsets.fromLTRB(
                    compact ? 12 : 20,
                    compact ? 6 : 10,
                    compact ? 12 : 20,
                    0,
                  ),
            child: Column(
              children: [
                ValueListenableBuilder<int>(
                  valueListenable: _selectedDay,
                  builder: (_, index, _) => _WeekCalendarStrip(
                    schedule: schedule,
                    selectedIndex: index,
                    onSelected: _tabController.animateTo,
                  ),
                ),
                const SizedBox(height: 12),
                Expanded(
                  child:
                      snapshot.connectionState == ConnectionState.waiting &&
                          !snapshot.hasData
                      ? const PosterGridSkeleton(
                          count: 9,
                          padding: EdgeInsets.symmetric(vertical: 8),
                        )
                      : snapshot.hasError ||
                            schedule.values.every((items) => items.isEmpty)
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Text('暂时无法获取放送日历'),
                              const SizedBox(height: 8),
                              const Text('不会用历史番剧代替本周更新。'),
                              TextButton(
                                onPressed: _refreshSchedule,
                                child: const Text('重试'),
                              ),
                            ],
                          ),
                        )
                      : TabBarView(
                          controller: _tabController,
                          children: [
                            for (final item in SchedulePage._weekdays)
                              _SubjectResultView(
                                key: ValueKey('schedule-result-${item.$1}'),
                                subjects:
                                    schedule[item.$1] ?? const <AnimeSubject>[],
                                title: item.$2,
                                onRefresh: _refreshSchedule,
                              ),
                          ],
                        ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _SubjectResultView extends StatelessWidget {
  const _SubjectResultView({
    super.key,
    required this.subjects,
    required this.title,
    this.onRefresh,
  });

  final List<AnimeSubject> subjects;
  final String title;
  final Future<void> Function()? onRefresh;

  @override
  Widget build(BuildContext context) {
    if (subjects.isEmpty) {
      return EmptyState(
        icon: Icons.movie_filter_outlined,
        title: '$title 暂无结果',
        message: '暂时没有内容，稍后刷新或换个分类试试。',
      );
    }
    final grid = _SubjectGrid(subjects: subjects);
    if (onRefresh == null) return grid;
    return RefreshIndicator(onRefresh: onRefresh!, child: grid);
  }
}

const _searchScopeOptions = <(SubjectContentType?, String)>[
  (null, '全部'),
  (SubjectContentType.anime, '番剧'),
  (SubjectContentType.series, '剧集'),
  (SubjectContentType.movie, '电影'),
];

class SearchPage extends ConsumerStatefulWidget {
  const SearchPage({super.key, required this.keyword, this.scope});

  final String keyword;

  /// Restricts results to one catalogue. Null searches the whole library and
  /// additionally surfaces live channels and BT resources.
  final SubjectContentType? scope;

  @override
  ConsumerState<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends ConsumerState<SearchPage> {
  SubjectContentType? _scope;
  late final TextEditingController _queryController;
  late String _keyword;
  late AsyncValue<List<AnimeSubject>> _catalog;
  late AsyncValue<SourceAdapterBatch<TorrentResource>> _external;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    _scope = widget.scope;
    _keyword = widget.keyword;
    _queryController = TextEditingController(text: _keyword);
    _load();
  }

  @override
  void didUpdateWidget(covariant SearchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.keyword != widget.keyword ||
        oldWidget.scope != widget.scope) {
      _keyword = widget.keyword;
      _scope = widget.scope;
      _queryController.text = _keyword;
      _load();
    }
  }

  void _load({bool retry = false}) {
    final controller = ref.read(animeControllerProvider.notifier);
    final request = retry ? _request : ++_request;
    final query = _keyword;
    final scope = _scope;
    Future<void> load<T>(
      Future<T> Function() action,
      void Function(AsyncValue<T>) update,
    ) async {
      final result = await AsyncValue.guard(action);
      if (!mounted || request != _request) return;
      setState(() => update(result));
    }

    // A retry belongs to the same query and only replaces failed sections.
    if (!retry || _catalog.hasError) {
      _catalog = const AsyncLoading();
      unawaited(
        load(
          () => controller.search(query, scope: scope),
          (value) => _catalog = value,
        ),
      );
    }
    if (scope != null) {
      _external = const AsyncData(SourceAdapterBatch<TorrentResource>());
    } else if (!retry ||
        _external.hasError ||
        _external.value?.hasFailures == true) {
      final previous = retry ? _external.value : null;
      final keep = previous != null && previous.items.isNotEmpty;
      _external = keep
          ? AsyncData(SourceAdapterBatch(items: previous.items))
          : const AsyncLoading();
      unawaited(
        load(() => controller.searchTorrentResources(query), (value) {
          final batch = value.value;
          _external =
              keep &&
                  (batch == null || (batch.items.isEmpty && batch.hasFailures))
              ? AsyncData(previous)
              : value;
        }),
      );
    }
  }

  @override
  void dispose() {
    _queryController.dispose();
    super.dispose();
  }

  void _submit(String value) {
    final query = value.trim();
    if (query.isEmpty ||
        (query == _keyword && (_catalog.isLoading || _external.isLoading))) {
      return;
    }
    setState(() {
      _keyword = query;
      _load();
    });
  }

  void _setScope(SubjectContentType? value) {
    if (value == _scope) return;
    setState(() {
      _scope = value;
      _load();
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      animeControllerProvider.select(
        (value) => (
          value.value?.accountSession.current?.id ?? '',
          value.value?.showRestrictedContent == true,
        ),
      ),
      (_, _) {
        setState(() {
          _request++;
          _keyword = '';
          _queryController.clear();
          _catalog = const AsyncData([]);
          _external = const AsyncData(SourceAdapterBatch<TorrentResource>());
        });
      },
    );
    ref.listen(
      animeControllerProvider.select((s) => s.value?.contentRevision ?? 0),
      (_, _) {
        final owner = ref.read(animeControllerProvider.notifier);
        final rows = _catalog.value;
        if (rows != null) {
          setState(
            () => _catalog = AsyncData(
              rows.where(owner.canAccessSubject).toList(),
            ),
          );
        }
      },
    );
    return AppChrome(
      active: AppLayout.isWindows(context)
          ? switch (_scope) {
              SubjectContentType.movie => ChromeDestination.movie,
              SubjectContentType.series => ChromeDestination.series,
              _ => ChromeDestination.anime,
            }
          : ChromeDestination.anime,
      windowsHighlight: _scope != null,
      title: _keyword.isEmpty ? '搜索' : '搜索：$_keyword',
      searchController: _queryController,
      searchScope: _scope,
      onSearch: _submit,
      onOpenSuggestion: context.openDetail,
      onBack: () => safeNavigateBack(context),
      child: _SearchResultBody(
        key: ValueKey(_request),
        catalog: _catalog,
        preview: _catalog.hasValue
            ? const []
            : previewSearchSubjects(
                _keyword,
                ref.watch(
                  animeControllerProvider.select(
                    (state) => state.value?.homeFeed,
                  ),
                ),
                scope: _scope,
              ),
        external: _external,
        keyword: _keyword,
        scope: _scope,
        onRetry: () => setState(() => _load(retry: true)),
        onScopeChanged: _setScope,
        onOpenTorrent: (resource) => _openTorrentResource(context, resource),
      ),
    );
  }
}

class _SearchResultBody extends StatelessWidget {
  const _SearchResultBody({
    super.key,
    required this.catalog,
    required this.preview,
    required this.external,
    required this.keyword,
    required this.scope,
    required this.onRetry,
    required this.onScopeChanged,
    required this.onOpenTorrent,
  });

  final AsyncValue<List<AnimeSubject>> catalog;
  final List<AnimeSubject> preview;
  final AsyncValue<SourceAdapterBatch<TorrentResource>> external;
  final String keyword;
  final SubjectContentType? scope;
  final VoidCallback onRetry;
  final ValueChanged<SubjectContentType?> onScopeChanged;
  final ValueChanged<TorrentResource> onOpenTorrent;

  @override
  Widget build(BuildContext context) {
    final subjects = catalog.value ?? preview;
    final liveSubjects = scope == null
        ? subjects
              .where((item) => item.source.startsWith('m3u-channel:'))
              .toList(growable: false)
        : const <AnimeSubject>[];
    final mediaSubjects = rankSearchSubjects(
      keyword,
      subjects.where((item) => !item.source.startsWith('m3u-channel:')),
      scope: scope,
    );
    final torrents = external.value?.items ?? const <TorrentResource>[];
    final externalError =
        external.hasError || external.value?.hasFailures == true;
    final loading = catalog.isLoading || external.isLoading;
    final windows = AppLayout.isWindows(context);
    final gridInsets = windows
        ? _windowsListInsets(context, top: 0, bottom: 0)
        : const EdgeInsets.only(left: 24);
    final scopeChips = SliverToBoxAdapter(
      child: Padding(
        padding: windows
            ? _windowsListInsets(context, top: 6, bottom: 0)
            : const EdgeInsets.fromLTRB(24, 10, 8, 2),
        child: windows
            ? _WindowsTabs(
                labels: [for (final option in _searchScopeOptions) option.$2],
                selected: _searchScopeOptions.indexWhere(
                  (option) => option.$1 == scope,
                ),
                onChanged: (index) =>
                    onScopeChanged(_searchScopeOptions[index].$1),
              )
            : Wrap(
                spacing: 8,
                children: [
                  for (final option in _searchScopeOptions)
                    FilterChip(
                      label: Text(option.$2),
                      selected: scope == option.$1,
                      onSelected: (_) => onScopeChanged(option.$1),
                    ),
                ],
              ),
      ),
    );
    if (mediaSubjects.isEmpty && liveSubjects.isEmpty && torrents.isEmpty) {
      if (loading || catalog.hasError || externalError) {
        return CustomScrollView(
          slivers: [
            scopeChips,
            SliverFillRemaining(
              child: loading
                  ? PosterGridSkeleton(
                      count: 10,
                      padding: windows ? gridInsets : null,
                    )
                  : _SearchLoadError(onRetry: onRetry),
            ),
          ],
        );
      }
      return CustomScrollView(
        slivers: [
          scopeChips,
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyState(
              icon: Icons.search_off_rounded,
              title: '没有找到相关内容',
              message: scope == null
                  ? '可以换一个片名、频道名或字幕组关键词再试。'
                  : '这个分类里没有匹配结果，可以切到“全部”再搜一次。',
            ),
          ),
        ],
      );
    }

    return CustomScrollView(
      slivers: [
        scopeChips,
        if (catalog.isLoading && preview.isNotEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: windows
                  ? _windowsListInsets(context, top: 8, bottom: 4)
                  : const EdgeInsets.fromLTRB(24, 8, 16, 4),
              child: const Text('首页匹配，正在查找更多结果…'),
            ),
          ),
        if (catalog.hasError || externalError)
          _retryNotice(
            catalog.hasError
                ? preview.isNotEmpty
                      ? '影视搜索暂时失败，已展示首页匹配项。'
                      : '影视搜索暂时失败，已展示其他资源。'
                : '部分外部资源暂时打不开，已展示其余结果。',
            onRetry,
          ),
        if (mediaSubjects.isNotEmpty) ...[
          const _SearchSectionHeader(
            icon: Icons.movie_filter_outlined,
            title: '影视与资料',
          ),
          SliverPadding(
            padding: gridInsets,
            sliver: _SubjectGridSliver(subjects: mediaSubjects),
          ),
        ],
        if (liveSubjects.isNotEmpty) ...[
          const _SearchSectionHeader(
            icon: Icons.live_tv_outlined,
            title: '直播频道',
            subtitle: '来自已启用的 M3U 源，打开后会直接进入播放器',
          ),
          SliverPadding(
            padding: gridInsets,
            sliver: _SubjectGridSliver(subjects: liveSubjects),
          ),
        ],
        if (torrents.isNotEmpty) ...[
          const _SearchSectionHeader(
            icon: Icons.download_for_offline_outlined,
            title: 'BT / 磁力资源',
            subtitle: '需要用外部 BT 客户端打开，应用内不播放',
          ),
          SliverPadding(
            padding: windows
                ? gridInsets
                : const EdgeInsets.fromLTRB(24, 0, 8, 0),
            sliver: SliverList.separated(
              itemCount: torrents.length,
              itemBuilder: (context, index) => _TorrentResourceCard(
                resource: torrents[index],
                onOpen: () => onOpenTorrent(torrents[index]),
              ),
              separatorBuilder: (context, index) => const SizedBox(height: 10),
            ),
          ),
        ],
        SliverToBoxAdapter(child: SizedBox(height: windows ? 24 : 120)),
      ],
    );
  }
}

class _SearchSectionHeader extends StatelessWidget {
  const _SearchSectionHeader({
    required this.icon,
    required this.title,
    this.subtitle,
  });

  final IconData icon;
  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    return SliverToBoxAdapter(
      child: Padding(
        padding: AppLayout.isWindows(context)
            ? _windowsListInsets(context, top: 12, bottom: 12)
            : const EdgeInsets.fromLTRB(24, 18, 8, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: Theme.of(context).colorScheme.primary),
            const SizedBox(width: 10),
            Expanded(
              child: SectionTitle(title: title, subtitle: subtitle),
            ),
          ],
        ),
      ),
    );
  }
}

class _TorrentResourceCard extends StatelessWidget {
  const _TorrentResourceCard({required this.resource, required this.onOpen});

  final TorrentResource resource;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final meta = <String>[
      resource.sourceName,
      if (resource.category.trim().isNotEmpty) resource.category.trim(),
      if ((resource.sizeLabel ?? '').trim().isNotEmpty) resource.sizeLabel!,
      if (resource.seeders != null) '做种 ${resource.seeders}',
    ];
    return AppPanel(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 720;
          final details = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                resource.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  color: context.ink,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                meta.join(' · '),
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: context.inkMuted),
              ),
            ],
          );
          final action = FilledButton.icon(
            onPressed: onOpen,
            icon: const Icon(Icons.open_in_new, size: 18),
            label: const Text('外部客户端打开'),
          );
          if (compact) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [details, const SizedBox(height: 12), action],
            );
          }
          return Row(
            children: [
              Icon(
                Icons.cloud_download_outlined,
                color: Theme.of(context).colorScheme.primary,
                size: 30,
              ),
              const SizedBox(width: 14),
              Expanded(child: details),
              const SizedBox(width: 14),
              action,
            ],
          );
        },
      ),
    );
  }
}

Widget _retryNotice(
  String message,
  VoidCallback retry, {
  String label = '重试',
}) => SliverToBoxAdapter(
  child: Padding(
    padding: const EdgeInsets.fromLTRB(24, 6, 8, 8),
    child: AppPanel(
      borderColor: AppColors.borderBright,
      child: Wrap(
        spacing: 12,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(message),
          TextButton(onPressed: retry, child: Text(label)),
        ],
      ),
    ),
  ),
);

class _SearchLoadError extends StatelessWidget {
  const _SearchLoadError({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: AppPanel(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.wifi_off_rounded, color: context.inkMuted, size: 36),
            const SizedBox(height: 10),
            const Text('搜索暂时失败，请检查网络后重试。'),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh),
              label: const Text('重新搜索'),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> _openTorrentResource(
  BuildContext context,
  TorrentResource resource,
) async {
  final confirmed = await confirmAction(
    context,
    title: '交给外部 BT 客户端？',
    message: 'BT 下载会向对等网络暴露你的公网 IP，并可能消耗较多流量和磁盘空间。应用本身不会在线播放或后台下载这个资源。',
    confirm: '继续打开',
  );
  if (!confirmed || !context.mounted) return;

  var launched = false;
  try {
    launched = await launchUrl(
      resource.magnetUri,
      mode: LaunchMode.externalApplication,
    );
  } catch (_) {}
  if (launched || !context.mounted) return;

  await Clipboard.setData(ClipboardData(text: resource.magnetUri.toString()));
  if (context.mounted) {
    _showToast(context, '未找到可用的 BT 客户端，磁力链接已复制。');
  }
}

MaterialPageRoute<void> _detailRoute(
  AnimeSubject subject,
  PosterPreview? preview,
) {
  Widget page(BuildContext _) => DetailPage(subject: subject, preview: preview);
  return preview?.tag == null
      ? MaterialPageRoute<void>(builder: page)
      : _PosterRoute(builder: page);
}

class _PosterRoute extends MaterialPageRoute<void> {
  _PosterRoute({required super.builder});
  @override
  Duration get transitionDuration => AppMotion.standard;
  @override
  Duration get reverseTransitionDuration => AppMotion.quick;
}

class DetailPage extends ConsumerStatefulWidget {
  const DetailPage({super.key, required this.subject, this.preview});

  final AnimeSubject subject;
  final PosterPreview? preview;

  @override
  ConsumerState<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends ConsumerState<DetailPage> {
  late Future<AnimeDetailBundle> _detailFuture;
  Timer? _retryTimer;
  int _attempt = 0;
  ProvisionalCatalogDetail? _preview;

  @override
  void initState() {
    super.initState();
    _detailFuture = _loadDetail();
  }

  @override
  void didUpdateWidget(covariant DetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (catalogDetailKey(oldWidget.subject) !=
        catalogDetailKey(widget.subject)) {
      _preview = null;
      _detailFuture = _loadDetail();
    }
  }

  Future<AnimeDetailBundle> _loadDetail({bool autoRetry = true}) async {
    _retryTimer?.cancel();
    final attempt = ++_attempt;
    final controller = ref.read(animeControllerProvider.notifier);
    if (!controller.canAccessSubject(widget.subject)) {
      throw const RestrictedContentException();
    }
    final account = controller.accountContextVersion;
    final detail = await controller.detail(widget.subject);
    if (mounted &&
        attempt == _attempt &&
        !sameSubjectIdentity(widget.subject, detail.subject)) {
      throw const CatalogDetailFormatException();
    }
    if (mounted && attempt == _attempt && detail is ProvisionalCatalogDetail) {
      _preview = detail;
      if (autoRetry && detail is CatalogDetailPending) {
        _retryTimer = Timer(const Duration(seconds: 1), () {
          if (!mounted ||
              attempt != _attempt ||
              controller.accountContextVersion != account ||
              ModalRoute.of(context)?.isCurrent == false) {
            return;
          }
          setState(() {
            _detailFuture = _loadDetail(autoRetry: false);
          });
        });
      }
    }
    return detail;
  }

  // The offline index contains display numbers only. Never open its synthetic
  // ids, even briefly. A split broadcast can display 1 for absolute episode 39.
  Future<void> _confirmNumber(
    int number,
    void Function(AnimeDetailBundle, AnimeEpisode) play,
  ) async {
    final owner = ref.read(animeControllerProvider.notifier);
    final account = owner.accountContextVersion;
    final gate = ref.read(_resumeGate.notifier);
    final token = gate.begin(account);
    if (token == null) return;
    final request = _loadDetail(autoRetry: false);
    final attempt = _attempt;
    setState(() {
      _detailFuture = request;
    });
    final AnimeDetailBundle? result;
    final bool latest;
    try {
      result = await _whileOnPage(context, request);
    } catch (_) {
      // FutureBuilder owns the detail error and its retry action.
      return;
    } finally {
      latest = gate.finish(token);
    }
    if (result == null ||
        !latest ||
        !mounted ||
        _attempt != attempt ||
        !identical(owner, ref.read(animeControllerProvider.notifier)) ||
        !owner.isAccountViewCurrent ||
        !owner.isAccountContextCurrent(account) ||
        ModalRoute.isCurrentOf(context) == false ||
        !TickerMode.valuesOf(context).enabled) {
      return;
    }
    if (result is ProvisionalCatalogDetail) {
      _showToast(context, '暂时无法确认分集，请检查网络或选择已下载的剧集');
      return;
    }
    final rows = result.episodes.where(isMainEpisode);
    final exact = rows.where((e) => e.displayNumber == number).singleOrNull;
    if (exact == null ||
        exact.subjectId != result.subject.id ||
        rows.any((e) => e.seasonNumber != exact.seasonNumber)) {
      _showToast(context, '无法确认对应的季和集，请在最新列表中重新选择');
      return;
    }
    play(result, exact);
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(_visibleContentScope, (before, after) {
      final controller = ref.read(animeControllerProvider.notifier);
      if (before?.$1 == after.$1 &&
          controller.canAccessSubject(widget.subject)) {
        return;
      }
      setState(() {
        _preview = null;
        // This listener runs before FutureBuilder subscribes on the next
        // frame. A denied request may already have completed by then.
        _detailFuture = _loadDetail()..ignore();
      });
    });
    return FutureBuilder<AnimeDetailBundle>(
      key: ValueKey(ref.watch(_visibleContentScope)),
      future: _detailFuture,
      builder: (context, snapshot) {
        final owner = ref.read(animeControllerProvider.notifier);
        if (snapshot.error is RestrictedContentException ||
            !owner.canAccessSubject(widget.subject)) {
          return const UnavailableContentPage();
        }
        final cacheKey = catalogDetailKey(widget.subject);
        final selected = ref.watch(
          animeControllerProvider.select((async) {
            final state = async.value;
            return (
              detail: state?.selectedSubjects[cacheKey],
              following:
                  state?.following.any(
                    (item) => sameSubjectIdentity(item.subject, widget.subject),
                  ) ??
                  false,
              collected:
                  state?.favorites.any(
                    (item) => sameSubjectIdentity(item.subject, widget.subject),
                  ) ??
                  false,
              history: state?.history
                  .where(
                    (item) => sameSubjectIdentity(item.subject, widget.subject),
                  )
                  .firstOrNull,
            );
          }),
        );
        final waiting = snapshot.connectionState != ConnectionState.done;
        final detail =
            selected.detail ?? (waiting ? null : snapshot.data) ?? _preview;
        if (detail != null && !owner.canAccessSubject(detail.subject)) {
          return const UnavailableContentPage();
        }
        final loading =
            waiting && (detail == null || detail is CatalogDetailPending);
        final bundle =
            detail ??
            AnimeDetailBundle(
              subject: widget.subject,
              episodes: const [],
              characters: const [],
              staff: const [],
              recommendations: const [],
            );
        final offline = bundle is CatalogOfflineDetail;
        final local = offline
            ? _downloadedEpisodes(
                bundle.subject,
                ref.watch(
                  animeControllerProvider.select((s) => s.value?.offlineTasks),
                ),
              )
            : const <AnimeEpisode, MediaDownloadTask>{};
        final showEpisodes =
            (offline && (local.isNotEmpty || bundle.episodes.isNotEmpty)) ||
            subjectContentTypeOf(bundle.subject) != SubjectContentType.movie ||
            bundle.episodes.length > 1;
        final following = selected.following;
        final collected = selected.collected;
        final historyEntry = selected.history;
        final windows = AppLayout.isWindows(context);
        final gutter = windows ? AppLayout.windowsGutter(context) : null;
        final compact = MediaQuery.sizeOf(context).width < 760;

        final accountContextVersion = owner.accountContextVersion;
        final downloadsSupported = owner.supportsOfflineDownloads;
        final live = bundle.subject.source.startsWith('m3u-channel:');
        final canBatch =
            !offline &&
            downloadsSupported &&
            !live &&
            bundle.episodes.any(isMainEpisode);
        final schedule = ref.watch(
          episodeScheduleProvider((bundle.subject, bundle.episodes)),
        );
        bool currentView() =>
            context.mounted &&
            owner.isAccountViewCurrent &&
            owner.canAccessSubject(bundle.subject) &&
            owner.isAccountContextCurrent(accountContextVersion) &&
            identical(owner, ref.read(animeControllerProvider.notifier));
        void batchDownload() {
          if (!currentView()) return;
          showBatchDownloadSheet(
            context,
            ref,
            bundle: bundle,
            historyEntry: historyEntry,
          );
        }

        final start = offline
            ? _savedOfflineEpisode(historyEntry, local)
            : episodeToStart(bundle.episodes, historyEntry);

        void play(AnimeDetailBundle source, AnimeEpisode episode) {
          if (!currentView() || !owner.canAccessSubject(source.subject)) return;
          ref.read(_resumeGate.notifier).cancel();
          final task = local[episode];
          if (source is CatalogOfflineDetail &&
              task == null &&
              !identical(episode, start)) {
            unawaited(_confirmNumber(episode.displayNumber, play));
            return;
          }
          if (task != null &&
              !(ref
                      .read(animeControllerProvider)
                      .value
                      ?.offlineTasks
                      .contains(task) ??
                  false)) {
            return;
          }
          _attempt++;
          final provisional = source is ProvisionalCatalogDetail;
          context.push(
            '/player',
            extra: PlaySessionRequest(
              subject: task?.subject ?? source.subject,
              episodes: provisional ? [episode] : source.episodes,
              episode: episode,
              resumePosition:
                  historyEntry?.resumePositionFor(episode) ?? Duration.zero,
              inventoryScope: owner.playbackInventoryScope,
              offlineOnly: task != null,
              initialLine: provisional
                  ? task?.localPlaybackLine
                  : owner.prefetchedLineForEpisode(source.subject, episode),
            ),
          );
        }

        final resume = historyEntry?.episode != null ? start : null;
        // The catalogue publishes episodes before optional metadata. Keep
        // these tabs in place even when that second request returns no rows.
        final reserveMetadata =
            (widget.subject.source == 'bangumi' && widget.subject.id > 0) ||
            widget.subject.source.startsWith('tmdb');
        final pendingMetadata = reserveMetadata
            ? owner.pendingDetailMetadata(widget.subject)
            : null;
        Widget metadataPlaceholder(String label) {
          Widget status(bool busy) {
            final message = busy
                ? '正在加载$label…'
                : offline
                ? '离线时无法加载$label'
                : snapshot.hasError || detail is CatalogDetailPending
                ? '$label暂时无法加载，请在上方重试'
                : '暂无$label';
            return ListView(
              padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 16),
              children: [
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            );
          }

          if (loading || pendingMetadata == null) return status(loading);
          return FutureBuilder<void>(
            future: pendingMetadata,
            builder: (_, progress) =>
                status(progress.connectionState != ConnectionState.done),
          );
        }

        // A movie may need a manual picker only after its episode list
        // arrives. Append it so an already active metadata tab stays put.
        final moviePicker =
            reserveMetadata &&
            subjectContentTypeOf(widget.subject) == SubjectContentType.movie;
        final picker =
            showEpisodes || (start == null && bundle.episodes.isNotEmpty)
            ? loading
                  ? const DetailTabsSkeleton()
                  : _EpisodeGrid(
                      bundle: bundle,
                      schedule: schedule,
                      selected: start,
                      local: local.keys.toList(growable: false),
                      onPlay: (episode) => play(bundle, episode),
                      onBatch: canBatch ? batchDownload : null,
                    )
            : null;
        final tabs = <String, Widget>{
          '简介': _DetailInfo(bundle: bundle, loading: loading),
          if (!moviePicker && picker != null) '选集': picker,
          if (reserveMetadata || bundle.characters.isNotEmpty)
            '角色': bundle.characters.isEmpty
                ? metadataPlaceholder('角色资料')
                : _DetailGrid(
                    items: bundle.characters,
                    tile: (context, item) => _PersonTile(
                      imageUrl: item.imageUrl,
                      name: item.name,
                      role: item.relation,
                      line: 'CV: ${item.cv}',
                    ),
                  ),
          if (reserveMetadata || bundle.staff.isNotEmpty)
            '职员': bundle.staff.isEmpty
                ? metadataPlaceholder('职员资料')
                : _DetailGrid(
                    items: bundle.staff,
                    tile: (context, item) => _PersonTile(
                      imageUrl: item.imageUrl,
                      name: item.name,
                      role: item.role,
                      line: item.career,
                    ),
                  ),
          if (reserveMetadata || bundle.recommendations.isNotEmpty)
            '推荐': bundle.recommendations.isEmpty
                ? metadataPlaceholder('相关推荐')
                : _DetailGrid(
                    items: bundle.recommendations,
                    delegate: _gridDelegate,
                    tile: (context, item) => PosterCard(
                      subject: _publicSubjectMetadata(context, item.subject),
                      badge: _publicMetadataValue(item.relation),
                      onOpenWithPoster: (preview) => Navigator.of(
                        context,
                      ).pushReplacement(_detailRoute(item.subject, preview)),
                      onTap: () => Navigator.of(context).pushReplacement(
                        MaterialPageRoute(
                          builder: (_) => DetailPage(subject: item.subject),
                        ),
                      ),
                    ),
                  ),
          if (moviePicker && picker != null) '选集': picker,
        };
        final labels = tabs.keys.toList(growable: false);
        final episodeTab = labels.indexOf('选集');

        return DefaultTabController(
          key: ValueKey((
            owner,
            accountContextVersion,
            bundle.subject.identityKey,
          )),
          length: tabs.length,
          animationDuration: windows ? Duration.zero : null,
          child: AppChrome(
            active: _activeForSubject(bundle.subject, windows: windows),
            showSearch: windows,
            onSearch: windows ? context.openSearch : null,
            onOpenSuggestion: windows ? context.openDetail : null,
            title: bundle.subject.title,
            onBack: () => safeNavigateBack(context),
            bottomPlayer: historyEntry == null
                ? null
                : _MiniNowPlaying(historyEntry),
            child: NestedScrollView(
              key: const ValueKey('detailUnifiedScroll'),
              headerSliverBuilder: (context, innerBoxIsScrolled) => [
                if (!loading &&
                    (detail is ProvisionalCatalogDetail ||
                        (detail == null && snapshot.hasError)))
                  _retryNotice(
                    snapshot.error is FormatException
                        ? '作品或分集信息有误，暂时无法播放。'
                        : offline
                        ? snapshot.hasError
                              ? '暂时无法确认分集，请重试。'
                              : waiting
                              ? '正在确认分集…'
                              : '临时编号需联网确认。'
                        : detail is CatalogDetailPending
                        ? '分集资料还没准备好，请稍后重试。'
                        : '作品详情加载失败，请稍后重试。',
                    () => setState(() {
                      _detailFuture = _loadDetail(autoRetry: false);
                    }),
                    label: '重新加载',
                  ),
                SliverToBoxAdapter(
                  key: _episodeActionKey(
                    start,
                    bundle,
                    local.containsKey(start),
                  ),
                  child: _DetailHero(
                    key: const ValueKey('detailHero'),
                    subject: bundle.subject,
                    preview: widget.preview,
                    following: following,
                    collected: collected,
                    loading: loading,
                    offline: offline,
                    onPlay: start != null
                        ? () => play(bundle, start)
                        : episodeTab >= 0 &&
                              (bundle.episodes.isNotEmpty || local.isNotEmpty)
                        ? () => DefaultTabController.of(
                            context,
                          ).animateTo(episodeTab)
                        : null,
                    resume: resume,
                    nextRelease: schedule.next,
                    missingHistory:
                        !offline && start == null && bundle.episodes.isNotEmpty,
                    onFollowing: () async {
                      if (!currentView()) return;
                      zelunaSelectionHaptic();
                      final selected = await ref
                          .read(animeControllerProvider.notifier)
                          .toggleFollowing(bundle.subject);
                      if (context.mounted) {
                        _showToast(context, selected ? '已加入追番列表' : '已取消追番');
                      }
                    },
                    onCollect: () async {
                      if (!currentView()) return;
                      zelunaSelectionHaptic();
                      final selected = await ref
                          .read(animeControllerProvider.notifier)
                          .toggleFavorite(bundle.subject);
                      if (context.mounted) {
                        _showToast(context, selected ? '已加入收藏列表' : '已取消收藏');
                      }
                    },
                    onDownload: () async {
                      if (!currentView()) return;
                      if (offline && downloadsSupported) {
                        _attempt++;
                        context.openCatalogRoute('/profile/offline');
                        return;
                      }
                      final controller = ref.read(
                        animeControllerProvider.notifier,
                      );
                      if (!downloadsSupported) {
                        _showToast(context, '网页版暂不支持离线下载，请使用桌面或移动客户端。');
                        return;
                      }
                      if (live) {
                        _showToast(context, '直播频道暂不支持离线下载。');
                        return;
                      }
                      if (bundle.episodes.length > 1 && canBatch) {
                        batchDownload();
                        return;
                      }
                      final episode = bundle.episodes.singleOrNull;
                      if (episode == null) {
                        _showToast(context, '这部作品还没有可下载的集数');
                        return;
                      }
                      final account = controller.accountContextVersion;
                      final permit = await confirmDownloadNetwork(context, ref);
                      if (permit == null ||
                          !context.mounted ||
                          !controller.isAccountContextCurrent(account)) {
                        return;
                      }
                      _showToast(context, '正在准备下载…');
                      final message = await controller.queueOffline(
                        bundle.subject,
                        episode,
                        allowMobile: permit == DownloadPermit.mobileOnce,
                      );
                      if (context.mounted) _showToast(context, message);
                    },
                  ),
                ),
                SliverPersistentHeader(
                  pinned: true,
                  delegate: _DetailTabsHeaderDelegate(
                    compact: compact,
                    labels: labels,
                  ),
                ),
              ],
              body: Padding(
                padding: EdgeInsets.fromLTRB(
                  gutter ?? (compact ? 14 : 24),
                  12,
                  gutter ?? (compact ? 14 : 24),
                  0,
                ),
                child: TabBarView(
                  children: tabs.values.toList(growable: false),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

ChromeDestination _activeForSubject(
  AnimeSubject subject, {
  required bool windows,
}) {
  return switch (subjectContentTypeOf(subject)) {
    SubjectContentType.anime =>
      windows ? ChromeDestination.anime : ChromeDestination.home,
    SubjectContentType.series => ChromeDestination.series,
    SubjectContentType.movie => ChromeDestination.movie,
  };
}

class _HomeCategoryBar extends StatelessWidget {
  const _HomeCategoryBar({required this.selected, required this.onChanged});

  final AnimeHomeTab selected;
  final ValueChanged<AnimeHomeTab> onChanged;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 36,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: AnimeHomeTab.values.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final tab = AnimeHomeTab.values[index];
          return _CategoryChip(
            label: tab.label,
            selected: tab == selected,
            onTap: () => onChanged(tab),
          );
        },
      ),
    );
  }
}

class _CategoryChip extends StatelessWidget {
  const _CategoryChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = selected ? scheme.primary : scheme.surfaceContainer;
    final fg = selected ? scheme.onPrimary : scheme.onSurface;
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(AppRadius.sm),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Center(
            child: Text(
              label,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: fg,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MiniNowPlaying extends ConsumerWidget {
  const _MiniNowPlaying([this.current]);
  final LibraryEntry? current;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final entry = current ?? ref.watch(_latestEntry);
    if (entry == null) return const SizedBox.shrink();
    return _ResumeTile(entry: entry);
  }
}

class _RetryAnimeHome extends ConsumerStatefulWidget {
  const _RetryAnimeHome();

  @override
  ConsumerState<_RetryAnimeHome> createState() => _RetryAnimeHomeState();
}

class _RetryAnimeHomeState extends ConsumerState<_RetryAnimeHome> {
  bool _busy = false;

  Future<void> _retry() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await ref.read(animeControllerProvider.notifier).retryAnimeHome();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Center(
    child: TextButton.icon(
      key: const ValueKey('retry-anime-home'),
      icon: const Icon(Icons.refresh_rounded, size: 18),
      onPressed: _busy ? null : _retry,
      label: Text(_busy ? '正在更新番剧…' : '番剧加载失败，点击重试'),
    ),
  );
}

class _RecommendTab extends StatefulWidget {
  const _RecommendTab({
    super.key,
    required this.feed,
    required this.retryAnime,
    required this.hasHistory,
    required this.personalizedRecommendations,
    required this.onRefresh,
    required this.onRotate,
    required this.onVisible,
    required this.onNotInterested,
  });

  final AnimeHomeFeed feed;
  final bool retryAnime;
  final bool hasHistory;
  final bool personalizedRecommendations;
  final Future<void> Function() onRefresh;
  final VoidCallback onRotate;
  final VoidCallback onVisible;
  final FutureOr<void> Function(AnimeSubject subject) onNotInterested;

  @override
  State<_RecommendTab> createState() => _RecommendTabState();
}

class _RecommendTabState extends State<_RecommendTab> {
  static const _heroAutoplayInterval = Duration(seconds: 6);

  late final PageController _heroController;
  final _scrollController = ScrollController();
  final _heroIndex = ValueNotifier(0);
  int _heroCount = 0;
  Timer? _heroTimer;
  bool _heroHovering = false;
  bool _showAllRecommendations = false;
  final Set<String> _dismissedRecommendationKeys = {};
  final _posters = _HomePosterPool();

  @override
  void initState() {
    super.initState();
    _heroController = PageController();
    _heroTimer = Timer.periodic(_heroAutoplayInterval, (_) => _autoAdvance());
    TabReselectBus.register('/', _scrollToTop);
  }

  void _scrollToTop() {
    if (!mounted) return;
    scrollControllerToTop(
      _scrollController,
      reduceMotion: MediaQuery.disableAnimationsOf(context),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (TickerMode.valuesOf(context).enabled) widget.onVisible();
  }

  void _autoAdvance() {
    if (!mounted || _heroHovering || _heroCount < 2) return;
    if (!TickerMode.valuesOf(context).enabled) return;
    if (MediaQuery.disableAnimationsOf(context)) return;
    _animateToHero((_heroIndex.value + 1) % _heroCount);
  }

  @override
  void didUpdateWidget(covariant _RecommendTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.feed.recommended, widget.feed.recommended) ||
        oldWidget.feed.hero.identityKey != widget.feed.hero.identityKey) {
      if (TickerMode.valuesOf(context).enabled) widget.onVisible();
      _heroIndex.value = 0;
      if (_heroController.hasClients && _heroController.page != 0) {
        _heroController.jumpToPage(0);
      }
      if (_dismissedRecommendationKeys.isNotEmpty) {
        _dismissedRecommendationKeys.retainAll(
          widget.feed.recommended.map(_recommendationCardKey),
        );
      }
    }
  }

  @override
  void dispose() {
    TabReselectBus.unregister('/', _scrollToTop);
    _heroTimer?.cancel();
    _heroController.dispose();
    _heroIndex.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final heroSubjects = _heroSubjects(widget.feed);
    _heroCount = heroSubjects.length;
    final recommended = widget.feed.recommended;
    final recommendations = _dismissedRecommendationKeys.isEmpty
        ? recommended
        : recommended.where(_notDismissed).toList(growable: false);
    if (AppLayout.isWindows(context)) {
      return LayoutBuilder(
        builder: (context, constraints) => _buildFeed(
          context,
          heroSubjects,
          recommendations,
          windowsWidth: constraints.maxWidth,
        ),
      );
    }
    return _buildFeed(context, heroSubjects, recommendations);
  }

  Widget _buildFeed(
    BuildContext context,
    List<AnimeSubject> heroSubjects,
    List<AnimeSubject> recommendations, {
    double? windowsWidth,
  }) {
    final windows = windowsWidth != null;
    final columns = windows ? WindowsPosterGrid.columns(windowsWidth) : 1;
    final sidePanel =
        windows &&
        windowsWidth >= 900 &&
        heroSubjects.isNotEmpty &&
        (widget.hasHistory || heroSubjects.length > 1);
    final total = recommendations.length;
    // Preview full rows without reordering the batch or dropping its tail.
    final preview = windows && total > columns && total != columns * 3
        ? math.min(2, total ~/ columns) * columns
        : total;
    final visible = preview < total && !_showAllRecommendations
        ? recommendations.take(preview).toList(growable: false)
        : recommendations;
    final posters = _posters.bind(
      visible,
      _preferChineseMetadata(context),
      widget.personalizedRecommendations,
    );
    final carousel = _HeroCarousel(
      controller: _heroController,
      subjects: heroSubjects,
      currentPage: _heroIndex,
      onDotTap: _animateToHero,
    );
    final rotate = TextButton.icon(
      key: const ValueKey('rotate-home-recommendations'),
      onPressed: recommendations.isEmpty ? null : widget.onRotate,
      icon: const Icon(Icons.shuffle_rounded, size: 18),
      label: const Text('换一批'),
    );
    return RefreshIndicator(
      onRefresh: widget.onRefresh,
      child: CustomScrollView(
        controller: _scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          if (heroSubjects.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(0, 0, 0, 14),
                child: MouseRegion(
                  onEnter: (_) => _heroHovering = true,
                  onExit: (_) => _heroHovering = false,
                  child: windows
                      ? _windowsSpotlight(
                          context,
                          carousel,
                          heroSubjects,
                          windowsWidth,
                          columns,
                          sidePanel,
                        )
                      : carousel,
                ),
              ),
            ),
          if (widget.hasHistory && !sidePanel) ...[
            const SliverToBoxAdapter(child: _HomeContinueWatchingStrip()),
            const SliverToBoxAdapter(child: SizedBox(height: 16)),
          ],
          SliverToBoxAdapter(
            child: SectionTitle(
              title: '为你推荐',
              icon: Icons.auto_awesome_rounded,
              action: preview == total
                  ? rotate
                  : Wrap(
                      children: [
                        rotate,
                        TextButton.icon(
                          key: const ValueKey('expand-home-recommendations'),
                          onPressed: () => setState(() {
                            _showAllRecommendations = !_showAllRecommendations;
                          }),
                          icon: Icon(
                            _showAllRecommendations
                                ? Icons.expand_less_rounded
                                : Icons.expand_more_rounded,
                            size: 18,
                          ),
                          label: Text(
                            _showAllRecommendations ? '收起' : '展开全部 $total 部',
                          ),
                        ),
                      ],
                    ),
            ),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 10)),
          if (recommendations.isEmpty)
            SliverToBoxAdapter(
              child: windows
                  ? Center(
                      child: TextButton.icon(
                        icon: const Icon(Icons.refresh_rounded),
                        label: const Text('暂无推荐，点击刷新'),
                        onPressed: widget.onRefresh,
                      ),
                    )
                  : const Text('暂时没有新的推荐，试试下拉刷新'),
            )
          else
            _SubjectGridSliver(
              subjects: visible,
              pool: posters,
              onDismiss: widget.personalizedRecommendations
                  ? _markNotInterested
                  : null,
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 20)),
          const SliverToBoxAdapter(
            child: SectionTitle(title: '新番更新', icon: Icons.update),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 10)),
          if (widget.retryAnime)
            const SliverToBoxAdapter(child: _RetryAnimeHome())
          else
            _SubjectGridSliver(subjects: widget.feed.recent),
          SliverToBoxAdapter(child: SizedBox(height: windows ? 28 : 120)),
        ],
      ),
    );
  }

  Widget _windowsSpotlight(
    BuildContext context,
    Widget carousel,
    List<AnimeSubject> subjects,
    double width,
    int columns,
    bool sidePanel,
  ) {
    const gap = WindowsPosterGrid.gap;
    // Use the same column edges as the posters below, even during rail resize.
    final sideWidth = sidePanel
        ? (width + gap) / columns * (columns / 3).round() - gap
        : 0.0;
    final extra = math.max(0.0, MediaQuery.textScalerOf(context).scale(1) - 1);
    // Keep the poster rows stationary when the rail or the queue changes.
    // Tiny landscape windows still need space for the first row of results.
    final height = math
        .min(110 + width / 8, MediaQuery.sizeOf(context).height * 0.34)
        .clamp(168.0, 344.0);
    return SizedBox(
      key: const ValueKey('windows-home-spotlight'),
      height: height + extra * 150,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: carousel),
          if (sidePanel) ...[
            const SizedBox(width: gap),
            SizedBox(
              key: const ValueKey('windows-home-queue'),
              width: sideWidth,
              child: _WindowsHomeQueue(
                history: widget.hasHistory,
                subjects: subjects,
                currentPage: _heroIndex,
                onSelect: _animateToHero,
              ),
            ),
          ],
        ],
      ),
    );
  }

  bool _notDismissed(AnimeSubject subject) =>
      !_dismissedRecommendationKeys.contains(_recommendationCardKey(subject));

  List<AnimeSubject> _heroSubjects(AnimeHomeFeed feed) {
    final recommendations = feed.recommended;
    if (feed.visiblePicks.isEmpty) return const [];
    final hero = _recommendationCardKey(feed.hero);
    bool other(AnimeSubject s) => _recommendationCardKey(s) != hero;
    bool banner(AnimeSubject s) => (s.bannerUrl ?? '').trim().isNotEmpty;
    final first = recommendations.take(8);
    final leading = first.map(_recommendationCardKey).toSet();
    final pool =
        feed.pinnedPicks?.skip(9) ??
        feed.recent
            .followedBy(feed.seriesHighlights)
            .followedBy(feed.movieHighlights);
    final extra = _distinctWorks(pool).where(other);
    final fallback = _distinctWorks(
      recommendations.skip(8).followedBy(first).followedBy(extra),
    ).where(other);
    // Deduplicate each pool before preferring banners. A later alternate
    // edition must never replace a hidden first match.
    Iterable<AnimeSubject> ordered() sync* {
      yield feed.hero;
      final hasExtraBanner = pool.any(banner);
      if (hasExtraBanner) {
        yield* extra.where(
          (s) => banner(s) && !leading.contains(_recommendationCardKey(s)),
        );
      }
      if (hasExtraBanner || recommendations.any(banner)) {
        yield* fallback.where(banner);
      }
      yield* fallback;
    }

    return _distinctWorks(ordered())
        .where(
          (s) =>
              _notDismissed(s) &&
              !feed.hiddenBannerSubjectKeys.contains(s.identityKey),
        )
        .take(7)
        .toList(growable: false);
  }

  Future<void> _markNotInterested(AnimeSubject subject) async {
    final key = _recommendationCardKey(subject);
    setState(() => _dismissedRecommendationKeys.add(key));
    try {
      await widget.onNotInterested(subject);
    } catch (_) {
      if (!mounted) return;
      setState(() => _dismissedRecommendationKeys.remove(key));
      _showToast(context, '暂时无法更新推荐偏好');
    }
  }

  void _animateToHero(int index) {
    if (!_heroController.hasClients) return;
    if (AppLayout.isWindows(context) &&
        MediaQuery.disableAnimationsOf(context)) {
      _heroController.jumpToPage(index);
      return;
    }
    _heroController.animateToPage(
      index,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
  }
}

class _RecommendationCardMenu extends StatelessWidget {
  const _RecommendationCardMenu({
    required this.subject,
    required this.onNotInterested,
  });

  final AnimeSubject subject;
  final VoidCallback onNotInterested;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: PopupMenuButton<_RecommendationCardAction>(
        key: ValueKey('recommendation-menu-${_recommendationCardKey(subject)}'),
        tooltip: '推荐选项',
        padding: EdgeInsets.zero,
        child: const SizedBox(
          width: 40,
          height: 36,
          child: Icon(Icons.more_horiz_rounded, size: 18),
        ),
        onSelected: (action) {
          if (action == _RecommendationCardAction.notInterested) {
            zelunaSelectionHaptic();
            onNotInterested();
          }
        },
        itemBuilder: (context) => const [
          PopupMenuItem(
            value: _RecommendationCardAction.notInterested,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.block_rounded, size: 18),
                SizedBox(width: 10),
                Text('不感兴趣'),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

enum _RecommendationCardAction { notInterested }

class _SubjectGrid extends StatelessWidget {
  const _SubjectGrid({required this.subjects});

  final List<AnimeSubject> subjects;

  @override
  Widget build(BuildContext context) {
    return CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        _SubjectGridSliver(
          subjects: subjects,
          padding: AppLayout.isWindows(context)
              ? const EdgeInsets.only(top: 8, bottom: 24)
              : const EdgeInsets.fromLTRB(0, 12, 8, 120),
        ),
      ],
    );
  }
}

class _SubjectGridSliver extends StatelessWidget {
  const _SubjectGridSliver({
    required this.subjects,
    this.padding,
    this.showPlaybackAvailability = false,
    this.pool,
    this.onDismiss,
  });

  final List<AnimeSubject> subjects;
  final EdgeInsets? padding;
  final bool showPlaybackAvailability;
  final _HomePosterPool? pool;
  final ValueChanged<AnimeSubject>? onDismiss;

  @override
  Widget build(BuildContext context) {
    final reserveScrollbar =
        !AppLayout.isWindows(context) &&
        MediaQuery.sizeOf(context).width >= 760;
    return SliverPadding(
      padding: padding ?? EdgeInsets.only(right: reserveScrollbar ? 8 : 0),
      sliver: AnimeCoverGrid(
        subjects: subjects,
        child: SliverGrid(
          gridDelegate: _gridDelegate(context),
          delegate: _PosterDelegate(this, _preferChineseMetadata(context)),
        ),
      ),
    );
  }

  Widget _poster(BuildContext context, int index) {
    final subject = subjects[index];
    final dismiss = onDismiss;
    final playback = showPlaybackAvailability;
    Widget buildCard(BuildContext context) => PosterCard(
      subject: _publicSubjectMetadata(context, subject),
      badge: playback ? subjectPlaybackLabel(subject) : null,
      trailing: dismiss == null
          ? null
          : _RecommendationCardMenu(
              subject: subject,
              onNotInterested: () => dismiss(subject),
            ),
      onTap: () => context.openDetail(subject),
      onOpenWithPoster: (preview) =>
          context.openDetail(subject, preview: preview),
    );
    return pool?.cell(subject, buildCard) ?? buildCard(context);
  }
}

// Retain only visited items in the active recommendation batch. The builder
// always receives the current mounted context, even after scrolling back.
class _HomePosterPool {
  final _cells = Map<AnimeSubject, Widget>.identity();
  final _indices = Map<AnimeSubject, int>.identity();
  (bool, bool)? _style;

  _HomePosterPool? bind(List<AnimeSubject> items, bool chinese, bool menus) {
    final style = (chinese, menus);
    if (style != _style) _cells.clear();
    _style = style;
    _indices.clear();
    for (var index = 0; index < items.length; index++) {
      _indices[items[index]] = index;
    }
    _cells.removeWhere((subject, _) => !_indices.containsKey(subject));
    // Repeated objects need independent slots, so leave those batches unkeyed.
    return _indices.length == items.length ? this : null;
  }

  int? locate(Key key) => key is ObjectKey ? _indices[key.value] : null;

  Widget cell(AnimeSubject subject, WidgetBuilder build) => _cells.putIfAbsent(
    subject,
    () => Builder(key: ObjectKey(subject), builder: build),
  );
}

// Flutter's default builder delegate recreates every visible child whenever a
// parent rebuilds. Compare all poster inputs, including actions and language.
class _PosterDelegate extends SliverChildBuilderDelegate {
  _PosterDelegate(this.grid, this.chinese)
    : super(
        grid._poster,
        childCount: grid.subjects.length,
        findChildIndexCallback: grid.pool?.locate,
      );

  final _SubjectGridSliver grid;
  final bool chinese;

  @override
  bool shouldRebuild(covariant _PosterDelegate oldDelegate) {
    final old = oldDelegate.grid;
    return chinese != oldDelegate.chinese ||
        grid.showPlaybackAvailability != old.showPlaybackAvailability ||
        grid.onDismiss != old.onDismiss ||
        !listEquals(grid.subjects, old.subjects);
  }
}

class _TileCloud extends StatelessWidget {
  const _TileCloud({required this.feed, required this.tags});

  final AnimeHomeFeed feed;
  final bool tags;

  void _open(BuildContext context, String name) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SubjectListPage(
          title: name,
          subtitle: tags ? '标签' : '分类',
          loader: (ref) {
            final controller = ref.read(animeControllerProvider.notifier);
            return tags
                ? controller.tagSubjects(name)
                : controller.categorySubjects(name);
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final items = [
      if (tags) ...[
        for (final t in feed.tags)
          if (!_isInternalMetadataLabel(t.name)) (t.name, t.count, t.imageUrl),
      ] else ...[
        for (final c in feed.categories)
          if (!_isInternalMetadataLabel(c.name)) (c.name, c.count, c.imageUrl),
      ],
    ];
    if (AppLayout.isWindows(context)) {
      return LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final target = (156 + width / 17).clamp(178.0, 266.0);
          final columns = math.max(1, ((width + 12) / (target + 12)).round());
          return GridView.builder(
            padding: const EdgeInsets.only(top: 8, bottom: 24),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: columns,
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: 1.95,
            ),
            itemCount: items.length,
            itemBuilder: (context, index) {
              final (name, count, imageUrl) = items[index];
              return _WindowsCategoryTile(
                name: name,
                count: count,
                imageUrl: imageUrl,
                onTap: () => _open(context, name),
              );
            },
          );
        },
      );
    }
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(0, 8, 8, 120),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: (MediaQuery.sizeOf(context).width / 160).floor().clamp(
          2,
          6,
        ),
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
        childAspectRatio: 2.35,
      ),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final (name, count, imageUrl) = items[index];
        final label = '$name($count)';
        return InkWell(
          onTap: () => _open(context, name),
          borderRadius: BorderRadius.circular(AppRadius.md),
          child: AppPanel(
            padding: EdgeInsets.zero,
            radius: AppRadius.md,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.md),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  PosterArt(coverUrl: imageUrl, title: label),
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Color(0x14000000),
                          Color(0x52000000),
                          Color(0xCC090A0E),
                        ],
                        stops: [0.0, 0.45, 1.0],
                      ),
                    ),
                  ),
                  Align(
                    alignment: Alignment.bottomLeft,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          color: AppColors.theaterInk,
                          fontWeight: FontWeight.w700,
                          shadows: const [
                            Shadow(
                              color: Color(0x99000000),
                              blurRadius: 4,
                              offset: Offset(0, 1),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _WindowsCategoryTile extends StatelessWidget {
  const _WindowsCategoryTile({
    required this.name,
    required this.count,
    required this.imageUrl,
    required this.onTap,
  });

  final String name;
  final int count;
  final String? imageUrl;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      button: true,
      label: '$name，$count 部',
      onTap: onTap,
      excludeSemantics: true,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.md),
        child: Stack(
          fit: StackFit.expand,
          children: [
            PosterArt(coverUrl: imageUrl),
            const DecoratedBox(
              decoration: BoxDecoration(gradient: AppOverlays.categoryCard),
            ),
            Align(
              alignment: Alignment.bottomLeft,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 8, 14, 12),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: Colors.white,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '$count 部',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: Colors.white.withValues(alpha: 0.88),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Material(
              color: Colors.transparent,
              child: InkWell(
                hoverColor: Colors.white.withValues(alpha: 0.10),
                onTap: onTap,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HomeContinueWatchingStrip extends ConsumerWidget {
  const _HomeContinueWatchingStrip();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final count = ref.watch(
      animeControllerProvider.select(
        (state) => math.min(8, state.value?.history.length ?? 0),
      ),
    );
    final compact = MediaQuery.sizeOf(context).width < 760;
    final tiny = MediaQuery.sizeOf(context).height < 480;
    void history() => context.openCatalogRoute('/history');

    final row = SizedBox(
      height: math.max(
        tiny ? 64.0 : 84.0,
        30 + MediaQuery.textScalerOf(context).scale(30),
      ),
      child: HorizontalScrollStrip(
        builder: (context, controller) => ListView.separated(
          controller: controller,
          scrollDirection: Axis.horizontal,
          itemCount: count,
          separatorBuilder: (_, _) => const SizedBox(width: 12),
          itemBuilder: (context, index) => Consumer(
            builder: (context, ref, _) {
              final entry = ref.watch(
                animeControllerProvider.select(
                  (state) => state.value?.history.elementAtOrNull(index),
                ),
              );
              if (entry == null) return const SizedBox.shrink();
              return SizedBox(
                width: compact ? 218 : 254,
                child: _ResumeTile(entry: entry, showDetail: true),
              );
            },
          ),
        ),
      ),
    );
    if (tiny) {
      return Row(
        children: [
          IconButton(
            tooltip: '全部历史',
            onPressed: history,
            icon: const Icon(Icons.history_rounded),
          ),
          Expanded(child: row),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionTitle(
          title: '继续观看',
          icon: Icons.play_circle_outline_rounded,
          action: TextButton(onPressed: history, child: const Text('全部历史')),
        ),
        const SizedBox(height: 10),
        row,
      ],
    );
  }
}

class _WindowsHomeQueue extends ConsumerStatefulWidget {
  const _WindowsHomeQueue({
    required this.history,
    required this.subjects,
    required this.currentPage,
    required this.onSelect,
  });

  final bool history;
  final List<AnimeSubject> subjects;
  final ValueNotifier<int> currentPage;
  final ValueChanged<int> onSelect;

  @override
  ConsumerState<_WindowsHomeQueue> createState() => _WindowsHomeQueueState();
}

class _WindowsHomeQueueState extends ConsumerState<_WindowsHomeQueue> {
  int _page = 0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final history = widget.history;
    final count = history
        ? ref.watch(
            animeControllerProvider.select(
              (state) => math.min(8, state.value?.history.length ?? 0),
            ),
          )
        : widget.subjects.length - 1;
    if (count == 0) return const SizedBox.shrink();
    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(AppRadius.lg),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final columns = constraints.maxWidth >= 580 && count >= 4 ? 2 : 1;
            final scale = MediaQuery.textScalerOf(context);
            final space =
                constraints.maxHeight - math.max(48, scale.scale(20) + 20);
            final rowHeight = scale.scale(25.5) * 1.2 + 25;
            final capacity = (space / rowHeight).floor().clamp(1, 4);
            final rows = math.min(count ~/ columns, capacity);
            final pageSize = rows * columns;
            final lastPage = (count - 1) ~/ pageSize;
            final page = _page.clamp(0, lastPage);
            Widget entries(int start) => Column(
              children: [
                for (var row = 0; row < rows; row++)
                  Expanded(
                    child: Row(
                      children: [
                        for (var col = 0; col < columns; col++)
                          Expanded(
                            child: _entry(
                              start + row * columns + col,
                              large: rows == 1,
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            );
            return Column(
              children: [
                Row(
                  children: [
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        history ? '继续观看' : '更多精选',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    if (history && lastPage > 0) ...[
                      IconButton(
                        tooltip: '上一组',
                        icon: const Icon(Icons.chevron_left_rounded),
                        onPressed: page == 0
                            ? null
                            : () => setState(() => _page = page - 1),
                      ),
                      IconButton(
                        tooltip: '下一组',
                        icon: const Icon(Icons.chevron_right_rounded),
                        onPressed: page == lastPage
                            ? null
                            : () => setState(() => _page = page + 1),
                      ),
                    ],
                    if (history)
                      TextButton(
                        onPressed: () => context.openCatalogRoute('/history'),
                        child: const Text('全部'),
                      )
                    else
                      const SizedBox(height: 40),
                  ],
                ),
                Expanded(
                  child: history
                      ? entries(math.min(page * pageSize, count - pageSize))
                      : ValueListenableBuilder<int>(
                          valueListenable: widget.currentPage,
                          builder: (context, index, _) => entries(index + 1),
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _entry(int index, {required bool large}) {
    if (!widget.history) {
      final page = index % widget.subjects.length;
      final subject = widget.subjects[page];
      return _WindowsQueueItem(
        subject: subject,
        subtitle: subject.heroMetadata,
        large: large,
        onTap: () => widget.onSelect(page),
      );
    }
    // A changing position only updates this item, never the whole home feed.
    return Consumer(
      builder: (context, ref, _) {
        final entry = ref.watch(
          animeControllerProvider.select(
            (state) => state.value?.history.elementAtOrNull(index),
          ),
        );
        if (entry == null) return const SizedBox.shrink();
        final subtitle = _resumeCaption(entry);
        final action = historyPlaybackAction(context, entry);
        return _WindowsQueueItem(
          tapKey: action.key,
          subject: entry.subject,
          subtitle: subtitle.isEmpty ? entry.subject.heroMetadata : subtitle,
          progress: entry.playbackProgress,
          large: large,
          onTap: action.play,
          onDetail: action.details,
          entry: entry,
        );
      },
    );
  }
}

class _WindowsQueueItem extends StatelessWidget {
  const _WindowsQueueItem({
    this.tapKey,
    this.onDetail,
    required this.subject,
    required this.subtitle,
    required this.large,
    required this.onTap,
    this.entry,
    this.progress,
  });

  final AnimeSubject subject;
  final Key? tapKey;
  final VoidCallback? onDetail;
  final String subtitle;
  final bool large;
  final VoidCallback onTap;
  final LibraryEntry? entry;
  final double? progress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final radius = BorderRadius.circular(AppRadius.sm);
    final portrait = large && (subject.coverUrl ?? '').isNotEmpty;
    return Tooltip(
      message: '${entry == null ? '' : '继续播放 '}${subject.title}\n$subtitle',
      excludeFromSemantics: true,
      child: InkWell(
        key: tapKey ?? ValueKey(subject.identityKey),
        onTap: onTap,
        borderRadius: radius,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          child: Row(
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: large ? 148 : 116),
                child: AspectRatio(
                  aspectRatio: portrait
                      ? WindowsPosterGrid.aspectRatio
                      : 16 / 9,
                  child: ClipRRect(
                    borderRadius: radius,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        PosterArt(
                          animeKey: animeArtworkKey(subject),
                          coverUrl: portrait
                              ? subject.coverUrl
                              : subject.bannerUrl,
                          fallbackCoverUrl: subject.coverUrl,
                          retainOnResize: true,
                          alignment: const Alignment(0, -0.4),
                        ),
                        if (entry != null)
                          Center(child: _ResumeIcon(entry!, overlay: true)),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      subject.title,
                      maxLines: large ? 2 : 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w700,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        height: 1.2,
                      ),
                    ),
                    if (progress != null) ...[
                      const SizedBox(height: 6),
                      LinearProgressIndicator(
                        value: progress,
                        minHeight: 3,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ],
                  ],
                ),
              ),
              if (onDetail != null) _HistoryDetailButton(onPressed: onDetail!),
            ],
          ),
        ),
      ),
    );
  }
}

class _HeroCarousel extends StatelessWidget {
  const _HeroCarousel({
    required this.controller,
    required this.subjects,
    required this.currentPage,
    required this.onDotTap,
  });
  final PageController controller;
  final List<AnimeSubject> subjects;
  final ValueNotifier<int> currentPage;
  final ValueChanged<int> onDotTap;

  @override
  Widget build(BuildContext context) {
    final items = subjects;
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 600;
        final extra = math.max(
          0.0,
          MediaQuery.textScalerOf(context).scale(1) - 1,
        );
        final height = (compact ? 218.0 : 264.0) + extra * 180;
        return ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          child: SizedBox(
            height: height,
            child: Stack(
              fit: StackFit.expand,
              children: [
                PageView.builder(
                  controller: controller,
                  itemCount: items.length,
                  onPageChanged: (page) => currentPage.value = page,
                  itemBuilder: (context, page) {
                    final subject = items[page];
                    return _HeroBannerSlide(
                      key: ValueKey((page, subject.identityKey)),
                      subject: subject,
                      hasControls: items.length > 1,
                      onTap: (preview) =>
                          context.openDetail(subject, preview: preview),
                    );
                  },
                ),
                if (items.length > 1)
                  Positioned(
                    left: compact ? 14 : 22,
                    right: compact ? 14 : 22,
                    bottom: 8,
                    child: ValueListenableBuilder<int>(
                      valueListenable: currentPage,
                      builder: (context, page, _) {
                        final index = page.clamp(0, items.length - 1);
                        return Row(
                          key: const ValueKey('homeCarouselControls'),
                          children: [
                            for (var i = 0; i < items.length; i++)
                              Semantics(
                                label: '第 ${i + 1} 张推荐',
                                selected: i == index,
                                button: true,
                                child: InkWell(
                                  onTap: () => onDotTap(i),
                                  borderRadius: BorderRadius.circular(6),
                                  child: SizedBox(
                                    width: i == index ? 26 : 16,
                                    height: 24,
                                    child: Center(
                                      child: AnimatedContainer(
                                        duration:
                                            MediaQuery.disableAnimationsOf(
                                              context,
                                            )
                                            ? Duration.zero
                                            : AppMotion.quick,
                                        height: 3.5,
                                        width: i == index ? 20 : 6,
                                        decoration: BoxDecoration(
                                          color: i == index
                                              ? (scheme.brightness ==
                                                        Brightness.dark
                                                    ? scheme.primary
                                                    : Colors.white)
                                              : Colors.white.withValues(
                                                  alpha: 0.36,
                                                ),
                                          borderRadius: BorderRadius.circular(
                                            3,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            const Spacer(),
                            if (!compact ||
                                (AppLayout.isWindows(context) &&
                                    constraints.maxWidth >= 264)) ...[
                              _HeroArrowButton(
                                icon: Icons.chevron_left_rounded,
                                tooltip: '上一张',
                                onTap: () => onDotTap(
                                  (index - 1 + items.length) % items.length,
                                ),
                              ),
                              const SizedBox(width: 6),
                              _HeroArrowButton(
                                icon: Icons.chevron_right_rounded,
                                tooltip: '下一张',
                                onTap: () =>
                                    onDotTap((index + 1) % items.length),
                              ),
                            ],
                          ],
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _HeroArrowButton extends StatelessWidget {
  const _HeroArrowButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.black.withValues(alpha: 0.45),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox.square(
            dimension: 30,
            child: Icon(icon, size: 20, color: Colors.white),
          ),
        ),
      ),
    );
  }
}

extension _HeroArtwork on AnimeSubject {
  String get heroMetadata {
    final location = _publicMetadataValue(region);
    return [
      year,
      if (location.isNotEmpty) location,
      if (subjectContentTypeOf(this) != SubjectContentType.movie &&
          totalEpisodes > 0)
        '全$totalEpisodes集',
    ].join(' · ');
  }

  Widget get backdrop => BackdropArt(
    bannerUrl: bannerUrl,
    posterUrl: coverUrl,
    animeKey: animeArtworkKey(this),
  );

  Widget heroPoster(
    bool compact, {
    bool detail = false,
    PosterPreview? preview,
    ValueChanged<PosterPreview>? onPreview,
  }) {
    final size = detail
        ? (compact ? const Size(100, 148) : const Size(148, 214))
        : (compact ? const Size(92, 136) : const Size(132, 186));
    final animeKey = animeArtworkKey(this);
    final poster = Container(
      width: size.width,
      height: size.height,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        boxShadow: AppShadows.poster,
        border: Border.all(
          color: Colors.white.withValues(alpha: detail ? 0.18 : 0.16),
          width: 0.75,
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.sm - 0.75),
        child: PosterArt(
          coverUrl: coverUrl,
          title: title,
          animeKey: animeKey,
          preview: preview,
          onPreview: onPreview,
        ),
      ),
    );
    final tag = preview?.tag;
    if (tag == null ||
        preview?.work != animeKey ||
        preview?.cover != coverUrl?.trim()) {
      return poster;
    }
    return Hero(
      tag: tag,
      flightShuttleBuilder: (_, _, _, _, _) => ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: Image(image: preview!.image, fit: BoxFit.cover),
      ),
      child: poster,
    );
  }

  Widget heroTitle(TextTheme theme, bool compact, {bool detail = false}) {
    final small = detail ? theme.titleLarge : theme.titleMedium;
    return Text(
      title,
      maxLines: detail ? 3 : 2,
      overflow: TextOverflow.ellipsis,
      style: (compact ? small : theme.headlineMedium)?.copyWith(
        color: Colors.white,
        fontWeight: FontWeight.w800,
      ),
    );
  }
}

class _HeroBannerSlide extends StatefulWidget {
  const _HeroBannerSlide({
    super.key,
    required this.subject,
    required this.onTap,
    this.hasControls = true,
  });

  final AnimeSubject subject;
  final ValueChanged<PosterPreview?> onTap;
  final bool hasControls;

  @override
  State<_HeroBannerSlide> createState() => _HeroBannerSlideState();
}

class _HeroBannerSlideState extends State<_HeroBannerSlide> {
  PosterPreview? _preview;
  AnimeSubject get subject => widget.subject;
  bool get hasControls => widget.hasControls;
  void _remember(PosterPreview value) => _preview = value;
  void onTap() {
    final shown = _preview;
    widget.onTap(
      shown != null &&
              shown.work == animeArtworkKey(subject) &&
              shown.cover == subject.coverUrl?.trim() &&
              shown.relay == PosterNetworkScope.catalogBaseOf(context)
          ? shown
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (AppLayout.isWindows(context)) {
      return LayoutBuilder(builder: _windowsSlide);
    }
    final theme = Theme.of(context).textTheme;
    Widget badge({bool rating = false}) {
      final text = Text(
        rating ? '★ ${subject.ratingScore!.toStringAsFixed(1)}' : '精选推荐',
        style: theme.labelSmall?.copyWith(
          color: rating ? AppColors.gold : Colors.white,
          fontWeight: rating ? FontWeight.w800 : FontWeight.w700,
          fontSize: 10.5,
          letterSpacing: rating ? 0 : null,
        ),
      );
      return DecoratedBox(
        decoration: BoxDecoration(
          color: rating
              ? Colors.black.withValues(alpha: 0.48)
              : Colors.white.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(AppRadius.xs),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
          child: rating
              ? text
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.auto_awesome_rounded,
                      size: 11,
                      color: Colors.white,
                    ),
                    const SizedBox(width: 4),
                    text,
                  ],
                ),
        ),
      );
    }

    final hasRating = shouldShowPosterRating(
      score: subject.ratingScore,
      ratingTotal: subject.ratingTotal,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 600;
        return Stack(
          fit: StackFit.expand,
          children: [
            subject.backdrop,
            const DecoratedBox(
              decoration: BoxDecoration(gradient: AppOverlays.heroLeading),
            ),
            const DecoratedBox(
              decoration: BoxDecoration(gradient: AppOverlays.posterBottom),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(
                compact ? 14 : 24,
                compact ? 14 : 22,
                compact ? 14 : 24,
                hasControls ? 38 : (compact ? 14 : 22),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  subject.heroPoster(compact, onPreview: _remember),
                  SizedBox(width: compact ? 14 : 24),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 5,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            badge(),
                            if (hasRating) badge(rating: true),
                          ],
                        ),
                        const SizedBox(height: 8),
                        subject.heroTitle(theme, compact),
                        const SizedBox(height: 5),
                        if (!compact &&
                            !_preferChineseMetadata(context) &&
                            subject.originalTitle.trim().isNotEmpty &&
                            subject.originalTitle != subject.title)
                          Text(
                            subject.originalTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: AppColors.theaterMuted),
                          ),
                        Text(
                          subject.heroMetadata,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.bodySmall?.copyWith(
                            color: AppColors.theaterMuted,
                          ),
                        ),
                        const SizedBox(height: 12),
                        AccentButton(
                          icon: Icons.play_arrow_rounded,
                          label: '查看详情',
                          onTap: onTap,
                          compact: compact,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _windowsSlide(BuildContext context, BoxConstraints constraints) {
    final theme = Theme.of(context);
    final display = _publicSubjectMetadata(context, subject);
    final width = constraints.maxWidth;
    final height = constraints.maxHeight;
    final extra = math.max(0.0, MediaQuery.textScalerOf(context).scale(1) - 1);
    final baseHeight = height - extra * 150;
    final inset = (width * 0.035).clamp(16.0, 40.0);
    final hasBanner = (display.bannerUrl ?? '').trim().isNotEmpty;
    final showPoster =
        hasBanner &&
        width >= 1100 &&
        baseHeight >= 236 &&
        (display.coverUrl ?? '').isNotEmpty;
    final posterHeight = math.min(228.0, baseHeight - 66);
    // Limit the image itself instead of cropping a full-window backdrop down
    // to a narrow strip. The leading scrim fades into the artwork at its edge.
    final artWidth = math.min(
      width,
      (width * 0.7).clamp(height * 1.78, height * 2.35),
    );
    final textWidth = (width * 0.48 - (showPoster ? 120 : 0)).clamp(
      255.0,
      590.0,
    );
    final original = display.originalTitle.trim();
    final showOriginal =
        !_preferChineseMetadata(context) &&
        original.isNotEmpty &&
        original != display.title;
    final summary = showOriginal
        ? original
        : display.summary.replaceAll(RegExp(r'\s+'), ' ').trim();
    final showSummary =
        baseHeight >= (showOriginal ? 204 : 230) &&
        width >= 480 &&
        summary.isNotEmpty &&
        summary != '暂无中文简介。' &&
        summary != '内容资料正在完善。';
    final showRating = shouldShowPosterRating(
      score: display.ratingScore,
      ratingTotal: display.ratingTotal,
    );
    final ink = Color.alphaBlend(
      theme.colorScheme.primary.withValues(alpha: 0.055),
      AppColors.theaterPanel,
    );
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        excludeFromSemantics: true,
        child: ColoredBox(
          color: ink,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Positioned(
                key: const ValueKey('windows-home-artwork'),
                right: 0,
                top: 0,
                bottom: 0,
                width: artWidth,
                child: hasBanner
                    ? PosterArt(
                        coverUrl: display.bannerUrl,
                        animeKey: animeArtworkKey(display),
                        fallbackCoverUrl: display.coverUrl,
                        allowHtmlFallback: false,
                        retainOnResize: true,
                        alignment: const Alignment(0, -0.35),
                      )
                    : ClipRect(child: display.backdrop),
              ),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      ink,
                      ink.withValues(alpha: 0.78),
                      ink.withValues(alpha: 0.02),
                    ],
                    stops: [
                      1 - artWidth / width,
                      math.max(0.52, 1 - artWidth / width * 0.74),
                      1 - artWidth / width * 0.08,
                    ],
                  ),
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(
                  inset,
                  12,
                  inset,
                  hasControls ? 42 : 12,
                ),
                child: Row(
                  children: [
                    if (showPoster) ...[
                      SizedBox(
                        width: posterHeight * WindowsPosterGrid.aspectRatio,
                        height: posterHeight,
                        child: display.heroPoster(false, onPreview: _remember),
                      ),
                      const SizedBox(width: 24),
                    ],
                    Flexible(
                      child: SizedBox(
                        width: textWidth,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Flexible(
                              child: Text(
                                display.title,
                                maxLines: baseHeight >= 230 ? 2 : 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.headlineSmall?.copyWith(
                                  fontSize: (width * 0.034).clamp(
                                    21.0,
                                    baseHeight < 194 ? 24.0 : 30.0,
                                  ),
                                  height: 1.2,
                                  fontWeight: FontWeight.w800,
                                  color: AppColors.theaterInk,
                                ),
                              ),
                            ),
                            SizedBox(height: baseHeight < 194 ? 6 : 8),
                            Row(
                              children: [
                                if (showRating) ...[
                                  Text(
                                    '★ ${display.ratingScore!.toStringAsFixed(1)}',
                                    style: theme.textTheme.labelLarge?.copyWith(
                                      color: AppColors.gold,
                                      fontWeight: FontWeight.w800,
                                      height: 1.2,
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                ],
                                Expanded(
                                  child: Text(
                                    display.heroMetadata,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      color: AppColors.theaterMuted,
                                      height: 1.2,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            if (showSummary) ...[
                              const SizedBox(height: 10),
                              Text(
                                summary,
                                maxLines: !showOriginal && baseHeight >= 264
                                    ? 2
                                    : 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: AppColors.theaterInk,
                                  fontSize: 13,
                                  height: 1.45,
                                ),
                              ),
                            ],
                            SizedBox(height: baseHeight < 194 ? 10 : 14),
                            AccentButton(
                              icon: Icons.arrow_forward_rounded,
                              label: '查看详情',
                              onTap: onTap,
                              compact: true,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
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
  });

  final String label;
  final List<String> values;
  final String selected;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (AppLayout.isWindows(context)) {
      return _WindowsFilterRow(
        title: label,
        values: values,
        selected: selected,
        onChanged: onChanged,
      );
    }
    final chips = <Widget>[
      for (final value in values)
        FilterChip(
          label: Text(value),
          selected: selected == value,
          onSelected: (_) => onChanged(value),
          showCheckmark: false,
          backgroundColor: scheme.surfaceContainerHigh,
          selectedColor: scheme.primary,
          side: BorderSide(
            color: selected == value ? scheme.primary : scheme.outlineVariant,
            width: selected == value ? 1.4 : 1,
          ),
          labelStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
            color: selected == value ? scheme.onPrimary : scheme.onSurface,
            fontWeight: selected == value ? FontWeight.w900 : FontWeight.w700,
          ),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
    ];
    final options = Wrap(spacing: 8, runSpacing: 8, children: chips);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final labelChip = Container(
            constraints: const BoxConstraints(minWidth: 48, minHeight: 32),
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: scheme.primary.withValues(
                alpha: context.isDarkMode ? 0.14 : 0.10,
              ),
              borderRadius: BorderRadius.circular(AppRadius.pill),
            ),
            child: Text(
              label,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: scheme.primary,
                fontWeight: FontWeight.w800,
              ),
            ),
          );
          if (constraints.maxWidth < 620) {
            return Row(
              children: [
                labelChip,
                const SizedBox(width: 10),
                Expanded(
                  child: SingleChildScrollView(
                    key: ValueKey('mobileFilter-$label'),
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var index = 0; index < chips.length; index++) ...[
                          chips[index],
                          if (index != chips.length - 1)
                            const SizedBox(width: 8),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              labelChip,
              const SizedBox(width: 12),
              Expanded(child: options),
            ],
          );
        },
      ),
    );
  }
}

class _DetailHero extends StatelessWidget {
  const _DetailHero({
    super.key,
    required this.subject,
    this.preview,
    required this.following,
    required this.collected,
    required this.loading,
    required this.onPlay,
    required this.resume,
    required this.nextRelease,
    required this.missingHistory,
    required this.onFollowing,
    required this.onCollect,
    required this.onDownload,
    required this.offline,
  });
  final bool offline;
  final PosterPreview? preview;
  final AnimeSubject subject;
  final bool following;
  final bool collected;
  final bool loading;
  final VoidCallback? onPlay;
  final AnimeEpisode? resume;
  final EpisodeRelease? nextRelease;
  final bool missingHistory;
  final VoidCallback onFollowing;
  final VoidCallback onCollect;
  final VoidCallback onDownload;

  Widget _scheduleHint(BuildContext context) {
    final release = nextRelease;
    if (loading || release == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          const Icon(
            Icons.schedule_rounded,
            size: 15,
            color: AppColors.theaterInk,
          ),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              release.episodeLabel,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: AppColors.theaterInk),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final display = _publicSubjectMetadata(context, subject);
    final contentType = subjectContentTypeOf(subject);
    final windows = AppLayout.isWindows(context);
    final String playLabel;
    if (loading) {
      playLabel = contentType == SubjectContentType.movie ? '正在加载…' : '正在加载选集…';
    } else if (resume case final episode?) {
      playLabel =
          contentType == SubjectContentType.movie && subject.totalEpisodes <= 1
          ? '继续播放'
          : (episode.seasonNumber ?? 0) > 0
          ? '继续第 ${episode.seasonNumber} 季 · 第 ${episode.displayNumber} 集'
          : '继续第 ${episode.displayNumber} 集';
    } else {
      playLabel = offline ? (onPlay == null ? '分集待确认' : '选择集数') : '立即播放';
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 640;
        Widget secondaryAction(
          IconData icon,
          String label,
          VoidCallback onTap, {
          bool active = false,
        }) {
          final color = active ? AppColors.rose : Colors.white;
          if (windows && constraints.maxWidth < 720) {
            return IconButton.outlined(
              tooltip: label,
              onPressed: onTap,
              icon: Icon(icon, size: 18),
              color: color,
              style: IconButton.styleFrom(
                backgroundColor: color.withValues(alpha: active ? 0.18 : 0.10),
                side: BorderSide(
                  color: color.withValues(alpha: active ? 0.55 : 0.24),
                ),
              ),
            );
          }
          final style = OutlinedButton.styleFrom(
            foregroundColor: active ? AppColors.rose : AppColors.theaterInk,
            backgroundColor: color.withValues(alpha: active ? 0.18 : 0.10),
            side: BorderSide(
              color: color.withValues(alpha: active ? 0.55 : 0.24),
            ),
            minimumSize: Size(0, compact ? 44 : 40),
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 4 : 14,
              vertical: compact ? 10 : 9,
            ),
          );
          return compact
              ? OutlinedButton(
                  onPressed: onTap,
                  style: style,
                  child: Text(label, textAlign: TextAlign.center),
                )
              : OutlinedButton.icon(
                  onPressed: onTap,
                  style: style,
                  icon: Icon(icon, size: 17),
                  label: Text(label),
                );
        }

        final follow = switch (contentType) {
          SubjectContentType.movie => '想看',
          SubjectContentType.series => '追剧',
          SubjectContentType.anime => '追番',
        };
        final secondary = <Widget>[
          secondaryAction(
            following ? Icons.check_rounded : Icons.add_rounded,
            following ? '已$follow' : follow,
            onFollowing,
            active: following,
          ),
          secondaryAction(
            collected ? Icons.favorite_rounded : Icons.favorite_border_rounded,
            collected ? '已收藏' : '收藏',
            onCollect,
            active: collected,
          ),
          secondaryAction(
            Icons.download_outlined,
            offline ? '本地下载' : '下载',
            onDownload,
          ),
        ];
        Widget glassBadge(String text, {bool gold = false}) {
          return DecoratedBox(
            decoration: BoxDecoration(
              color: gold
                  ? AppColors.gold.withValues(alpha: 0.18)
                  : Colors.white.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(AppRadius.pill),
              border: Border.all(
                color: gold
                    ? AppColors.gold.withValues(alpha: 0.55)
                    : Colors.white.withValues(alpha: 0.20),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Text(
                text,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: gold ? AppColors.gold : AppColors.theaterInk,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          );
        }

        if (windows) {
          return _windowsBanner(
            context,
            constraints,
            display,
            playLabel,
            secondary,
          );
        }
        final scheme = Theme.of(context).colorScheme;
        return SizedBox(
          key: const ValueKey('detailSummaryHeader'),
          child: Stack(
            children: [
              Positioned.fill(
                child: BackdropArt(
                  bannerUrl: subject.bannerUrl,
                  posterUrl: subject.coverUrl,
                  animeKey: animeArtworkKey(subject),
                  preview: preview,
                ),
              ),
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: compact
                        ? AppOverlays.heroCompact
                        : AppOverlays.heroDetailWide,
                  ),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 72,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        scheme.surfaceContainerLowest.withValues(alpha: 0),
                        scheme.surfaceContainerLowest,
                      ],
                    ),
                  ),
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(
                  compact ? 14 : 24,
                  compact ? 16 : 26,
                  compact ? 14 : 24,
                  compact ? 16 : 22,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        subject.heroPoster(
                          compact,
                          detail: true,
                          preview: preview,
                        ),
                        SizedBox(width: compact ? 14 : 26),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              subject.heroTitle(
                                Theme.of(context).textTheme,
                                compact,
                                detail: true,
                              ),
                              const SizedBox(height: 6),
                              Text(
                                subject.heroMetadata,
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(color: AppColors.theaterMuted),
                              ),
                              _scheduleHint(context),
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: [
                                  if (subject.ratingScore != null)
                                    glassBadge(
                                      '★ ${subject.ratingScore!.toStringAsFixed(1)}',
                                      gold: true,
                                    ),
                                  if (display.platform.isNotEmpty)
                                    glassBadge(display.platform),
                                  if (display.status.isNotEmpty)
                                    glassBadge(display.status),
                                  if (subjectPlaybackLabel(subject).isNotEmpty)
                                    glassBadge(subjectPlaybackLabel(subject)),
                                ],
                              ),
                              if (!compact) ...[
                                if (subject.ratingTotal case final total?
                                    when total > 0) ...[
                                  const SizedBox(height: 8),
                                  Text(
                                    '$total 人评分',
                                    style: Theme.of(context).textTheme.bodySmall
                                        ?.copyWith(
                                          color: AppColors.theaterMuted,
                                        ),
                                  ),
                                ],
                                const SizedBox(height: 20),
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 10,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    AccentButton(
                                      icon: Icons.play_arrow_rounded,
                                      label: playLabel,
                                      onTap: onPlay,
                                    ),
                                    ...secondary,
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (compact) ...[
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        onPressed: onPlay,
                        icon: const Icon(Icons.play_arrow_rounded),
                        label: Text(playLabel),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          for (var i = 0; i < secondary.length; i++) ...[
                            if (i > 0) const SizedBox(width: 8),
                            Expanded(child: secondary[i]),
                          ],
                        ],
                      ),
                    ],
                    if (!loading && (missingHistory || onPlay == null)) ...[
                      const SizedBox(height: 10),
                      Text(
                        missingHistory ? '上次观看的集数暂未找到，请手动选集' : '暂无可播放集数',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: AppColors.theaterMuted,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _DetailTabsHeaderDelegate extends SliverPersistentHeaderDelegate {
  const _DetailTabsHeaderDelegate({
    required this.compact,
    required this.labels,
  });

  final bool compact;
  final List<String> labels;

  /// Text-only row; no icon stack, no card chrome.
  double get _extent => compact ? 48.0 : 56.0;

  @override
  double get minExtent => _extent;

  @override
  double get maxExtent => _extent;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return ColoredBox(
      color: scheme.surfaceContainerLowest,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: AppLayout.isWindows(context)
              ? AppLayout.windowsGutter(context) - 10
              : compact
              ? 8
              : 16,
        ),
        child: Align(
          alignment: Alignment.bottomLeft,
          // Flat underline tabs only — no rounded dark card behind the labels.
          // That card read as a second bottom bar on phones.
          child: TabBar(
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            dividerColor: scheme.outlineVariant.withValues(alpha: 0.55),
            indicatorSize: TabBarIndicatorSize.label,
            indicatorWeight: 2.5,
            indicatorColor: scheme.primary,
            labelColor: scheme.primary,
            unselectedLabelColor: scheme.onSurfaceVariant,
            overlayColor: WidgetStatePropertyAll(
              scheme.primary.withValues(alpha: 0.08),
            ),
            labelStyle: Theme.of(
              context,
            ).textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w800),
            unselectedLabelStyle: Theme.of(
              context,
            ).textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
            labelPadding: EdgeInsets.symmetric(
              horizontal: AppLayout.isWindows(context)
                  ? 10
                  : compact
                  ? 14
                  : 18,
            ),
            tabs: [
              for (final label in labels)
                Tab(height: compact ? 44 : 52, text: label),
            ],
          ),
        ),
      ),
    );
  }

  @override
  bool shouldRebuild(covariant _DetailTabsHeaderDelegate oldDelegate) {
    return oldDelegate.compact != compact ||
        !listEquals(oldDelegate.labels, labels);
  }
}

class _DetailInfo extends StatelessWidget {
  const _DetailInfo({required this.bundle, required this.loading});

  final AnimeDetailBundle bundle;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final subject = _publicSubjectMetadata(context, bundle.subject);
    final summary = subject.summary.trim();
    final hasSummary = summary.isNotEmpty && !isMetadataPlaceholder(summary);
    final windows = AppLayout.isWindows(context);
    final description = hasSummary
        ? Text(
            summary,
            key: windows ? const ValueKey('windowsDetailSummary') : null,
            style: Theme.of(
              context,
            ).textTheme.bodyLarge?.copyWith(color: context.ink, height: 1.72),
          )
        : loading
        ? const Text('正在加载简介…')
        : const EmptyState(
            icon: Icons.article_outlined,
            title: '暂无简介',
            message: '这部作品还没有可用的中文简介。',
            compact: true,
          );
    if (windows) {
      final hasFacets =
          subject.categories.isNotEmpty || subject.tags.isNotEmpty;
      return LayoutBuilder(
        builder: (context, constraints) {
          final split = constraints.maxWidth >= 880 && hasFacets;
          final summaryWidth = math.min(
            split ? constraints.maxWidth * 0.60 : constraints.maxWidth,
            760.0,
          );
          return ListView(
            padding: const EdgeInsets.only(top: 4, bottom: 36),
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(width: summaryWidth, child: description),
                  if (split) ...[
                    const SizedBox(width: 36),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: _detailFacets(subject, topGap: false),
                      ),
                    ),
                  ],
                ],
              ),
              if (!split) ..._detailFacets(subject),
            ],
          );
        },
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(0, 4, 0, 120),
      children: [description, ..._detailFacets(subject)],
    );
  }
}

List<Widget> _detailFacets(AnimeSubject subject, {bool topGap = true}) => [
  if (subject.categories.isNotEmpty) ...[
    if (topGap) const SizedBox(height: 18),
    const _BlockTitle('分类'),
    Wrap(
      spacing: 10,
      runSpacing: 8,
      children: [
        for (final item in subject.categories)
          _Chip(label: item.name, selected: true),
      ],
    ),
  ],
  if (subject.tags.isNotEmpty) ...[
    if (topGap || subject.categories.isNotEmpty) const SizedBox(height: 18),
    const _BlockTitle('标签'),
    Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final tag in subject.tags.take(32))
          _Chip(label: tag.count > 0 ? '${tag.name}  ${tag.count}' : tag.name),
      ],
    ),
  ],
];

// Index keys identify layout slots. Gestures instead belong to the actual
// advertised episode, including whether a number is provisional or downloaded.
Key _episodeActionKey(
  AnimeEpisode? episode,
  AnimeDetailBundle bundle,
  bool local,
) => ValueKey((
  episode?.id,
  episode?.scopedKey(subjectKey: bundle.subject.identityKey),
  episode?.number,
  episode?.displayNumber,
  bundle is ProvisionalCatalogDetail,
  local,
));

class _EpisodeGrid extends StatefulWidget {
  const _EpisodeGrid({
    required this.bundle,
    required this.schedule,
    required this.selected,
    required this.onPlay,
    required this.onBatch,
    required this.local,
  });
  final List<AnimeEpisode> local;
  final VoidCallback? onBatch;

  final AnimeDetailBundle bundle;
  final EpisodeSchedule schedule;
  final AnimeEpisode? selected;
  final ValueChanged<AnimeEpisode> onPlay;

  @override
  State<_EpisodeGrid> createState() => _EpisodeGridState();
}

class _EpisodeGridState extends State<_EpisodeGrid>
    with AutomaticKeepAliveClientMixin<_EpisodeGrid> {
  int? _season;

  // A visit to another detail tab should not silently undo the season
  // filter. The parent tab controller is scoped to this work and account.
  @override
  bool get wantKeepAlive => _season != null;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final episodes = widget.local.isEmpty
        ? widget.bundle.episodes
        : [...widget.local, ...widget.bundle.episodes];
    final seasons = widget.bundle.episodes
        .map((e) => e.seasonNumber ?? 0)
        .toSet();
    final filter = seasons.length > 1 && seasons.contains(_season)
        ? _season
        : null;
    // Filtering is visual only. Preserve both the original rows and the
    // complete playlist, including the seam between two seasons.
    final rows = filter == null
        ? null
        : episodes.indexed
              .where((row) => (row.$2.seasonNumber ?? 0) == filter)
              .toList(growable: false);
    final windows = AppLayout.isWindows(context);
    final scale = MediaQuery.textScalerOf(context);
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = (constraints.maxWidth / (windows ? 210 : 166))
            .floor()
            .clamp(1, 6);
        return CustomScrollView(
          key: const ValueKey('detailEpisodeGrid'),
          slivers: [
            if (seasons.length > 1 || widget.onBatch != null)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      if (seasons.length > 1)
                        Expanded(
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                for (final value in [
                                  null,
                                  ...(seasons.toList()..sort()),
                                ])
                                  Padding(
                                    padding: const EdgeInsets.only(right: 8),
                                    child: ChoiceChip(
                                      label: Text(
                                        value == null
                                            ? '全部'
                                            : value == 0
                                            ? '其他'
                                            : '第 $value 季',
                                      ),
                                      selected: filter == value,
                                      showCheckmark: false,
                                      onSelected: (_) {
                                        setState(() => _season = value);
                                        updateKeepAlive();
                                      },
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      if (widget.onBatch != null)
                        TextButton.icon(
                          key: const ValueKey('detailBatchDownloadButton'),
                          onPressed: widget.onBatch,
                          icon: const Icon(Icons.download_outlined),
                          label: const Text('批量缓存'),
                        ),
                    ],
                  ),
                ),
              ),
            SliverPadding(
              padding: const EdgeInsets.only(bottom: 120),
              sliver: SliverGrid.builder(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  mainAxisSpacing: 10,
                  crossAxisSpacing: 10,
                  mainAxisExtent: math.max(
                    58,
                    16 +
                        scale.scale(14) *
                            (widget.schedule.next == null ? 3 : 4.5),
                  ),
                ),
                itemCount: rows?.length ?? episodes.length,
                itemBuilder: (context, position) {
                  final (index, episode) =
                      rows?[position] ?? (position, episodes[position]);
                  final release = widget.schedule[episode];
                  final active = identical(episode, widget.selected);
                  final local = index < widget.local.length;
                  final onPlay = widget.onPlay;
                  final temporary =
                      !local && widget.bundle is CatalogOfflineDetail;
                  final season = episode.seasonNumber;
                  final number = episode.displayNumber;
                  final title = local ? '已下载' : episode.title.trim();
                  final caption = [
                    if (season != null && season > 0) '第$season季',
                    '第$number集',
                  ].join(' · ');
                  return Tooltip(
                    key: ValueKey(
                      windows ? 'windowsEpisode-$index' : 'episode-$index',
                    ),
                    message: [
                      caption,
                      if (temporary) '联网确认分集',
                      if (title.isNotEmpty) title,
                      if (release != null) release.label,
                    ].join('  '),
                    child: Semantics(
                      selected: active,
                      button: true,
                      child: InkWell(
                        key: _episodeActionKey(episode, widget.bundle, local),
                        borderRadius: BorderRadius.circular(AppRadius.md),
                        onTap: () => onPlay(episode),
                        child: AppPanel(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 4,
                          ),
                          color: active
                              ? scheme.primaryContainer
                              : scheme.surfaceContainer,
                          borderColor: active
                              ? scheme.primary
                              : scheme.outlineVariant,
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        caption,
                                        style: Theme.of(context)
                                            .textTheme
                                            .titleSmall
                                            ?.copyWith(
                                              color: active
                                                  ? scheme.primary
                                                  : scheme.onSurface,
                                              fontWeight: FontWeight.w800,
                                            ),
                                      ),
                                    ),
                                    if (title.isNotEmpty &&
                                        title != '第$number集')
                                      Text(
                                        title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall
                                            ?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                            ),
                                      ),
                                    if (release != null)
                                      FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: Text(
                                          release.label,
                                          style: Theme.of(context)
                                              .textTheme
                                              .bodySmall
                                              ?.copyWith(
                                                color: scheme.onSurfaceVariant,
                                              ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: active ? scheme.primary : null,
                                ),
                                child: Icon(
                                  temporary
                                      ? Icons.refresh_rounded
                                      : Icons.play_arrow_rounded,
                                  color: active
                                      ? scheme.onPrimary
                                      : scheme.onSurfaceVariant,
                                  size: 20,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

class _DetailGrid<T> extends StatelessWidget {
  const _DetailGrid({
    required this.items,
    required this.tile,
    this.delegate = _peopleDelegate,
  });

  final List<T> items;
  final Widget Function(BuildContext, T) tile;
  final SliverGridDelegate Function(BuildContext) delegate;

  @override
  Widget build(BuildContext context) {
    return GridView.builder(
      padding: AppLayout.isWindows(context)
          ? const EdgeInsets.only(bottom: 36)
          : const EdgeInsets.fromLTRB(0, 0, 8, 120),
      gridDelegate: delegate(context),
      itemCount: items.length,
      itemBuilder: (context, index) => tile(context, items[index]),
    );
  }
}

class _PersonTile extends StatelessWidget {
  const _PersonTile({
    required this.imageUrl,
    required this.name,
    required this.role,
    required this.line,
  });

  final String? imageUrl;
  final String name;
  final String role;
  final String line;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: AppPanel(
            padding: EdgeInsets.zero,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: PosterArt(coverUrl: imageUrl, title: name),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(
            context,
          ).textTheme.titleMedium?.copyWith(color: context.ink),
        ),
        Text(
          role,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall,
        ),
        Text(
          line,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(color: context.inkMuted),
        ),
      ],
    );
  }
}

class _BlockTitle extends StatelessWidget {
  const _BlockTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Text(
        text,
        style: Theme.of(context).textTheme.titleMedium?.copyWith(
          color: context.ink,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _Chip extends StatelessWidget {
  const _Chip({required this.label, this.selected = false});

  final String label;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: selected
            ? Theme.of(context).colorScheme.primaryContainer
            : Theme.of(context).colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelLarge?.copyWith(
            color: selected
                ? Theme.of(context).colorScheme.onPrimaryContainer
                : Theme.of(context).colorScheme.onSurface,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    );
  }
}

void _showToast(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

final _nonWord = RegExp(r'[^\p{L}\p{N}]', unicode: true);

Iterable<AnimeSubject> _distinctWorks(Iterable<AnimeSubject> subjects) sync* {
  final seen = <String>{};
  for (final subject in subjects) {
    final kind = subjectContentTypeOf(subject).name;
    final normalized =
        (subject.originalTitle.trim().isNotEmpty
                ? subject.originalTitle
                : subject.title)
            .toLowerCase()
            .replaceAll(_nonWord, '');
    final key = '$kind:${subject.year}:$normalized';
    if (seen.add(key)) yield subject;
  }
}

String _recommendationCardKey(AnimeSubject subject) =>
    '${subject.source}:${subject.id}';

class _WeekCalendarStrip extends StatefulWidget {
  const _WeekCalendarStrip({
    required this.schedule,
    required this.selectedIndex,
    required this.onSelected,
  });
  final Map<int, List<AnimeSubject>> schedule;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  @override
  State<_WeekCalendarStrip> createState() => _WeekCalendarStripState();
}

class _WeekCalendarStripState extends State<_WeekCalendarStrip> {
  final _scroll = ScrollController();

  (int, double, double)? _selection;
  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _revealSelectedDay(double width, double gap, double viewport) {
    final next = (widget.selectedIndex, width, viewport);
    if (next == _selection) return;
    _selection = next;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _selection != next || !_scroll.hasClients) return;
      final start = widget.selectedIndex * (width + gap);
      final end = start + width;
      final view = _scroll.position.viewportDimension;
      if (start < _scroll.offset) {
        _moveTo(start);
      } else if (end > _scroll.offset + view) {
        _moveTo(end - view);
      }
    });
  }

  void _moveTo(double offset) {
    if (!_scroll.hasClients) return;
    _scroll.animateTo(
      offset.clamp(0.0, _scroll.position.maxScrollExtent),
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final textScale = MediaQuery.textScalerOf(context).scale(1);
      final windows = AppLayout.isWindows(context);
      final platform = Theme.of(context).platform;
      final mobile =
          platform == TargetPlatform.android || platform == TargetPlatform.iOS;
      final days = SchedulePage._weekdays.length;
      final gap = (windows || mobile) && constraints.maxWidth < 600 ? 4.0 : 8.0;
      final slot = (constraints.maxWidth - gap * (days - 1)) / days;
      // Fit the week on phones. Allow swiping if larger text or a small
      // screen would make individual days too small to tap.
      final pillWidth = windows
          ? slot
          : mobile
          ? math.max(slot, 44.0 * math.max(1.0, textScale))
          : (94.0 * textScale).clamp(90.0, 148.0);
      if (!windows) _revealSelectedDay(pillWidth, gap, constraints.maxWidth);
      final showArrows =
          !windows &&
          !mobile &&
          constraints.maxWidth < pillWidth * days + gap * (days - 1);
      final stacked = (windows || mobile) && pillWidth < 90 * textScale;
      final todayWeekday = DateTime.now().weekday % 7;
      return SizedBox(
        height: stacked
            ? (52 * textScale).clamp(50.0, 82.0)
            : (42 * textScale).clamp(42.0, 56.0),
        child: Row(
          children: [
            Expanded(
              child: Listener(
                onPointerSignal: (event) {
                  if (event is PointerScrollEvent &&
                      _scroll.hasClients &&
                      _scroll.position.maxScrollExtent > 0) {
                    GestureBinding.instance.pointerSignalResolver.register(
                      event,
                      (resolved) {
                        final delta = event.scrollDelta.dx != 0
                            ? event.scrollDelta.dx
                            : event.scrollDelta.dy;
                        _scroll.jumpTo(
                          (_scroll.offset + delta).clamp(
                            0.0,
                            _scroll.position.maxScrollExtent,
                          ),
                        );
                      },
                    );
                  }
                },
                child: ScrollConfiguration(
                  behavior: ScrollConfiguration.of(context).copyWith(
                    dragDevices: {
                      PointerDeviceKind.mouse,
                      PointerDeviceKind.touch,
                      PointerDeviceKind.trackpad,
                      PointerDeviceKind.stylus,
                    },
                  ),
                  child: ListView.separated(
                    controller: _scroll,
                    scrollDirection: Axis.horizontal,
                    itemCount: days,
                    separatorBuilder: (context, index) => SizedBox(width: gap),
                    itemBuilder: (context, index) {
                      final day = SchedulePage._weekdays[index];
                      return Semantics(
                        key: ValueKey('schedule-day-$index'),
                        button: true,
                        selected: index == widget.selectedIndex,
                        child: SizedBox(
                          width: pillWidth,
                          child: InkWell(
                            onTap: () => widget.onSelected(index),
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            child: _DayCard(
                              label: day.$2,
                              stacked: stacked,
                              subjects: widget.schedule[day.$1] ?? const [],
                              active: index == widget.selectedIndex,
                              isToday: day.$1 == todayWeekday,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
            if (showArrows) ...[
              const SizedBox(width: 4),
              for (final forward in [false, true])
                IconButton(
                  tooltip: forward ? '后面的日期' : '前面的日期',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(
                    width: 30,
                    height: 36,
                  ),
                  onPressed: () =>
                      _moveTo(_scroll.offset + pillWidth * (forward ? 2 : -2)),
                  icon: Icon(
                    forward
                        ? Icons.chevron_right_rounded
                        : Icons.chevron_left_rounded,
                    size: 20,
                  ),
                ),
            ],
          ],
        ),
      );
    },
  );
}

class _DayCard extends StatelessWidget {
  const _DayCard({
    required this.label,
    required this.subjects,
    required this.active,
    required this.stacked,
    this.isToday = false,
  });

  final String label;
  final List<AnimeSubject> subjects;
  final bool active;
  final bool isToday;
  final bool stacked;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = active ? scheme.primary : scheme.surfaceContainer;
    final fg = active ? scheme.onPrimary : scheme.onSurface;
    final muted = active
        ? scheme.onPrimary.withValues(alpha: 0.78)
        : scheme.onSurfaceVariant;
    final weekday = Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.clip,
      style: Theme.of(context).textTheme.labelLarge?.copyWith(
        color: fg,
        fontWeight: active ? FontWeight.w700 : FontWeight.w600,
      ),
    );
    final count = Text(
      '${subjects.length}',
      style: Theme.of(
        context,
      ).textTheme.labelSmall?.copyWith(color: muted, fontSize: 10.5),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(
          color: active
              ? scheme.primary
              : (isToday
                    ? scheme.primary.withValues(alpha: 0.5)
                    : scheme.outlineVariant.withValues(alpha: 0.65)),
          width: isToday && !active ? 1.1 : 0.75,
        ),
      ),
      child: Center(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: stacked ? 3 : 10),
          child: stacked
              ? FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [weekday, const SizedBox(height: 2), count],
                  ),
                )
              : Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (isToday) ...[
                      Container(
                        width: 5,
                        height: 5,
                        decoration: BoxDecoration(
                          color: active ? scheme.onPrimary : scheme.primary,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 5),
                    ],
                    weekday,
                    if (subjects.isNotEmpty) ...[
                      const SizedBox(width: 4),
                      count,
                    ],
                  ],
                ),
        ),
      ),
    );
  }
}

class _ScheduleRightRail extends ConsumerWidget {
  const _ScheduleRightRail({required this.state});

  final AnimeState state;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tracker = ref.watch(followingUpdateTrackerProvider);
    return ListView(
      padding: const EdgeInsets.fromLTRB(0, 6, 20, 24),
      children: [
        AppPanel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionTitle(title: '我的追番'),
              const SizedBox(height: 12),
              if (state.following.isEmpty)
                Text(
                  '还没有追番，打开详情页可加入追番列表。',
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(color: context.inkMuted),
                )
              else
                for (final item in state.following.take(5))
                  CompactSubjectRow(
                    subject: _publicSubjectMetadata(context, item.subject),
                    trailing:
                        tracker.statusFor(item, state.history).shortBadge ??
                        (item.episode == null
                            ? null
                            : '看到第${item.episode!.displayNumber}集'),
                  ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        AppPanel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionTitle(title: '追番状态统计'),
              const SizedBox(height: 16),
              Row(
                children: [
                  _StatBlock(label: '已追', value: '${state.following.length}'),
                  const SizedBox(width: 10),
                  _StatBlock(label: '想看', value: '${state.favorites.length}'),
                  const SizedBox(width: 10),
                  _StatBlock(label: '历史', value: '${state.history.length}'),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _StatBlock extends StatelessWidget {
  const _StatBlock({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: AppColors.panelHigh,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: AppColors.border),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 14),
          child: Column(
            children: [
              Text(
                value,
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  color: context.ink,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                label,
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: context.inkMuted),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

SliverGridDelegate _gridDelegate(BuildContext context) {
  if (AppLayout.isWindows(context)) return WindowsPosterGrid(context);
  final width = MediaQuery.sizeOf(context).width;
  if (width < AppBreakpoints.mobile) {
    // Bilibili / Kazumi high-density mobile grid: 3 crisp columns on standard
    // phones, dropping to 2 columns only on ultra-narrow viewports (< 330px).
    return SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: width < 330 ? 2 : 3,
      mainAxisSpacing: 12,
      crossAxisSpacing: 8,
      childAspectRatio: 0.56,
    );
  }
  return const SliverGridDelegateWithMaxCrossAxisExtent(
    maxCrossAxisExtent: 178,
    mainAxisSpacing: 14,
    crossAxisSpacing: 12,
    childAspectRatio: 0.58,
  );
}

SliverGridDelegate _peopleDelegate(BuildContext context) {
  if (AppLayout.isWindows(context)) {
    return const SliverGridDelegateWithMaxCrossAxisExtent(
      maxCrossAxisExtent: 208,
      mainAxisSpacing: 14,
      crossAxisSpacing: 12,
      childAspectRatio: 0.72,
    );
  }
  final width = MediaQuery.sizeOf(context).width;
  return SliverGridDelegateWithFixedCrossAxisCount(
    crossAxisCount: (width / 180).floor().clamp(2, 7),
    mainAxisSpacing: 14,
    crossAxisSpacing: 12,
    childAspectRatio: 0.72,
  );
}
