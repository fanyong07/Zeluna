import 'dart:async';
import 'dart:io';

import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:anime/src/rules/rule_security.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory hiveRoot;
  late Box<dynamic> settings;

  setUp(() async {
    RulePlaybackSourceRepository.clearRuntimeCaches();
    hiveRoot = await Directory.systemTemp.createTemp('zeluna-rule-health-');
    Hive.init(hiveRoot.path);
    settings = await Hive.openBox<dynamic>('anime.settings.v2');
  });

  tearDown(() async {
    await settings.close();
    await Hive.close();
    await hiveRoot.delete(recursive: true);
    RulePlaybackSourceRepository.clearRuntimeCaches();
  });

  test(
    'persists failures, cools dead rules, bypasses on force refresh, and resets on success',
    () async {
      final dead = _rule('dead');
      final healthy = _rule('healthy');
      final resolver = _HealthResolver(
        deadRuleId: dead.id,
        successfulRuleIds: {healthy.id},
      );
      final state = _state([dead, healthy]);
      final first = _repository(state, resolver, settings);

      // Use the bounded full pass for the fixture so the healthy sibling cannot
      // cancel the failed rule before its completed response is recorded.
      for (final number in [1, 2, 3, 4]) {
        await first.linesForEpisodeMode(
          _subject,
          _episode(number),
          expandAll: true,
        );
      }
      await settings.flush();
      final persisted = settings.get('playback.ruleHealth');
      expect(persisted, isA<Map>());
      expect(
        (persisted as Map).values.any(
          (value) => value is Map && value['consecutiveFailures'] == 4,
        ),
        isTrue,
      );

      // Simulate a restart. The in-memory health cache is cleared while the
      // same Hive settings box is reloaded by the new repository instance.
      RulePlaybackSourceRepository.clearRuntimeCaches();
      final restoredResolver = _HealthResolver(
        deadRuleId: dead.id,
        successfulRuleIds: {healthy.id},
      );
      final restored = _repository(state, restoredResolver, settings);
      await restored.linesForEpisode(_subject, _episode(3));
      expect(restoredResolver.calls, contains(healthy.id));
      expect(restoredResolver.calls, isNot(contains(dead.id)));

      restoredResolver.calls.clear();
      final coolingPreferred = await restored.verifiedLinesForProvider(
        _subject,
        _episode(33),
        providerId: dead.id,
      );
      expect(coolingPreferred, isEmpty);
      expect(restoredResolver.calls, isEmpty);
      await restored.verifiedFallbackLinesExcludingProvider(
        _subject,
        _episode(34),
        excludedProviderId: dead.id,
      );
      expect(restoredResolver.calls, contains(healthy.id));

      // Explicit provider refresh is allowed to probe a cooling rule again.
      await restored.verifiedLinesForProvider(
        _subject,
        _episode(4),
        providerId: dead.id,
        forceRefresh: true,
      );
      expect(restoredResolver.calls, contains(dead.id));

      // A persisted failure older than the 12-hour boundary is probeable
      // again without an explicit force refresh.
      final aged = <String, Map<dynamic, dynamic>>{};
      final oldFailure = DateTime.now()
          .subtract(const Duration(hours: 12, minutes: 1))
          .millisecondsSinceEpoch;
      for (final entry
          in (settings.get('playback.ruleHealth') as Map).entries) {
        aged[entry.key.toString()] = Map<dynamic, dynamic>.from(
          entry.value as Map,
        )..['lastFailureAtMs'] = oldFailure;
      }
      await settings.put('playback.ruleHealth', aged);
      await settings.flush();
      RulePlaybackSourceRepository.clearRuntimeCaches();
      final expiredResolver = _HealthResolver(
        deadRuleId: dead.id,
        successfulRuleIds: {healthy.id},
      );
      final expired = _repository(state, expiredResolver, settings);
      await expired.verifiedLinesForProvider(
        _subject,
        _episode(6),
        providerId: dead.id,
      );
      expect(expiredResolver.calls, contains(dead.id));

      // Once the dead source succeeds, its failure counter is reset and the
      // durable record contains a fresh success timestamp with zero failures.
      restoredResolver.successfulRuleIds.add(dead.id);
      await restored.verifiedLinesForProvider(
        _subject,
        _episode(5),
        providerId: dead.id,
        forceRefresh: true,
      );
      await settings.flush();
      final afterSuccess = settings.get('playback.ruleHealth') as Map;
      expect(
        afterSuccess.values.any(
          (value) =>
              value is Map &&
              value['consecutiveFailures'] == 0 &&
              value['lastSuccessAtMs'] is num,
        ),
        isTrue,
      );
    },
  );

  test('2, 3 and 4 failure cooldowns expire at their boundaries', () async {
    final ages = <int, Duration>{
      2: const Duration(minutes: 30, seconds: 1),
      3: const Duration(hours: 3, minutes: 1),
      4: const Duration(hours: 12, minutes: 1),
    };
    for (final entry in ages.entries) {
      final rule = _rule('cool-${entry.key}');
      final state = _state([rule]);
      final failing = _HealthResolver(
        deadRuleId: rule.id,
        successfulRuleIds: const {},
      );
      final source = _repository(state, failing, settings);
      for (var number = 1; number <= entry.key; number++) {
        await source.linesForEpisodeMode(
          _subject,
          _episode(20 + entry.key * 10 + number),
          expandAll: true,
        );
      }
      final stored = <String, Map<dynamic, dynamic>>{};
      final oldFailure = DateTime.now()
          .subtract(entry.value)
          .millisecondsSinceEpoch;
      for (final item in (settings.get('playback.ruleHealth') as Map).entries) {
        final copy = Map<dynamic, dynamic>.from(item.value as Map);
        if (copy['consecutiveFailures'] == entry.key) {
          copy['lastFailureAtMs'] = oldFailure;
        }
        stored[item.key.toString()] = copy;
      }
      await settings.put('playback.ruleHealth', stored);
      await settings.flush();
      RulePlaybackSourceRepository.clearRuntimeCaches();
      final recovered = _HealthResolver(
        deadRuleId: rule.id,
        successfulRuleIds: {rule.id},
      );
      final restored = _repository(state, recovered, settings);
      await restored.verifiedLinesForProvider(
        _subject,
        _episode(90 + entry.key),
        providerId: rule.id,
      );
      expect(recovered.calls, contains(rule.id));
    }
  });

  test('all rules cooling still permits a bounded fallback probe', () async {
    final rule = _rule('all-cooling');
    final state = _state([rule]);
    final resolver = _HealthResolver(
      deadRuleId: rule.id,
      successfulRuleIds: const {},
    );
    final source = _repository(state, resolver, settings);
    for (var number = 1; number <= 4; number++) {
      await source.linesForEpisodeMode(
        _subject,
        _episode(300 + number),
        expandAll: true,
      );
    }
    resolver.calls.clear();
    await source.linesForEpisode(_subject, _episode(305));
    expect(resolver.calls, contains(rule.id));
  });

  test('resolver timeouts do not increment circuit-breaker failures', () async {
    final rule = _rule('timeout');
    final state = _state([rule]);
    final resolver = _TimeoutResolver();
    final source = _repository(state, resolver, settings);
    await source.linesForEpisodeMode(_subject, _episode(400), expandAll: true);
    await settings.flush();
    final persisted = settings.get('playback.ruleHealth');
    final hasFailure =
        persisted is Map &&
        persisted.values.any(
          (value) => value is Map && (value['consecutiveFailures'] ?? 0) > 0,
        );
    expect(hasFailure, isFalse);
  });

  test(
    'malformed and future persisted health entries are ignored safely',
    () async {
      await settings.put('playback.ruleHealth', {
        'bad': 'not-a-map',
        'future': {
          'consecutiveFailures': 999999,
          'lastFailureAtMs': DateTime.now()
              .add(const Duration(days: 30))
              .millisecondsSinceEpoch,
          'emaLatencyMs': -50,
        },
      });
      await settings.flush();
      final rule = _rule('malformed');
      final resolver = _HealthResolver(
        deadRuleId: rule.id,
        successfulRuleIds: {rule.id},
      );
      final source = _repository(_state([rule]), resolver, settings);
      await source.verifiedLinesForProvider(
        _subject,
        _episode(500),
        providerId: rule.id,
      );
      expect(resolver.calls, contains(rule.id));
    },
  );
}

final _subject = AnimeSubject(
  id: 1,
  title: 'Health fixture',
  originalTitle: 'Health fixture',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2026',
  platform: 'TV',
  language: '',
  region: '',
  status: '',
  categories: const [],
  tags: const [],
  totalEpisodes: 5,
);

AnimeEpisode _episode(int number) => AnimeEpisode(
  id: 100 + number,
  subjectId: _subject.id,
  number: number,
  title: 'Episode $number',
  airdate: null,
  duration: '24:00',
  description: '',
);

RulePlugin _rule(String id) => RulePlugin(
  id: 'fixture:$id',
  name: id,
  version: '1.0.0',
  source: RuleSourceKind.custom,
  contentType: RuleContentType.anime,
  engine: 'tvbox-json-api',
  updatedAt: DateTime(2026, 12, 19),
  qualityScore: 80,
  tags: const [],
  baseUrl: 'https://$id.example/api',
  searchUrl: 'https://$id.example/api/search',
  searchable: true,
  quickSearch: true,
  filterable: false,
  permissionManifest: RulePermissionManifest.official(
    id: 'fixture:$id',
    name: id,
    version: '1.0.0',
    engine: 'tvbox-json-api',
    contentTypes: const ['anime'],
    pageDomains: ['$id.example'],
    mediaDomains: ['$id.example'],
  ),
);

RulePluginState _state(List<RulePlugin> rules) => RulePluginState(
  installedIds: rules.map((rule) => rule.id).toSet(),
  enabledIds: rules.map((rule) => rule.id).toSet(),
  customRules: rules,
);

RulePlaybackSourceRepository _repository(
  RulePluginState state,
  RulePlaybackResolver resolver,
  Box<dynamic> settings,
) => RulePlaybackSourceRepository(
  repository: RulePluginRepository(extraRules: state.customRules),
  ruleState: state,
  resolver: resolver,
  settings: settings,
  cacheNamespace: 'health-fixture',
  quickLookupBudget: const Duration(milliseconds: 250),
);

final class _HealthResolver extends RulePlaybackResolver {
  _HealthResolver({required this.deadRuleId, required this.successfulRuleIds});

  final String deadRuleId;
  final Set<String> successfulRuleIds;
  final List<String> calls = <String>[];

  @override
  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    calls.add(rule.id);
    final available =
        successfulRuleIds.contains(rule.id) &&
        (rule.id != deadRuleId || successfulRuleIds.contains(deadRuleId));
    return [
      PlaybackLine(
        id: '${rule.id}:${episode.id}',
        episodeId: episode.id,
        providerId: rule.id,
        providerName: rule.name,
        title: subject.title,
        quality: available ? '1080P' : 'unknown',
        format: available ? 'HLS' : 'unknown',
        url: available ? 'https://${rule.id}.example/${episode.id}.m3u8' : null,
        available: available,
        serverVerified: available,
      ),
    ];
  }
}

final class _TimeoutResolver extends RulePlaybackResolver {
  @override
  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    throw TimeoutException('fixture timeout');
  }
}
