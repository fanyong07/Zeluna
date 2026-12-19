import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:integration_test/integration_test.dart';

import 'support/live_switch_account.dart';

final zero = Stopwatch()..start();
void report(Map<String, Object?> e) => debugPrintSynchronously(
  'LIVE_RULE ${jsonEncode({'ms': zero.elapsedMilliseconds, ...e})}',
);

String classify(Iterable<PlaybackLine> list) {
  final notes = list
      .map(
        (l) => [l.message, l.sourceErrorCategory, l.diagnosticStatus].join(' '),
      )
      .join(' ')
      .toLowerCase();
  for (final code in [
    'http_401',
    'http_403',
    'http_404',
    'http_429',
    'http_5',
  ]) {
    if (notes.contains(code) || notes.contains(code.replaceAll('_', ' '))) {
      return code;
    }
  }
  for (final entry in {
    'timeout': '超时|timeout',
    'no_match': '匹配|搜索',
    'no_episode': '当前集|集数',
    'no_link': '播放线路|直链',
    'network': 'dns|网络|连接',
    'verification': '验证|人机',
    'hls': '清单|分片',
    'rejected': '拒绝|forbidden',
  }.entries) {
    if (RegExp(entry.value).hasMatch(notes)) return entry.key;
  }
  return list.isEmpty ? 'no_result' : 'unavailable';
}

// Only Windows with an explicit public catalog selection. No credentials or
// profile state are needed. Run for inventory health, never as a substitute
// for the native decoded playback and continuity suites.
const selection = String.fromEnvironment('ZELUNA_AUDIT_CASES');
const groups = String.fromEnvironment('ZELUNA_AUDIT_GROUPS');
final links = <String>{}, hosts = <String>{};
int total = 0, working = 0, failures = 0;

Future<void> examine(
  int batch,
  int group,
  String query,
  String id,
  int nr,
  RuleContentType kind,
) async {
  final dir = await Directory.systemTemp.createTemp('zeluna-rule-audit-');
  Hive.init(dir.path);
  final account = LiveSwitchAccount(
    query: query,
    catalogId: id,
    source: '$group',
  );
  final container = ProviderContainer(
    overrides: [animeControllerProvider.overrideWith(() => account)],
  );
  try {
    await container
        .read(animeControllerProvider.future)
        .timeout(const Duration(seconds: 48));
    final resolver = container.read(rulePlaybackResolverProvider);
    final catalog = account.detailBundle;
    final ep = catalog.episodes.singleWhere((it) => it.number == nr);
    final repo = account.rules;
    final active = repo.playbackRulesFor(account.ruleState, kind);
    report({
      'group': group,
      'batch': batch,
      'kind': kind.name,
      'ep': nr,
      'supplied': account.supplied,
      'enabled': account.ruleState.enabledIds.length,
      'eligible': active.length,
      'all': repo.allRules.length,
    });
    final work = <Future<void> Function()>[];
    for (final (i, r) in repo.allRules.indexed) {
      if (!r.supportsContentType(kind)) continue;
      if (!active.any((rule) => rule.id == r.id) ||
          !r.managedInternal ||
          r.requiresPrivateAuth ||
          r.requiresManualVerification ||
          !{
            'tvbox-json-api',
            'native',
            'xbpq',
            'animeko-web-selector',
            'sorani-api',
            'aikanbot-api',
            'xgcartoon-api',
          }.contains(r.engine.toLowerCase())) {
        report({
          'group': group,
          'batch': batch,
          'index': i,
          'kind': kind.name,
          'result': 'ineligible',
        });
        continue;
      }
      work.add(() async {
        total++;
        final stop = RulePlaybackCancellationToken();
        final clock = Stopwatch()..start();
        final fields = <String, Object?>{
          'group': group,
          'batch': batch,
          'index': i,
          'kind': kind.name,
          'ep': nr,
        };
        try {
          final lines = await resolver
              .resolveRule(
                rule: r,
                subject: catalog.subject,
                episode: ep,
                cancellationToken: stop,
                verifyPlayable: true,
              )
              .timeout(const Duration(seconds: 22));
          final concrete = lines
              .where(
                (l) =>
                    l.episodeId == ep.id &&
                    l.available &&
                    (l.url?.isNotEmpty ?? false) &&
                    l.clientResolver == null,
              )
              .toList();
          final ok = <PlaybackLine>[];
          for (final l in concrete.take(3)) {
            final checked = l.clientVerified
                ? l
                : await resolver
                      .verifyPlaybackLine(
                        line: l,
                        enrichMetadata: false,
                        cancellationToken: stop,
                      )
                      .timeout(const Duration(seconds: 10));
            if (checked.clientVerified &&
                playbackLineCanStartImmediately(checked) &&
                checked.episodeId == ep.id &&
                {
                  'http',
                  'https',
                }.contains(Uri.tryParse(checked.url ?? '')?.scheme)) {
              ok.add(checked);
              links.add(checked.url!);
              hosts.add(Uri.parse(checked.url!).host);
            }
          }
          if (ok.isNotEmpty) working++;
          fields.addAll({
            'ms_spent': clock.elapsedMilliseconds,
            'lines': lines.length,
            'concrete': concrete.length,
            'verified': ok.length,
            'result': ok.isNotEmpty
                ? 'verified'
                : concrete.isNotEmpty
                ? 'bad_media'
                : classify(lines),
            'mp4': ok.where((l) => l.format.toLowerCase() == 'mp4').length,
            'hls': ok
                .where((l) => ['hls', 'm3u8'].contains(l.format.toLowerCase()))
                .length,
          });
        } on TimeoutException {
          fields['result'] = 'deadline';
        } catch (e) {
          fields['result'] = 'failed';
          fields['error_type'] = e.runtimeType.toString().replaceAll(
            RegExp('[^a-zA-Z]'),
            '',
          );
        } finally {
          stop.cancel();
          report(fields);
        }
      });
    }
    int index = 0;
    Future<void> run() async {
      while (index < work.length) {
        final call = work[index++];
        await call();
        await Future<void>.delayed(const Duration(milliseconds: 650));
      }
    }

    await Future.wait([run(), run()]);
  } catch (e) {
    failures++;
    report({
      'group': group,
      'batch': batch,
      'kind': kind.name,
      'setup_error': e.runtimeType.toString().replaceAll(
        RegExp('[^a-zA-Z]'),
        '',
      ),
    });
  } finally {
    container.dispose();
    await Hive.close();
    if (await dir.exists()) await dir.delete(recursive: true);
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const enabled = bool.fromEnvironment('ZELUNA_PUBLIC_RULE_QA');
  if (enabled) {
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  }
  testWidgets(
    'managed public rule inventory on Windows',
    (tester) async {
      if (HttpOverrides.current != null) {
        throw StateError('Unexpected network override');
      }
      if (!RegExp(r'^[1-5]+$').hasMatch(groups) || selection.isEmpty) {
        throw ArgumentError(
          'Choose managed groups and public title/id/episode cases',
        );
      }
      final original = debugPrint;
      debugPrint = (msg, {wrapWidth}) {};
      try {
        for (final (index, entry) in selection.split(';').indexed) {
          final fields = entry.split('/');
          if (fields.length != 3 ||
              !RegExp(
                r'^(?:bangumi|tmdb:(?:tv|movie)):\d+$',
              ).hasMatch(fields[1])) {
            throw ArgumentError('Expected a public catalog selection');
          }
          final kind = fields[1].startsWith('bangumi:')
              ? RuleContentType.anime
              : fields[1].startsWith('tmdb:movie:')
              ? RuleContentType.movie
              : RuleContentType.series;
          for (final group in groups.split('').map(int.parse).toSet()) {
            await examine(
              index + 1,
              group,
              fields[0],
              fields[1],
              int.parse(fields[2]),
              kind,
            );
          }
        }
        report({
          'done': true,
          'tried': total,
          'success': working,
          'unique': links.length,
          'distinct': hosts.length,
          'setup_failures': failures,
        });
        expect(failures, 0);
        expect(total, greaterThan(0));
      } finally {
        debugPrint = original;
      }
    },
    skip: !enabled || !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 50)),
  );
}
