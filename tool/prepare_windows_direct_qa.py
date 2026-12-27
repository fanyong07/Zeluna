"""Prepare an isolated Windows-only playback experiment, never a release build.

Run in the client checkout. Only the diagnostic copy below build/ uses a
specific local adapter. The ordinary URI, DNS answer, redirect, and TLS
validation still run. No user profile or network settings are modified.
"""

from __future__ import annotations

import hashlib
import json
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build" / "zeluna-direct-qa"
STAMP = OUT / ".direct-qa.json"
NETWORK = "lib/src/core/network/network_http_client_io.dart"


def prepare() -> None:
    if OUT.resolve() != OUT or (OUT.exists() and not STAMP.is_file()):
        raise RuntimeError("Keep the existing build directory intact")
    OUT.mkdir(exist_ok=True, parents=True)
    if not STAMP.exists():
        STAMP.write_text("{}", encoding="utf-8")
    hashes = {}
    items = subprocess.check_output(
        ["git", "--no-optional-locks", "ls-files", "-z", "pubspec.yaml",
         "pubspec.lock", "analysis_options.yaml", ".metadata", "windows", "assets",
         "third_party", "LICENSE", "THIRD_PARTY_NOTICES.md"], cwd=ROOT
    ).decode("utf-8").split("\0")
    for folder in ("integration_test", "lib"):
        items.extend(p.relative_to(ROOT).as_posix()
                     for p in (ROOT / folder).rglob("*.dart"))
    items.extend(["tool/windows_physical_network.dart",
                  "third_party/winpthreads/libwinpthread-1.dll",
                  "third_party/winpthreads/COPYING"])
    for name in sorted(set(items) - {""}):
        src = ROOT / name
        if not src.is_file() or src.resolve() != src:
            raise RuntimeError(f"Unexpected source path {name}")
        blob = src.read_bytes()
        hashes[name] = hashlib.sha256(blob).hexdigest()
        patches = []
        if name == NETWORK:
            patches = [
                ("import 'network_security.dart';", "import 'network_security.dart';\nimport 'physical_qa.dart' as nic;"),
                ("    return _clients\n", """    final server = policy.service == NetworkServiceKind.officialPlaybackBackend;
    final stage = !server ? 'none' : request.url.pathSegments.contains('quick-playback') ? 'quick' :
        request.url.pathSegments.contains('playback') ? 'full' :
        request.url.pathSegments.contains('bootstrap') ? 'seed' :
        request.url.pathSegments.contains('search') ? 'search' :
        request.url.pathSegments.contains('subject') ? 'detail' : 'catalog';
    if (stage == 'full' || stage == 'quick') {
      int? field(String name) {
        final number = int.tryParse(request.url.queryParameters[name] ?? '');
        return number != null && number > 0 && number <= 100000 ? number : null;
      }
      print('ZELUNA_NET episode stage=$stage n=${field("episode")} '
          'season=${field("season_number")} relative=${field("season_episode")}');
    }
    final qa = server ? (Stopwatch()..start()) : null;
    final sending = _clients
"""),
                ("        .send(request);",
                 """        .send(request);
    if (qa == null) return sending;
    return sending.then((r) {
      print('ZELUNA_NET api stage=$stage head_ms=${qa.elapsedMilliseconds} '
          'code=${r.statusCode} len=${r.contentLength??-1} compressed=${r.headers.containsKey("content-encoding")}');
      return r;
    },onError:(Object error,StackTrace trace) {
      print('ZELUNA_NET api stage=$stage fail_ms=${qa.elapsedMilliseconds} type=${error.runtimeType}');
      Error.throwWithStackTrace(error,trace);
    });"""),
                ("        final addresses = switch (ruleLookup)",
                 """        final lookup = Stopwatch()..start();
        final addresses = switch (ruleLookup)"""),
                ("      final race = raceConnections<Socket>(",
                 """      final dns = lookup.elapsedMilliseconds;
      final race = raceConnections<Socket>("""),
                ("                connected = secure;",
                 """                connected = secure;
                if(policy.service == NetworkServiceKind.officialPlaybackBackend||
                   lookup.elapsedMilliseconds>900) {
                  print('ZELUNA_NET link type=${policy.service.name} dns_ms=$dns '
                      'total_ms=${lookup.elapsedMilliseconds} count=${addresses.length}');
                }"""),
                ("_addressCache = NetworkAddressCache();", "_addressCache = NetworkAddressCache(lookup: nic.lookup);"),
                ("await Socket.startConnect(address, port)", "await nic.connect(address, port)"),
                ("connected = socket;", "connected = socket;\n                nic.check(socket, ruleLookup != null ? 'ruleRuntime' : policy.service.name);"),
                ("final _addressCache = NetworkAddressCache(lookup: nic.lookup);",
                 """final _addressCache = NetworkAddressCache(lookup: nic.lookup);
HttpClient qaArtworkClient() => _ScopedIOClient(
  NetworkRequestPolicy.forService(NetworkServiceKind.mediaResource),
)._open();"""),
            ]
        elif name == "lib/src/rules/drpy_runtime_io.dart":
            patches = [
                ("import 'drpy_runtime_models.dart';",
                 "import 'drpy_runtime_models.dart';\nimport '../core/network/physical_qa.dart' as nic;"),
                ("InternetAddress.lookup(host);", "nic.lookup(host);"),
            ]
        elif name == "lib/src/shared_ui/poster_image_provider_io.dart":
            patches = [
                ("import 'poster_byte_cache.dart';",
                 "import 'poster_byte_cache.dart';\nimport '../core/network/network_http_client_io.dart' as nic;"),
                ("  HttpClient()\n", "  nic.qaArtworkClient()\n"),
            ]
        elif name == "lib/src/data/playback_source_repository.dart":
            # Opaque, run-local slots distinguish independent searches that
            # share the same UI label. Never export rule IDs or search terms.
            patches = [
                ("const _maxRulesPerQuickLookup = 12;", """final _qaIds = <String>{};
int qaKnownSource(String? id) => id == null ? -1 : _qaIds.toList().indexOf(id);
int qaSource(String id) {
  _qaIds.add(id);
  return _qaIds.toList().indexOf(id);
}
const _maxRulesPerQuickLookup = 12;"""),
                ("        final inventory = <Object, PlaybackLine>{};", """        final groups = <String>{};
        for (final (i,r) in orderedRules.indexed) {
          groups.add(r.groupId);
          final s=scores[r]!;
          print('ZELUNA_NET tier e=${episode.number} n=${orderedRules.length} fast=${prioritizedQuickRules.length} i=$i slot=${qaSource(r.id)} '
              'g=${groups.toList().indexOf(r.groupId)} pri=${r.priority} q=${r.qualityScore} qs=${r.quickSearch} hp=${s.health} p=${s.penalty}');
        }
        final inventory = <Object, PlaybackLine>{};"""),
                ("    rules.remove(sample);", """    print('ZELUNA_NET balance sample=${rules.indexOf(sample)} retry=${rules.indexOf(retry)} '
        'from=${scores[retry]!.penalty} to=${score.penalty}');
    rules.remove(sample);"""),
                ("      final lines = await token.waitFor(\n        _resolveRuleCached(",
                 """      final watch = Stopwatch()..start();
      final slot = qaSource(rule.id);
      final base = 'ZELUNA_NET rule e=${episode.number} full=$verifyPlayable i=$index slot=$slot';
      print('$base start=true');
      final lines = await token.waitFor(
        _resolveRuleCached("""),
                ("      return _RuleResolution(index, lines ?? const []);",
                 """      final flags = lines?.map((l) => l.available ?
          LocalRouteRanker.instance.adRisk(l).name : 'none').join(',');
      print('$base ms=${watch.elapsedMilliseconds} result=${flags ?? "cancel"}');
      for(final line in lines??const <PlaybackLine>[]){
        if(line.available && line.vodSeconds?.isFinite==true){
          print('ZELUNA_NET observed slot=$slot e=${episode.number} full=$verifyPlayable public=${line.publicHttpOnly} duration_ms=${(line.vodSeconds!*1000).round()} '
              'label=${line.captionEvidence.name} rating=${LocalRouteRanker.instance.adRisk(line).name}');
        }
      }
      return _RuleResolution(index, lines ?? const []);"""),
            ]
        elif name == "lib/src/rules/playback_resolver/tvbox_api.dart":
            patches = [
                ("    final rawGroups = _tvBoxPlayGroups(item);",
                 """    final rawGroups = _tvBoxPlayGroups(item);
    if(movie){
      String origin(Object? value) {
        final raw='$value'.trim().toUpperCase();
        if(const {'韩国','韓國','KR','韩语','韓語','KO'}.contains(raw))return 'kr';
        if(const {'日本','JP','日语','日語','JA'}.contains(raw))return 'jp';
        if(const {'中国大陆','中国','CN','国语','普通话','汉语普通话','ZH'}.contains(raw))return 'cn';
        if(const {'美国','英国','US','GB','英语','EN'}.contains(raw))return 'en';
        return raw.isEmpty || value==null ? 'empty' : 'other';
      }
      final title=_tvBoxTitle(item);
      final lang=item['vod_lang']??item['lang'];
      print('ZELUNA_NET edition slot=${qaSource(rule.id)} year=${_tvBoxYear(item)} expected=${_catalogYear(subject.date)} '
          'exact=${title==subject.title} original=${title==subject.originalTitle} '
          'region=${origin(item["vod_area"]??item["area"])} requested=${origin(subject.region)} '
          'lang=${origin(lang)} audio=${origin(subject.language)} '
          'runtime=${int.tryParse(item["vod_duration"]?.toString()??"")}');
    }
    print('ZELUNA_NET tvbox e=${episode.number} full=$verifyPlayable slot=${qaSource(rule.id)} '
          'ms=${started.elapsedMilliseconds} forms=${searches.length} groups=${rawGroups.length}');"""),
            ]
        elif name == "lib/src/rules/playback_resolver/media_probe.dart":
            patches = [
                ("  bool largeOpening = false;", """  bool largeOpening = false;
  static int qaNextManifest = 0;
  final qaManifest = ++qaNextManifest;
  var qaMovedRoot = false;
  var qaMovedVariant = false;"""),
                ("          final hlsFailure = await _verifyHlsMediaReachability(",
                 """          samples.qaMovedRoot = sample.redirected;
          final hlsFailure = await _verifyHlsMediaReachability("""),
                ("        final failure = await _verifyHlsSegments(",
                 """        samples.qaMovedVariant = variantSample.redirected;
        final failure = await _verifyHlsSegments("""),
                ("            if (samples.captionEvidence != RouteAdRisk.recurringOverlay) {", """            if(ReviewedHls.needsCheck(metadata.durationSeconds)) {
              print('ZELUNA_NET identity step=probe prefix=${samples.opening!=null} known=${reviewedHls!=null && reviewedHls!=ReviewedHls.other}');
            }
            if (samples.captionEvidence != RouteAdRisk.recurringOverlay) {"""),
                ("          final playlist = samples.variant?.sample ?? sample;", """          final playlist = samples.variant?.sample ?? sample;
          if (!live && !metadata.isLive && metadata.durationSeconds != null) {
            final qaReview = RouteAdRisk.timelineDigest(playlist.lines);
            final qaComplete = sample.sampleComplete && playlist.sampleComplete;
            if (qaComplete && qaReview == const String.fromEnvironment('ZELUNA_QA_REVIEW_CLOCK')) {
              final ticks = playlist.lines.where((s)=>s.startsWith('#EXTINF:'))
                  .map((s)=>(double.parse(s.substring(8,s.indexOf(',')))*1000).round()).toList();
              final counts = <int,int>{};
              for (final t in ticks) { counts[t]=(counts[t]??0)+1; }
              final common=counts.keys.reduce((a,b)=>counts[a]!>=counts[b]!?a:b);
              for (var i=0;i<ticks.length;i+=48) {
                final others=ticks.indexed.skip(i).take(48).where((p)=>p.$2!=common)
                    .map((p)=>'${p.$1}:${p.$2}').join(',');
                if (others.isNotEmpty) print('ZELUNA_NET clock n=${ticks.length} base=$common diff=$others');
              }
            }
            final qaEvidence = qaComplete
                ? RouteAdRisk.observedPlaylist(metadata.durationSeconds, playlist.lines, opening: samples.opening)
                : RouteAdRisk.unknown;
            print('ZELUNA_NET measured duration_ms=${(metadata.durationSeconds!*1000).round()} '
                'complete=$qaComplete pattern=$qaReview review=${qaEvidence.name}');
          }"""),
                ("    final candidates = metadata.segmentCandidates;", """    final qaChildTime = Stopwatch()..start();
    var qaStep = 'playlist';
    var qaStatus = 0;
    var qaWhy = 'incomplete';
    void qaReport() {
      print('ZELUNA_NET hls_probe step=$qaStep code=$qaStatus kind=$qaWhy manifest=${samples.qaManifest} '
          'ms=${qaChildTime.elapsedMilliseconds} live=${metadata.isLive}');
    }
    final candidates = metadata.segmentCandidates;
    if (candidates.isEmpty) qaReport();"""),
                ("          final key = candidate.keyUri;", """          qaStep='prerequisite';
          final key = candidate.keyUri;"""),
                ("            keys[key] = sample.ok", """            qaStatus=sample.response.statusCode;
            String band(int? n) => n == null ? 'unknown' : n == 0 ? 'empty' :
                n < 16 ? 'short' : n == 16 ? 'exact' : 'long';
            final qaHeaders = sample.response.headers;
            final qaEncoding = (qaHeaders['content-encoding'] ?? '').trim().toLowerCase();
            print('ZELUNA_NET hls_prerequisite manifest=${samples.qaManifest} code=$qaStatus '
                'body=${band(sample.sample.length)} total=${band(_responseTotalBytes(sample.response))} '
                'complete=${sample.sampleComplete} range=${qaHeaders.containsKey("content-range")} '
                'encoded=${qaEncoding.isNotEmpty && qaEncoding != "identity"} '
                'moved_root=${samples.qaMovedRoot} moved_variant=${samples.qaMovedVariant} '
                'moved_child=${sample.redirected}');
            keys[key] = sample.ok"""),
                ("            final first = await read(init.uri, init.range);", """            qaStep='initialization';
            qaStatus=0;
            final first = await read(init.uri, init.range);
            qaStatus=first.response.statusCode;"""),
                ("        final segmentSample =", """        qaStep='segment';
        qaStatus=0;
        final segmentSample ="""),
                ("        if (segmentSample.isMedia(", """        qaStatus=segmentSample.response.statusCode;
        if (segmentSample.isMedia("""),
                ("        timedOut = true;\n      } catch (_) {\n        // Try another recent", """        timedOut = true;
        qaWhy='timeout';
      } catch (error) {
        qaWhy=error is http.ClientException ? 'transport' :
            error is FormatException ? 'format' : 'other';
        // Try another recent"""),
                ("    return timedOut ? 'HLS", """    qaReport();
    return timedOut ? 'HLS"""),
                ("final bytes = _responseTotalBytes(segmentSample.response);",
                 """final bytes = _responseTotalBytes(segmentSample.response);
          final qaBuffer = segmentSample.sample;
          if (!metadata.isLive && metadata.durationSeconds?.isFinite == true &&
              qaBuffer.length >= 2048 && candidate.range==null && !candidate.usesAes128) {
            final qaDigest=sha256.convert(qaBuffer.sublist(0,2048));
            print('ZELUNA_NET edition host=${stableDigest(segmentUri.host).substring(0,16)} '
                  'duration_ms=${(metadata.durationSeconds!*1000).round()} part=$qaDigest');
          }"""),
            ]
        elif name == "lib/src/rules/rule_playback_resolver.dart":
            patches = [
                ("import '../domain/episode_matching.dart';",
                 "import '../domain/episode_matching.dart';\nimport '../data/playback_source_repository.dart' show qaSource;"),
                ("  }) {\n    final previous = _publicVod[line.probeReceipt];",
                 """  }) {
    if(line.format.toLowerCase()=='hls') {
      print('ZELUNA_NET handoff observation=${identityHashCode(line.probeReceipt)} '
          'usable=${_verifiedVod[line.probeReceipt]?.expired == false} known=${_publicVod[line.probeReceipt] != null} '
          'entries=${_verifiedVod.length} verified=${line.clientVerified} public=${line.publicHttpOnly} staging=$openingOnly');
    }
    final previous = _publicVod[line.probeReceipt];"""),
                ("final start = handoff?.forOpen(result, headers);",
                 """final start = handoff?.forOpen(result, headers);
          if (result.clientVerified && result.format.toLowerCase() == 'hls') {
            print('ZELUNA_NET probe eligible=$catalogHls public=${line.publicHttpOnly} '
                'catalog=${line.sourceInventoryId.isNotEmpty} retained=${start != null} '
                'root=${handoff?.root != null} child=${handoff?.variant != null} '
                'observation=${identityHashCode(result.probeReceipt)}');
          }"""),
            ]
        elif name == "lib/src/player/lines/playback_line_controller.dart":
            # Read existing observed slots only. Never log a locator or retain
            # a second source/host map. Duplicate flags use the real vote sets.
            patches = [
                ("import 'dart:async';", """import 'dart:async';
import '../../data/playback_source_repository.dart' show qaKnownSource;"""),
                ("  Timer? _startupWait;", """  Timer? _startupWait;
  final _qaClock = Stopwatch()..start();
  int qaPass = 0;
  (int, int)? _qaStart;
  void qaEndHold(String reason) {
    final start = _qaStart;
    if (start == null) return;
    _qaStart = null;
    final now = _qaClock.elapsedMilliseconds;
    print('ZELUNA_NET length_hold pass=$qaPass begin_pass=${start.$1} end=$reason '
        'at_ms=$now held_ms=${now - start.$2}');
  }"""),
                ("    _pendingStartup = onReady;", """    if (!hold) qaEndHold('reclassified');
    if (hold && _qaStart == null) {
      final now = _qaClock.elapsedMilliseconds;
      _qaStart = (qaPass, now);
      print('ZELUNA_NET length_hold pass=$qaPass start=true at_ms=$now shared=${_startupWait != null}');
    }
    _pendingStartup = onReady;"""),
                ("      finishRiskyStartup,\n", "      () { qaEndHold('deadline'); finishRiskyStartup(); },\n"),
                ("    final ready = _pendingStartup;", "    qaEndHold('scan');\n    final ready = _pendingStartup;"),
                ("    _startupWait?.cancel();", "    qaEndHold('cancel');\n    _startupWait?.cancel();"),
                ("      cancelRiskyStartup();\n      return false;",
                 "      qaEndHold('ready');\n      cancelRiskyStartup();\n      return false;"),
                ("    final ordinary = (line: first, hold: false);", """    final ordinary = (line: first, hold: false);
    qaPass++;
    int ms(PlaybackLine? l) {
      final s = l?.acceptsPublicProbe == true ? l?.vodSeconds : null;
      return s != null && s >= 0 && s < 864000 ? (s * 1000).round() : -1;
    }
    var considered = 0;
    void decision(String result, [int votes = 0, PlaybackLine? other]) {
      print('ZELUNA_NET length pass=$qaPass called=true at_ms=${_qaClock.elapsedMilliseconds} '
          'result=$result slot=${qaKnownSource(first?.providerId)} first_duration_ms=${ms(first)} '
          'other_slot=${qaKnownSource(other?.providerId)} other_duration_ms=${ms(other)} '
          'same_episode=${same.length} considered=$considered votes=$votes');
    }"""),
                ("      return ordinary;\n    }\n    final ranker",
                 "      decision(first == null ? 'empty' : !compareLengths ? 'disabled' : 'protected');\n      return ordinary;\n    }\n    final ranker"),
                ("        ranker.hasAdRisk(first)) {\n      return ordinary;",
                 "        ranker.hasAdRisk(first)) {\n      decision(ms(first) < 1800000 ? 'ordinary' : 'ineligible_long');\n      return ordinary;"),
                ("if (_editRank(first.vodSeconds, l) < 2) return ordinary;", """if (_editRank(first.vodSeconds, l) < 2) {
        decision('confirmed_long', votes.length, l);
        return ordinary;
      }"""),
                ("      final id = source(l);", """      final id = source(l);
      final sameSource = sources.contains(id);
      final sameHost = hosts.contains(Uri.tryParse(l.url!)?.host);
      print('ZELUNA_NET length_vote pass=$qaPass row=${++considered} slot=${qaKnownSource(l.providerId)} '
          'duration_ms=${ms(l)} same_source=$sameSource same_host=$sameHost '
          'counted=${id.isNotEmpty && !sameSource && !sameHost} '
          'ready=${alternatives.isNotEmpty && identical(alternatives.last, l)}');"""),
                ("if (votes.length < 2) return ordinary;", """if (votes.length < 2) {
      decision('few_votes', votes.length);
      return ordinary;
    }"""),
                ("      return ordinary;\n    }\n    final peer = preferredPlayableLine([",
                 "      decision('split', votes.length);\n      return ordinary;\n    }\n    final peer = preferredPlayableLine(["),
                ("    return (line: peer ?? first, hold: peer == null);", """    decision(peer == null ? 'hold' : 'peer', votes.length, peer);
    return (line: peer ?? first, hold: peer == null);"""),
            ]
        elif name == "lib/src/player/player_page.dart":
            patches = [
                ("    if (automatic && _isManualOnlyLine(line)) {", """    if (line.reviewedHls!=null || line.vodSeconds!=null && (line.vodSeconds!-6739.983).abs()<.003) {
      print('ZELUNA_NET identity step=check serial=$serial explicit=${!automatic} '
          'known=${line.reviewedHls!=null} conflict=${_lineController.differentWork(line)} '
          'manual=${_isManualOnlyLine(line)} device=${line.clientVerified}');
    }
    if (automatic && _isManualOnlyLine(line)) {"""),
                ("      _openedLine = line;", """      _openedLine = line;
      print('ZELUNA_NET identity step=opened serial=$serial explicit=${!automatic} '
          'known=${line.reviewedHls!=null} conflict=${_lineController.differentWork(line)} '
          'manual=${_isManualOnlyLine(line)} device=${line.clientVerified}');"""),
                ("    _playbackTrace.record('first_frame', fields: _lineTraceFields(line));", """    print('ZELUNA_NET identity step=first_frame serial=$_openLineSerial '
        'known=${line.reviewedHls!=null} conflict=${_lineController.differentWork(line)} '
        'same=${samePlaybackRoute(_openedLine,line)} manual=${_isManualOnlyLine(line)} device=${line.clientVerified}');
    _playbackTrace.record('first_frame', fields: _lineTraceFields(line));"""),
                ("    final started = _lineRepository.startExpandedLookup(",
                 "    var qaFirst = true;\n    final started = _lineRepository.startExpandedLookup("),
                ("        final nextLine = shouldOpen ? target : selected;", """        if (qaFirst || initial?.hold == true || shouldOpen) {
          print('ZELUNA_NET length_gate pass=${_lineController.qaPass} called=${initial != null} '
              'eligible=$eligible complete=${update.isComplete} hold=${initial?.hold == true} open=$shouldOpen');
          qaFirst = false;
        }
        if (shouldOpen && update.isComplete) _lineController.qaEndHold('complete');
        final nextLine = shouldOpen ? target : selected;"""),
                ("          return _nativeMediaEvents.readStartupSnapshot(",
                 """          if (_player.state.position == Duration.zero && _loadingLine) {
            print('ZELUNA_NET reserve auto=$automatic early=$mayPrepareEarly '
                'spare=${next != null && PlaybackLine.isPublicRouteTag(next.providerName) ? next.providerName : "-"} '
                'verified=${next?.clientVerified} ms=${next?.latency?.inMilliseconds} '
                'ready=${_lineController.canInterruptFor(next)} '
                'current=${_acceptsNativeMedia(_player.state)} '
                'scope=${_reserveScope == startupScope} '
                'receiving=${_nativeVideo.receivingMedia} '
                'checked=${_lines.where((l) => l.available && l.clientVerified).length}');
          }
          return _nativeMediaEvents.readStartupSnapshot("""),
                ("    _handledFailureOpenSerial = _openLineSerial;",
                 """    print('ZELUNA_NET runtime mismatch=${message == incompleteEpisodeMessage} '
        'definitive=$definitive decoded=$_hasFrame live=${line.isLive} '
        'duration_s=${_player.state.duration.inSeconds} buffer_ms=${_player.state.buffer.inMilliseconds} '
        'position_ms=${_player.state.position.inMilliseconds} opening=${_nativeVideo.awaitingFirstFrame} '
        'delivering=${_nativeVideo.receivingMedia} reserve=${LocalRouteRanker.instance.needsStartupReserve(line)}');
    _handledFailureOpenSerial = _openLineSerial;"""),
                ("          final hardTimedOut = event.phase == NativeStartupTimeoutPhase.hard;",
                 """          print('ZELUNA_NET timeout phase=${event.phase.name} alt=${event.hasAlternative}');
          final hardTimedOut = event.phase == NativeStartupTimeoutPhase.hard;"""),
                ("    final selected = _episodeSelection.select();",
                 """    final qaStop = Stopwatch()..start();
    final wasAtEnd = _player.state.completed;
    final selected = _episodeSelection.select();"""),
                ("    if (!await selected ||",
                 """    print('ZELUNA_NET stop ms=${qaStop.elapsedMilliseconds} at_end=$wasAtEnd');
    if (!await selected ||"""),
                ("          setState(() => _buffering = value);",
                 """          if (value && (_duration - _position).inSeconds < 75) {
            print('ZELUNA_NET tail d=${_duration.inMilliseconds} p=${_position.inMilliseconds} '
              'b=${_buffer.inMilliseconds} frame=$_hasFrame left_ms=${(_duration-_position).inMilliseconds}');
          }
          setState(() => _buffering = value);"""),
                ("    if (!coordinator.takeIndexOpportunity(",
                 """    if (opening && (_expectedTransition - _position).inMilliseconds < 5010) {
      print('ZELUNA_NET ready_window ms=${(_expectedTransition-_position).inMilliseconds} '
          'reserve=${ahead.inMilliseconds} eof=$_bufferedToEnd staged=$prepareOpening');
    }
    if (!coordinator.takeIndexOpportunity("""),
            ]
        elif name == "lib/src/player/video/native_video_controller.dart":
            patches = [
                ("      final slowIndex = observed.inSeconds >= 8;", """      final slowIndex = observed.inSeconds >= 8;
      if (left > 0 || recheckedIndex) {
        print('ZELUNA_NET index_sample poll_ms=${elapsed.inMilliseconds} left_kib=$left '
            'slow_ms=${observed.inMilliseconds} checked=$recheckedIndex '
            'alternate=${snapshot.hasAlternative} ready=${snapshot.hasVerifiedAlternative}');
      }"""),
                ("          recheckedIndex = probe != null;", """          recheckedIndex = probe != null;
          print('ZELUNA_NET index_check poll_ms=${elapsed.inMilliseconds} scheduled=$recheckedIndex');"""),
                ("    final from = _scrubFrom;",
                 """    final from = _scrubFrom;
    if (from != null && (_preroll == null || (value - target).inSeconds.abs() <= 1)) {
      print('ZELUNA_NET seek_land target_ms=${target.inMilliseconds} position_ms=${value.inMilliseconds} '
            'correcting=$correctingOvershoot');
    }"""),
                ("    // Dispatch synchronously on an already initialized player.",
                 """    if (property == 'hr-seek-demuxer-offset') {
      print('ZELUNA_NET seek_offset mode=$mode');
    }
    // Dispatch synchronously on an already initialized player."""),
                ("      return true;\n    }\n\n    return seekNativeIfCurrent(",
                 """      print('ZELUNA_NET seek_active hls=$segmented pending=${resumeSeek.isPending}');
      return true;
    }

    return seekNativeIfCurrent("""),
                ("    final media = await prepareMedia(",
                 """    final qaStartup = Stopwatch()..start();
    final media = await prepareMedia("""),
                ("    onDispatched();",
                 """    final qaDispatched = qaStartup.elapsedMilliseconds;
    onDispatched();"""),
                ("    await playNativeIfCurrent(",
                 """    print('ZELUNA_NET native prep_ms=$qaDispatched open_ms=${qaStartup.elapsedMilliseconds-qaDispatched}');
    await playNativeIfCurrent("""),
            ]
        elif name == "lib/src/player/video/public_media_worker.dart":
            patches = [
                # A worker receives its first buffer hint only after a decoded
                # picture. Mark receipt on the UI isolate, without new messages.
                ("  void updateBufferedAhead(Duration ahead) {", """  void updateBufferedAhead(Duration ahead) {
    stats.qaDecoded = true;"""),
                ("final class _SegmentStats {", "final class _SegmentStats {\n  bool qaDecoded = false;"),
                ("inbox.listen((event) {", """inbox.listen((event) {
      if (event is String && event.startsWith('ZELUNA_NET ')) {
        print(event.startsWith('ZELUNA_NET mp4_')
            ? '$event phase=${stats.qaDecoded ? "playback" : "opening"}' : event);
      }"""),
            ]
        elif name == "lib/src/player/video/verified_media_range.dart":
            patches = [
                ("  Duration _elapsed = ", """  void Function(int, int, bool)? qaSample;
  Duration _elapsed = """),
                ("    _elapsed = Duration.zero;", """    qaSample?.call(_elapsed.inMilliseconds, _bytes, _requested);
    _elapsed = Duration.zero;"""),
            ]
        elif name == "lib/src/player/video/public_media_relay.dart":
            patches = _mp4_relay_patches()
        elif name == "lib/src/playback/verified_vod_manifests.dart":
            patches = [
                ("  static bool _fresh(Map<String, String> h) {", """  static bool qaFresh180(http.StreamedResponse response) =>
      (response.headers['cache-control'] ?? '').toLowerCase().contains('max-age=') &&
      _fresh(response.headers, const Duration(seconds: 180));

  static bool _fresh(Map<String, String> h, [Duration lifetime = VerifiedVodManifests.lifetime]) {"""),
            ]
        elif name == "lib/src/player/video/public_hls_read_ahead.dart":
            patches = [
                ("  final prefix = <List<int>>[];", """  final prefix = <List<int>>[];
  final _qaNet = Stopwatch()..start();
  int _qaHeadMs = -1, _qaByteMs = -1, _qaClaimMs = -1;
  int _qaLastMs = -1, _qaJump = 0;
  bool _qaRedirect = false, _qaStage = false, _qaFresh180 = false, _qaSafe180 = false, _qaReopen = false;"""),
                ("  int demand = 0;", "  int demand = 0;\n  int qaExpired = 0, qaOutputMs = -1;"),
                ("          _pending.remove(target);", """          final track = target.track!;
          track.qaExpired++;
          if (_readAhead && _privateLibraryOrigin == null) {
            final now = _qaOpened.elapsedMilliseconds;
            final kib = read.prefix.fold<int>(0,(a,b) => a+b.length) ~/ 1024;
            if (!read.opening) {
              target.qaDrop = (at:now, kib:kib, ranged:read.range != null, jump:read._qaJump);
            }
            final reserve = _healthyBuffer.isRunning && _healthyBuffer.elapsed < const Duration(seconds: 5);
            _segmentEvents?.send('ZELUNA_NET hls_dropped at_ms=$now '
                'ready=${read.settled} complete=${read.ended} opening=${read.opening} '
                'prefix_kib=$kib n=${track.demand} next=${track.following == target} '
                'input_age_ms=${read._qaLastMs < 0 ? -1 : read._qaNet.elapsedMilliseconds - read._qaLastMs} '
                'output_age_ms=${track.qaOutputMs < 0 ? -1 : now - track.qaOutputMs} '
                'stage_header=${read._qaStage} fresh180=${read._qaFresh180} '
                'direct180=${read._qaSafe180} reserve=$reserve manifest_only=$_manifestOnly');
          }
          _pending.remove(target);"""),
                ("    if (claimed) read.claim();", """    read._qaJump = segment.track!.jump;
    final dropped = segment.qaDrop;
    if (!opening && dropped != null) {
      segment.qaDrop = null;
      read._qaReopen = true;
      final now = _qaOpened.elapsedMilliseconds;
      _segmentEvents?.send('ZELUNA_NET hls_reopen at_ms=$now lag_ms=${now-dropped.at} '
          'n=${segment.track!.demand} demand=$claimed same_range=${dropped.ranged == (range != null)} '
          'same_run=${dropped.jump == segment.track!.jump} prefix_kib=${dropped.kib}');
    }
    if (claimed) read.claim();"""),
                ("    final response = await _read.transfer.client.send(hop);", """    if (hop.url != _get.url) _read._qaRedirect = true;
    final response = await _read.transfer.client.send(hop);"""),
                ("    read.claim(claimClock);\n    final out = request.response;", """    final qaReopened = read._qaReopen;
    read.claim(claimClock);
    final out = request.response;"""),
                ("    claimed = true;", """    if (!claimed) _qaClaimMs = _qaNet.elapsedMilliseconds;
    claimed = true;"""),
                ("      final response = await client.send(request).timeout(idle);",
                 """      final response = await client.send(request).timeout(idle);
      _qaHeadMs = _qaNet.elapsedMilliseconds;
      if (!opening && !openingFile && !claimed) {
        _qaStage = VerifiedVodManifests.canStageBody(response);
        final full = VerifiedMediaRange.parse(response);
        _qaFresh180 = _qaStage && VerifiedVodManifests.qaFresh180(response);
        _qaSafe180 = _qaFresh180 && !_qaRedirect && range == 'bytes=0-' &&
            segment.track?.singleRendition == true && _SegmentHops.unrestricted(response) &&
            _SegmentHops.matches(response.request, segment.uri, request.headers) &&
            !response.isRedirect &&
            response.statusCode == 206 && full != null && full.first == 0 &&
            full.last + 1 == full.total && full.total <= _completeLimit &&
            VerifiedVodManifests.isPlainResource(segment.uri, segment.headers);
      }"""),
                ("        if (reader.current.isEmpty) continue;",
                 """        if (reader.current.isEmpty) continue;
        _qaLastMs = _qaNet.elapsedMilliseconds;
        if (_qaByteMs < 0) _qaByteMs = _qaLastMs;"""),
                ("        _reportTransferError(resource, error);", """        final kind = switch(error) {
          http.ClientException() => 'http_client',
          HttpException() => 'http',
          SocketException() => 'socket',
          TimeoutException() => 'timeout',
          StateError() => 'state',
          _ => 'other',
        };
        _segmentEvents?.send('ZELUNA_NET hls_error n=$demand kind=$kind elapsed_ms=${qaDemand.elapsedMilliseconds}');
        _reportTransferError(resource, error);"""),
                ("    final demand = ++track.demand;", """    final demand = ++track.demand;
    track.qaOutputMs = -1;
    final qaDemand = Stopwatch()..start();
    final qaSlots = _pending.length;"""),
                ("    final wasReady = prepared?.settled;", """    final wasReady = prepared?.settled;
    final qaEmpty = prepared?.prefix.isEmpty == true;"""),
                ("      await out.addStream(\n", """      if (_readAhead && !_manifestOnly &&
          _privateLibraryOrigin == null && demand <= 12) {
        final body = response;
        final exact = body.request?.url == resource.uri &&
            body.request?.method == 'GET' && !body.isRedirect;
        final checked = VerifiedMediaRange.parse(body);
        final kind = body.headers['content-type']?.split(';').first.trim().toLowerCase();
        final mime = kind == 'video/mp2t' ? 'ts' : kind == 'application/octet-stream'
            ? 'bin' : kind == null ? 'missing' : 'other';
        final page = NativeMediaTransport._publicPageHeaders(
            resource.uri, resource.headers);
        final plain = page && VerifiedVodManifests.isPlainResource(resource.uri, {
          for (final e in resource.headers.entries)
            if (e.key.toLowerCase() != 'origin') e.key:e.value,
        });
        final stage = VerifiedVodManifests.canStageBody(body);
        final validated = checked != null;
        final tag = body.headers.containsKey('etag');
        final full = checked != null && checked.first == 0 && checked.last+1 == checked.total;
        final enough = (body.contentLength ?? 0) -
            read.prefix.fold<int>(0,(sum,b) => sum + b.length) >= 384 * 1024;
        final query = resource.uri.hasQuery;
        final single = track.singleRendition;
        final shape = hit.name;
        final vary = body.headers.containsKey('vary');
        final fresh = body.headers.containsKey('cache-control');
        final partial = body.statusCode == 206;
        final hop = body.request;
        final finalUri = hop?.url;
        final finalHeaders = {
          for (final e in (hop?.headers ?? const <String,String>{}).entries)
            if (!const {'range','accept-encoding'}.contains(e.key.toLowerCase())) e.key:e.value,
        };
        final finalValid = finalUri != null && hop?.method == 'GET' && !body.isRedirect;
        final finalPage = finalUri != null && NativeMediaTransport._publicPageHeaders(finalUri, finalHeaders);
        final finalPlain = finalUri != null && VerifiedVodManifests.isPlainResource(finalUri, {
          for (final e in finalHeaders.entries)
            if (!finalPage || e.key.toLowerCase() != 'origin') e.key:e.value,
        });
        final changed = finalUri != null && (resource.uri.host != finalUri.host || resource.uri.port != finalUri.port || resource.uri.scheme != finalUri.scheme);
        final sensitive = body.headers.containsKey('set-cookie');
        final noStore = RegExp('no-store|private',caseSensitive:false).hasMatch(body.headers['cache-control']??'');
        final varyOrigin = body.headers['vary']?.trim().toLowerCase() == 'origin';
        final varyEncoding = body.headers['vary']?.trim().toLowerCase() == 'accept-encoding';
        _segmentEvents?.send('ZELUNA_NET hls_demand n=$demand hit=$shape '
            'single=$single exact=$exact partial=$partial mime=$mime '
            'query=$query page=$page plain_page=$plain tag=$tag '
            'range_ok=$validated full=$full large_tail=$enough '
            'stage=$stage vary=$vary cache_header=$fresh '
            'hop_get=$finalValid hop_tls=${finalUri?.isScheme("https") == true} hop_query=${finalUri?.hasQuery == true} '
            'hop_page=$finalPage hop_public=$finalPlain hop_changed=$changed '
            'before=$qaSlots next=$following expired=${track.qaExpired} claim_ms=${read._qaClaimMs} '
            'prefix_kib=${read.prefix.fold<int>(0,(a,b) => a+b.length) ~/ 1024} '
            'hop_allowed=${_SegmentHops.unrestricted(body)} hop_trial=${read.comparisonEndpoint != null} '
            'hop_private=$noStore hop_sensitive=$sensitive vary_origin=$varyOrigin vary_encoding=$varyEncoding');
      }
      final qaWait = qaDemand.elapsedMilliseconds;
      final qaAfter = _pending.length;
      final qaPeers = _pending.keys.where((item) => item.track != track).length;
      final qaPrefix = <int>[];
      int qaK = 0;
      await out.addStream(
"""),
                ("          exhausted: read.ended,\n        ),\n      );\n      complete = true;",
                 """          exhausted: read.ended,
        ).map((bytes) {
          if (demand == track.demand && bytes.isNotEmpty) track.qaOutputMs = _qaOpened.elapsedMilliseconds;
          qaK += bytes.length;
          if (resource.qaClock != null && qaPrefix.length < 8192) {
            qaPrefix.addAll(bytes.take(8192 - qaPrefix.length));
          }
          return bytes;
        }),
      );
      if(resource.qaClock != null) {
        _segmentEvents?.send('ZELUNA_NET clock ${resource.qaClock} pts=${firstVideoPtsMillis(qaPrefix)} '
          'last=${resource.next==null} hit=${hit.name}');
      }
      if (_readAhead && (!_manifestOnly || qaReopened) && _privateLibraryOrigin == null && demand <= 40) {
        _segmentEvents?.send('ZELUNA_NET hls_queue n=$demand at_ms=${_qaOpened.elapsedMilliseconds} hit=${hit.name} '
            'next=$following empty=$qaEmpty protect=$protect retry=$retried '
            'before=$qaSlots after=$qaAfter peers=$qaPeers '
            'head_ms=${read._qaHeadMs} first_ms=${read._qaByteMs} age_ms=${read._qaNet.elapsedMilliseconds} '
            'after_drop=$qaReopened wait_ms=$qaWait total_ms=${qaDemand.elapsedMilliseconds} kib=${qaK ~/ 1024}');
      }
      complete = true;"""),
                ("      await read.transfer.finish(reusable: complete);", """      if (demand == track.demand) track.qaOutputMs = -1;
      await read.transfer.finish(reusable: complete);"""),
            ]
        elif name == "lib/src/player/video/native_media_transport_io.dart":
            # Report timings and protocol features only. Never record a locator,
            # a request header value, a provider identifier or any media bytes.
            patches = [
                # libmpv opens auxiliary HLS resources outside Dart. Route
                # those requests through a second public-only bridge in the
                # test copy, so its connections use the same bound sockets.
                # The production manifest-only bridge and all URL/header/
                # redirect checks stay intact. No bodies go to the QA log.
                ("          manifestOnlyRelay ||\n          const {'HLS', 'M3U8'}.contains(format.trim().toUpperCase()),",
                 """          manifestOnlyRelay ||
          (!fullRelay && _isHlsResource(uri, format)) ||
          const {'HLS', 'M3U8'}.contains(format.trim().toUpperCase()),"""),
                ("    final next = _nextOpening = _NextOpening(",
                 """    print('ZELUNA_NET opening staged=true hls=$hls');
    final next = _nextOpening = _NextOpening("""),
                ("      prepared = await next.worker;",
                 """      prepared = await next.worker;
      print('ZELUNA_NET opening adopted=${prepared!=null} hls=${next.vod!=null}');"""),
                ("    if (next != null) unawaited(next.cancel());",
                 """    if (next != null) print('ZELUNA_NET opening cancelled=true');
    if (next != null) unawaited(next.cancel());"""),
                ("class _Resource {", """class _Resource {\n  String? qaClock;\n  ({int at, int kib, bool ranged, int jump})? qaDrop;"""),
                ("        final current = _resources[registered]!;", """        final current = _resources[registered]!;
        if (sequence <= qaLengths.length && (sequence <= 2 ||
            sequence % 50 == 0 || sequence >= qaLengths.length - 30)) {
          current.qaClock = 'slot=$sequence of=${qaLengths.length} at=$qaClock';
        }
        if(sequence<=qaLengths.length) qaClock+=qaLengths[sequence-1];"""),
                ("class NativeMediaBridge {",
                 """class NativeMediaBridge {
  Future<NativeMediaBridge>? _physicalAux;
  Future<NativeMediaBridge> _openPhysicalAux(Uri base) async {
    final other = await NativeMediaBridge.start(base, publicHttpOnly:true);
    if (_disposed) {
      await other.dispose();
      throw StateError('QA session ended');
    }
    _segmentEvents?.send('ZELUNA_NET auxiliary_bound');
    return other;
  }
"""),
                ("_resources.clear();", """_resources.clear();
    final aux = _physicalAux;
    if (aux != null) {
      try { await (await aux).dispose(); } catch (_) {}
    }"""),
                ("    String child(String value, {required bool playlist, bool segment = false}) {",
                 """    final auxiliary = _manifestOnly &&
        (cleaned.contains('URI="') || !sequential && !cleaned.contains('#EXT-X-STREAM-INF:'))
        ? await (_physicalAux ??= _openPhysicalAux(base))
        : null;
    String child(String value, {required bool playlist, bool segment = false}) {"""),
                ("        _policy.ensureUriAllowed(target);\n        return target.toString();",
                 """        _policy.ensureUriAllowed(target);
        if (auxiliary == null || _disposed) throw StateError('Unbound auxiliary request');
        final safe = _childHeaders(base, target, headers);
        _policy.ensureHeadersAllowed(target, safe);
        final key = auxiliary._register(target, safe);
        return auxiliary._localPrefix + key;"""),
                # The native HTTP client is outside Dart's bound-socket
                # policy. Keep local files untouched. For direct HTTP media
                # reuse the existing full relay and its redirect/header checks
                # only in this measurement build, never in the stock control.
                ("    if (!fullRelay && !manifestOnlyRelay) {", """    if (!fullRelay && !manifestOnlyRelay && isHttp) {
      if (isDash || (!_isHlsResource(uri, format) &&
          format.trim().toLowerCase() != 'mp4' &&
          !uri.path.toLowerCase().endsWith('.mp4'))) {
        throw StateError('Cannot prove the physical path for this format');
      }
      print('ZELUNA_NET bound_relay hls=${_isHlsResource(uri,format)} '
          'origin=${_hasOriginOrSensitiveHeader(effectiveHeaders)}');
    }
    if (!fullRelay && !manifestOnlyRelay && !isHttp) {"""),
                ("final sequential = _readAhead && _supportsReadAhead(cleaned, base);",
                 """final sequential = _readAhead && _supportsReadAhead(cleaned, base);
    // Compare the advertised length, cleaned VOD, and the actual video
    // clock on a small sample. Emit only timing and count information.
    List<int> qaParts(String s) => RegExp(r'^#EXTINF:([0-9.]+)',multiLine:true)
        .allMatches(s).map((m)=>((double.tryParse(m[1]!)??0)*1000).round()).toList();
    final qaLengths=qaParts(cleaned);
    var qaClock=0;
    if(qaLengths.isNotEmpty) {
      final raw=qaParts(text);
      _segmentEvents?.send('ZELUNA_NET duration raw_ms=${raw.fold<int>(0,(i,j)=>i+j)} '
        'raw_n=${raw.length} pattern=${sha256.convert(utf8.encode(raw.join(",")))} distinct=${raw.toSet().length} clean_ms=${qaLengths.fold<int>(0,(i,j)=>i+j)} clean_n=${qaLengths.length} '
        'verified=$_verifiedBreaks discontinuities=${"#EXT-X-DISCONTINUITY".allMatches(cleaned).length}');
    }
    _segmentEvents?.send('ZELUNA_NET hls worker=$_readAhead relay=$_manifestOnly vod=${_verifiedVod != null} '
        'segments=$sequential master=${cleaned.contains("#EXT-X-STREAM-INF:")} '
        'key_tag=${cleaned.contains("#EXT-X-KEY:")} map_tag=${cleaned.contains("#EXT-X-MAP:")}');"""),
                ("  Future<NativeMediaBridge>? _physicalAux;", """  Future<NativeMediaBridge>? _physicalAux;
  final _qaOpened = Stopwatch()..start();
  int _qaSequence = 0;"""),
                ("var upstreamComplete = false;", """var upstreamComplete = false;
    final qaId = ++_qaSequence;
    final qaStart = _qaOpened.elapsedMilliseconds;
    int qaFirst = -1, qaBytes = 0, qaStep = 0;
    int qaMark = -1, qaPrior = 0, qaSamples = 0, qaNext = 65536;
    void qaRead(String state) {
      final now = _qaOpened.elapsedMilliseconds;
      final span = qaMark < 0 ? 0 : now - qaMark;
      final delta = qaBytes - qaPrior;
      qaMark = now;
      qaPrior = qaBytes;
      _segmentEvents?.send('ZELUNA_NET mp4_read id=$qaId at_ms=$now '
          'start_ms=$qaStart first_ms=$qaFirst kib=${qaBytes~/1024} handed=${continued != null} state=$state '
          'span_ms=$span delta_kib=${delta ~/ 1024} kib_s=${span < 250 ? -1 : delta * 1000 ~/ (span * 1024)}');
    }"""),
                ("            handoff: initial,", "            handoff: initial,\n            qaId: qaId,"),
                ("          final media = _streamPublicMedia(", """          qaFirst = _qaOpened.elapsedMilliseconds;
          int box(int offset) => prefix.length < offset+4 ? 0 :
              (prefix[offset]<<24) | (prefix[offset+1]<<16) | (prefix[offset+2]<<8) | prefix[offset+3];
          final tag = box(4);
          final kind = tag==0x66747970 ? 'ftyp' : tag==0x6d6f6f76 ? 'moov' :
              tag==0x6d646174 ? 'mdat' : 'other';
          final firstBox = box(0);
          final next = firstBox<8 || firstBox>48 ? 0 : box(firstBox+4);
          final nextKind = next==0x6d646174 ? 'mdat' : next==0x6d6f6f76 ? 'moov' :
              next==0x66726565 ? 'free' : 'other';
          var payload=0;
          if(tag==0x66747970) {
            for(int at=0;at<=248;){
              final size=box(at),id=box(at+4);
              if(size<8) break;
              if(id==0x6d646174){payload=at+8;break;}
              if(id!=0x66747970 && id!=0x66726565 && id!=0x77696465)break;
              at+=size;
            }
          }
          final start=continued?.offsets.payload ?? VerifiedMediaRange.parse(response)?.first;
          final tagHeader = response.headers['etag'];
          final proof = tagHeader == null ? 'none' : tagHeader.startsWith('W/') ? 'weak' :
              VerifiedMediaRange.parse(response) == null ? 'unusable' : 'strong';
          qaRead('$kind-$nextKind payload_offset=$payload seek_first=${start!=null && start>=0 && start<=4096?start:"other"} '
              'stageable=${VerifiedVodManifests.canStageBody(response)} proof=$proof '
              'length_known=${response.contentLength != null} index_kib=${kind == "moov" ? firstBox ~/ 1024 : -1} '
              'index_watched=$watchingIndex length_match=${kind == "moov" && response.contentLength == firstBox}');
          final media = _streamPublicMedia("""),
                ("          );\n          await request.response.addStream(\n            !redirected", """          ).map((chunk) {
            qaBytes += chunk.length;
            if (qaStep<4 && qaBytes >= (65536 << (2*qaStep))) {
              ++qaStep;
              qaRead('reading');
            } else if (qaSamples < 8 && qaBytes >= qaNext) {
              qaNext = qaBytes + 65536;
              if (_qaOpened.elapsedMilliseconds - qaMark >= (qaSamples < 2 ? 5000 : 20000)) {
                ++qaSamples;
                qaRead('sample');
              }
            }
            return chunk;
          });
          await request.response.addStream(
            !redirected"""),
                ("        initial!.ready = true;",
                 """        qaRead('parked');
        initial!.ready = true;"""),
                ("      await transfer.finish(reusable: upstreamComplete);",
                 """      if (_recoverPublicMp4) {
        qaRead(upstreamComplete ? 'done' : transfer.cancelled ? 'closed' : 'aborted');
      }
      await transfer.finish(reusable: upstreamComplete);"""),
                ("late http.StreamedResponse response;\n      var redirected = false;",
                 "final qaElapsed = Stopwatch()..start();\n      late http.StreamedResponse response;\n      var redirected = false;"),
                ("final reader = transfer.reader!;\n      request.response.headers.set('cache-control', 'no-store');",
                 """final reader = transfer.reader!;
      if (_recoverPublicMp4 || resource.playlist) {
        final part = VerifiedMediaRange.parse(response);
        final kind = (range == null || range == 'bytes=0-') ? 'head'
            : (response.contentLength ?? 10000000) < 2097152 ? 'small' : 'seek';
        _segmentEvents?.send('ZELUNA_NET time_ms=${qaElapsed.elapsedMilliseconds} status=${response.statusCode} '
            'root=$rootRead mp4=$_recoverPublicMp4 shape=$kind handed=${continued != null} validated=${part != null} '
            'zero_range=${range == "bytes=0-"} encoding_vary=${response.headers["vary"]?.toLowerCase().trim() == "accept-encoding"} '
            'origin_vary=${response.headers["vary"]?.toLowerCase().trim() == "origin"} '
            'indexable=${_Mp4Index.eligible(response, target)} redirect=$redirected '
            'plain=${!redirected && VerifiedVodManifests.isPlainResource(target, resource.headers)} '
            'compressed=${response.headers.containsKey("content-encoding")} '
            'anonymous=${!response.headers.containsKey("www-authenticate")} '
            'limited=${response.headers.containsKey("cache-control")} expires=${response.headers.containsKey("expires")} '
            'max_age=${RegExp(r"(?:^|,) *max-age=\\d+",caseSensitive:false).hasMatch(response.headers["cache-control"] ?? "")} '
            'date=${response.headers.containsKey("date")} age=${response.headers.containsKey("age")} '
            'revalidate=${(response.headers["cache-control"] ?? "").toLowerCase().contains("no-cache")} '
            'query=${target.hasQuery} vary=${response.headers.containsKey("vary")} '
            'sensitive=${response.headers.containsKey("set-cookie")} '
            'no_store=${RegExp("no-store|private",caseSensitive: false).hasMatch(response.headers["cache-control"] ?? "")}');
      }
      request.response.headers.set('cache-control', 'no-store');"""),
            ]
        if patches:
            data = blob.decode("utf-8").replace("\r\n", "\n")
            for old, new in patches:
                if data.count(old) != 1:
                    raise RuntimeError(f"Review adapter hook for {name} ({old[:30]})")
                data = data.replace(old, new)
            blob = data.encode("utf-8")
        elif name == "tool/windows_physical_network.dart":
            name = "lib/src/core/network/physical_qa.dart"
        dest = OUT / name
        if dest.resolve() != dest:
            raise RuntimeError("Unexpected output link")
        dest.parent.mkdir(parents=True, exist_ok=True)
        if not dest.exists() or dest.read_bytes() != blob:
            dest.write_bytes(blob)
    # Reuse the same local native plugin archives as the main Windows build.
    for archive in (ROOT / "build/windows/x64").glob("*.7z"):
        target = OUT / archive.relative_to(ROOT)
        if not target.exists():
            target.parent.mkdir(exist_ok=True, parents=True)
            shutil.copyfile(archive, target)
    stamp = json.dumps(hashes, indent=2, sort_keys=True)
    STAMP.write_text(stamp, encoding="utf-8")
    print("Source manifest", hashlib.sha256(stamp.encode("utf-8")).hexdigest())



def _mp4_relay_patches() -> list[tuple[str, str]]:
    """Observe existing decisions. Only an approved segment hop uses id zero."""
    return [
        ("extension _PublicMediaRelay", """final class _QaFileTrial {
  _QaFileTrial(this.start, this.sent);
  final int start, sent;
  int head = -1, done = -1, pulled = 0, gain = 0;
  String reason = 'active_ahead';
}

extension _PublicMediaRelay"""),
        ("    Stopwatch? fileWait,", "    Stopwatch? fileWait,\n    _QaFileTrial? qa,"),
        ("if (range == null) return null;", """if (range == null) {
      qa?.reason = 'no_range';
      return null;
    }"""),
        ("      final reader = trial.reader", """      qa?.head = elapsed.elapsedMilliseconds;
      final reader = trial.reader"""),
        ("        _backoff.record(endpoint, failure,", """        qa?.reason = 'denied';
        _backoff.record(endpoint, failure,"""),
        ("!_SegmentHops.unrestricted(tail))) {", """!_SegmentHops.unrestricted(tail))) {
        qa?.reason = tail.request?.url != endpoint ? 'different_target' :
            tail.statusCode != 206 ? 'not_partial' : 'range_or_entity';"""),
        ("!await reader.moveNext().timeout(left)) {", """!await reader.moveNext().timeout(left)) {
          qa?.reason = left <= Duration.zero ? 'deadline' : 'incomplete';"""),
        ("        if (now > deadline || _hasPlaybackReserve) return null;", """        if (now > deadline || _hasPlaybackReserve) {
          qa?.reason = _hasPlaybackReserve ? 'buffered' : 'deadline';
          return null;
        }"""),
        ("          required = min(size + size ~/ 2, tail.contentLength!);", """          qa?.reason = 'third_sample';
          required = min(size + size ~/ 2, tail.contentLength!);"""),
        ("        // A moving file reader", """        qa?.pulled = burst.length + reader.current.length;
        // A moving file reader"""),
        ("fileWait.elapsed < _stall) {", """fileWait.elapsed < _stall) {
            qa?.reason = !admitted ? 'late_ineligible' :
                _hasPlaybackReserve ? 'buffered' : 'late_moving';"""),
        ("size + 512 * 1024) {", "size + 512 * 1024) {\n          qa?.reason = 'oversize';"),
        ("if (tooLate || !_backoff.canPrefetch(target)) {", """if (tooLate || !_backoff.canPrefetch(target)) {
        qa?.reason = tooLate ? 'deadline' : 'backoff';"""),
        ("    } catch (_) {\n      // This optional comparison", """    } catch (error) {
      qa?.reason = error is TimeoutException ? 'timeout' : 'read_error';
      // This optional comparison"""),
        ("      return null;\n    }\n  }\n\n  // Count demand", """      return null;
    } finally {
      qa?.done = elapsed.elapsedMilliseconds;
    }
  }

  // Count demand"""),
        ("    bool compareFile = false,", "    bool compareFile = false,\n    int qaId = 0,"),
        ("    final waiting = window", """    var qaSkips = 0;
    if (qaId != 0) {
      final gate = expected == null ? 'unverified' : !compareFile ? 'request' :
          window == null ? 'small_file' :
          !window.canCompare(response.contentLength! - sent) ? 'short_range' : 'eligible';
      _segmentEvents?.send('ZELUNA_NET mp4_window id=$qaId gate=$gate '
          'at_ms=${_qaOpened.elapsedMilliseconds} handoff=${handoffOffset > 0}');
      var samples = 0;
      window?.qaSample = (ms, bytes, slow) {
        ++samples;
        if (!slow && samples > 2 && samples % 8 != 0) return;
        _segmentEvents?.send('ZELUNA_NET mp4_window id=$qaId n=$samples '
            'at_ms=${_qaOpened.elapsedMilliseconds} wait_ms=$ms kib=${bytes ~/ 1024} '
            'kib_s=${bytes * 1000 ~/ (ms * 1024)} slow=$slow');
      };
    }
    final waiting = window"""),
        ("          if (trial == null) {", """          final qaType = comparisonEndpoint == null ? 'mp4_trial' : 'hls_trial';
          final cause = !compare || qaId == 0 && comparisonEndpoint == null ? null :
              outstanding == null ? 'slow' : opening ? 'handoff_idle' : 'idle';
          if (trial == null) {
            if (cause != null && ++qaSkips == 1) {
              final reason = _disposed || transfer.cancelled ? 'closed' :
                  _pausePrefetch ? 'paused' : !_backoff.canPrefetch(target) ? 'backoff' :
                  _transfers.length >= NativeMediaBridge.maxConcurrentRequests ? 'capacity' : 'cooldown';
              _segmentEvents?.send('ZELUNA_NET $qaType id=$qaId event=skip cause=$cause reason=$reason '
                  'at_ms=${_qaOpened.elapsedMilliseconds} kib=${sent ~/ 1024}');
            }"""),
        ("            compare = false;\n            try {", """            final qa = cause == null ? null : _QaFileTrial(_qaOpened.elapsedMilliseconds, sent);
            if (qa != null) {
              _segmentEvents?.send('ZELUNA_NET $qaType id=$qaId event=start cause=$cause '
                  'at_ms=${qa.start} kib=${sent ~/ 1024} skipped=$qaSkips');
            }
            compare = false;
            try {"""),
        ("                fileWait: fileWait,", "                fileWait: fileWait,\n                qa: qa,"),
        ("                  final tail = FileReadComparison.remainder(", """                  final qaLead = winner.bytes.length - overlap.length;
                  final tail = FileReadComparison.remainder("""),
        ("                  if (tail != null && budget.claim(sent)) {", """                  qa?.reason = tail != null ? 'resume_budget' :
                      qaLead < FileReadComparison.minimumLead ? 'lead' : 'overlap';
                  if (tail != null && budget.claim(sent)) {"""),
        ("                    sent += tail.length;", """                    sent += tail.length;
                    qa?.gain = tail.length;
                    qa?.reason = winner.rescue ? 'rescue' : 'faster';"""),
        ("                }\n                if (winner is! bool) retire();\n                if (!(winner is bool", """                } else if (winner is _ReadTrial) {
                  qa?.reason = trial.cancelled ? 'closed' : 'backoff';
                }
                if (winner is! bool) retire();
                if (!(winner is bool"""),
        ("            } finally {\n              retire();", """            } finally {
              if (qa != null) {
                final closed = _disposed || transfer.cancelled;
                final result = qa.gain > 0 ? 'trial' : closed ? 'closed' : 'active';
                _segmentEvents?.send('ZELUNA_NET $qaType id=$qaId event=end winner=$result '
                    'reason=${closed && qa.gain == 0 ? "closed" : qa.reason} '
                    'at_ms=${_qaOpened.elapsedMilliseconds} head_ms=${qa.head} trial_ms=${qa.done} '
                    'elapsed_ms=${_qaOpened.elapsedMilliseconds - qa.start} '
                    'active_kib=${(sent - qa.sent - qa.gain) ~/ 1024} '
                    'trial_kib=${qa.pulled ~/ 1024} gained_kib=${qa.gain ~/ 1024}');
              }
              retire();"""),
    ]


if __name__ == "__main__":
    prepare()
