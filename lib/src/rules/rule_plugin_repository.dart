import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'csp_rule_support.dart';
import 'rule_models.dart';
import 'rule_security.dart';

/// Returns whether a provider is an adult/specialty feed that must not be
/// included in the general catalogue or backend playback response.
bool isSpecialtyAdultProvider(
  String providerId,
  String providerName,
  String sourceName,
  String? url,
) {
  final value = [
    providerId,
    providerName,
    sourceName,
    url ?? '',
  ].join(' ').trim().toLowerCase();
  if (value.isEmpty) return false;
  return RegExp(
        r'(^|[^a-z0-9])hanime1(?:[_-]?(?:1080p|720p))?',
      ).hasMatch(value) ||
      value.contains('hanimeone') ||
      value.contains('hembed.com') ||
      value.contains('里番') ||
      value.contains('裏番') ||
      value.contains('成人') ||
      value.contains('伦理') ||
      value.contains('倫理') ||
      value.contains('福利');
}

class RulePluginRepository {
  const RulePluginRepository({this.extraRules = const []});

  final List<RulePlugin> extraRules;

  // The index lives as long as the immutable list in RulePluginState.
  static final _indexes = Expando<_RuleCollection>();

  _RuleCollection get _collection =>
      _indexes[extraRules] ??= _RuleCollection(extraRules);

  List<RulePlugin> get allRules => _collection.rules;

  List<RulePlugin> rulesFor(RuleContentType type) {
    return allRules
        .where((rule) => rule.supportsContentType(type))
        .toList(growable: false);
  }

  List<RulePlugin> installedRules(RulePluginState state) {
    final installed = _collection.canonicalizeIds(state.installedIds);
    return allRules
        .where((rule) => installed.contains(rule.id))
        .toList(growable: false);
  }

  List<RulePlugin> enabledRulesFor(
    RulePluginState state,
    RuleContentType type,
  ) {
    final collection = _collection;
    final installed = collection.canonicalizeIds(state.installedIds);
    final enabled = collection.canonicalizeIds(state.enabledIds);
    return collection.rules
        .where(
          (rule) =>
              rule.supportsContentType(type) &&
              installed.contains(rule.id) &&
              enabled.contains(rule.id) &&
              canEnableRule(rule, state),
        )
        .toList(growable: false);
  }

  List<RulePlugin> playbackRulesFor(
    RulePluginState state,
    RuleContentType type,
  ) {
    return enabledRulesFor(state, type)
        .where(
          (rule) =>
              rule.searchable &&
              rule.canResolveNatively &&
              !_specialtyManagedFeed(rule) &&
              _canExecuteOnCurrentPlatform(rule),
        )
        .toList(growable: false);
  }

  // The general catalogue excludes adult titles, but two remote bundles
  // include dedicated endpoints for them. Do not send ordinary title searches
  // there. Leave explicitly installed user repositories and settings intact.
  static bool _specialtyManagedFeed(RulePlugin rule) {
    if (!rule.managedInternal) return false;
    return isSpecialtyAdultProvider(
      rule.id,
      rule.name,
      rule.name,
      rule.baseUrl,
    );
  }

  RulePluginState defaultState() {
    final installed = {
      for (final rule in allRules)
        if (rule.installedByDefault) rule.id,
    };
    final enabled = {
      for (final rule in allRules)
        if (installed.contains(rule.id) &&
            rule.effectiveManifest.trustLevel == RuleTrustLevel.official &&
            rule.canResolveNatively &&
            _canExecuteOnCurrentPlatform(rule))
          rule.id,
    };
    return RulePluginState(
      installedIds: installed,
      enabledIds: enabled,
      customRules: allRules.toList(growable: false),
    );
  }

  RulePlugin? byId(String id) => _collection.byId(id);

  /// Resolves a whole import against one canonicalized inventory.
  Map<String, RulePlugin> byIds(Iterable<String> ids) {
    final collection = _collection;
    return {for (final id in ids) id: ?collection.byId(id)};
  }

  bool canEnableRule(RulePlugin rule, RulePluginState state) {
    return isRuleCoreVersionCompatible(
          rule.effectiveManifest.minimumCoreVersion,
        ) &&
        state.hasApprovedPermissions(rule);
  }

  /// A batch may use only rules that survive normalization without a prompt.
  bool canActivateRule(RulePlugin rule, RulePluginState state) =>
      rule.canResolveNatively &&
      canEnableRule(rule, state) &&
      _canExecuteOnCurrentPlatform(rule);

  RulePluginState normalizeState(RulePluginState state) {
    final collection = _collection;
    final installed = collection.canonicalizeIds(state.installedIds);
    final approvedPermissionDigests = <String, String>{};
    for (final entry in state.approvedPermissionDigests.entries) {
      final rule = collection.byId(entry.key);
      if (rule != null &&
          entry.value == rule.effectiveManifest.permissionDigest) {
        approvedPermissionDigests[rule.id] = entry.value;
      }
    }
    final approvedState = state.copyWith(
      approvedPermissionDigests: approvedPermissionDigests,
    );
    final enabled = <String>{};
    for (final id in state.enabledIds) {
      final rule = collection.byId(id);
      if (rule != null &&
          installed.contains(rule.id) &&
          canActivateRule(rule, approvedState)) {
        enabled.add(rule.id);
      }
    }
    return state.copyWith(
      installedIds: installed,
      enabledIds: enabled,
      uninstalledIds: {
        for (final id in state.uninstalledIds) collection.byId(id)?.id ?? id,
      }.difference(installed),
      approvedPermissionDigests: approvedPermissionDigests,
      customRules: collection.rules.toList(growable: false),
      repositories: _deduplicateRepositories(state.repositories),
    );
  }
}

bool _canExecuteOnCurrentPlatform(RulePlugin rule) {
  if (rule.engine.toLowerCase() != 'drpy-js') return true;
  if (kIsWeb) return false;
  return defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.windows;
}

class _RuleCollection {
  _RuleCollection(List<RulePlugin> source) {
    final exact = <String, RulePlugin>{};
    for (final rule in source) {
      final existing = exact[rule.id];
      exact[rule.id] = existing == null ? rule : _preferRule(existing, rule);
    }
    final groups = <Record, List<RulePlugin>>{};
    for (final rule in exact.values) {
      (groups[_semanticRuleKey(rule)] ??= []).add(rule);
    }

    final merged = <RulePlugin>[];
    for (final group in groups.values) {
      final rule = _mergeRuleMetadata(group.reduce(_preferRule), group);
      merged.add(rule);
      for (final candidate in group) {
        _byId[candidate.id] = rule;
      }
      // An exact source id always wins. A shared alias has no safe owner.
      for (final alias in rule.legacyIds) {
        if (!exact.containsKey(alias)) {
          _byId.update(alias, (_) => null, ifAbsent: () => rule);
        }
      }
    }
    rules = List.unmodifiable(merged);
  }

  late final List<RulePlugin> rules;
  final _byId = <String, RulePlugin?>{};

  RulePlugin? byId(String id) => _byId[id];

  Set<String> canonicalizeIds(Set<String> ids) => {
    for (final id in ids) ?_byId[id]?.id,
  };
}

Record _semanticRuleKey(RulePlugin rule) {
  final base = _canonicalRuleEndpoint(rule.baseUrl);
  final search = _canonicalRuleEndpoint(rule.searchUrl);
  final name = _canonicalRuleName(rule.name, fallback: rule.id);
  final engine = rule.engine.trim().toLowerCase();
  final parser = switch (engine) {
    'drpy-js' => _drpyRuleIdentity(rule),
    'android-csp' => _androidCspRuleIdentity(rule),
    _ => '',
  };
  return (rule.contentType, engine, name, base, search, parser);
}

String _drpyRuleIdentity(RulePlugin rule) {
  final extUrl = rule.rawConfig['extUrl']?.toString().trim() ?? '';
  if (extUrl.isNotEmpty) return 'ext:${_canonicalRuleEndpoint(extUrl)}';

  final inline = rule.rawConfig['inlineSource']?.toString().trim() ?? '';
  if (inline.isNotEmpty) {
    return 'inline:${sha256.convert(utf8.encode(inline))}';
  }

  // Incomplete imported rules still belong to the user's inventory. Keeping
  // their ids distinct prevents unrelated same-name entries from disappearing
  // before a future runtime/config update can make them executable.
  return 'missing:${rule.id}';
}

Record _androidCspRuleIdentity(RulePlugin rule) {
  final md5 = androidCspSpiderMd5(rule.rawConfig);
  final api = androidCspApi(rule.rawConfig);
  if (md5 == null || api.isEmpty) return (rule.id,);
  final siteKey = androidCspSiteKey(rule.rawConfig, rule.id);
  final ext = androidCspEncodedExt(rule.rawConfig);
  return (md5, api, siteKey, ext);
}

String _canonicalRuleEndpoint(String value) {
  final text = value.trim();
  if (text.isEmpty) return '';
  final uri = Uri.tryParse(text);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    return text.replaceAll(RegExp(r'/+$'), '');
  }
  final scheme = uri.scheme.toLowerCase();
  final port = uri.port;
  final includePort =
      port != 0 &&
      !((scheme == 'http' && port == 80) || (scheme == 'https' && port == 443));
  final host = uri.host.contains(':')
      ? '[${uri.host.toLowerCase()}]'
      : uri.host.toLowerCase();
  final path = uri.path == '/' ? '' : uri.path.replaceAll(RegExp(r'/+$'), '');
  final query = uri.hasQuery ? '?${uri.query}' : '';
  return '$scheme://$host${includePort ? ':$port' : ''}$path$query';
}

String _canonicalRuleName(String value, {required String fallback}) {
  final normalized = value
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'\s+'), '')
      .replaceAll(RegExp(r'[\[\]【】()（）{}<>《》「」『』._\-·•|/\\:：,，。!！?？]+'), '');
  return normalized.isEmpty ? fallback.trim().toLowerCase() : normalized;
}

RulePlugin _preferRule(RulePlugin first, RulePlugin second) {
  final firstRank = _ruleRank(first);
  final secondRank = _ruleRank(second);
  for (var index = 0; index < firstRank.length; index++) {
    final compared = secondRank[index].compareTo(firstRank[index]);
    if (compared > 0) return second;
    if (compared < 0) return first;
  }
  return first;
}

List<int> _ruleRank(RulePlugin rule) => [
  rule.canResolveNatively ? 1 : 0,
  rule.requiresCaptcha || rule.requiresPrivateAuth ? 0 : 1,
  rule.updatedAt.millisecondsSinceEpoch,
  rule.qualityScore,
  _ruleCompleteness(rule),
];

int _ruleCompleteness(RulePlugin rule) {
  var score = 0;
  if (rule.baseUrl.trim().isNotEmpty) score += 4;
  if (rule.searchUrl.trim().isNotEmpty) score += 4;
  if (rule.kazumi != null) score += 6;
  if (rule.xbpq != null) score += 6;
  if (rule.animeko != null) score += 6;
  score += rule.requestHeaders.length;
  score += rule.rawConfig.length.clamp(0, 12);
  return score;
}

RulePlugin _mergeRuleMetadata(
  RulePlugin preferred,
  List<RulePlugin> candidates,
) {
  final tags = <String>{...preferred.tags};
  final headers = <String, String>{};
  final legacyIds = <String>{...preferred.legacyIds};
  var installedByDefault = preferred.installedByDefault;
  var managedInternal = preferred.managedInternal;
  var priority = preferred.priority;
  for (final candidate in candidates) {
    tags.addAll(candidate.tags);
    headers.addAll(candidate.requestHeaders);
    legacyIds.addAll(candidate.legacyIds);
    installedByDefault = installedByDefault || candidate.installedByDefault;
    managedInternal = managedInternal || candidate.managedInternal;
    if (candidate.priority < priority) priority = candidate.priority;
  }
  return preferred.copyWith(
    tags: tags.toList(growable: false),
    requestHeaders: {...headers, ...preferred.requestHeaders},
    installedByDefault: installedByDefault,
    managedInternal: managedInternal,
    priority: priority,
    legacyIds: legacyIds.toList(growable: false)..sort(),
  );
}

List<RuleRepositoryRecord> _deduplicateRepositories(
  List<RuleRepositoryRecord> repositories,
) {
  final unique = <String, RuleRepositoryRecord>{};
  for (final repository in repositories) {
    final url = _canonicalRuleEndpoint(repository.url);
    final key = url.isEmpty ? repository.id : url;
    final existing = unique[key];
    if (existing == null ||
        repository.importedAt.isAfter(existing.importedAt)) {
      unique[key] = repository;
    }
  }
  return unique.values.toList(growable: false);
}

/// Built-in site catalogs are provisioned silently from the configured online
/// service at runtime rather than embedded in the open-source client.
