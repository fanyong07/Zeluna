import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:http/io_client.dart';
import 'package:path_provider/path_provider.dart';

import '../domain/anime_models.dart';
import 'poster_byte_cache.dart';

// Use the platform HTTP client just like NetworkImage. In particular, do
// not force DIRECT, replace DNS, or reject normal image CDN redirects.
final _client = IOClient(
  HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..maxConnectionsPerHost = 8,
);
final _memory = PosterMemory(24 * 1024 * 1024);
final _cache = PosterByteCache(
  client: _client,
  root: getApplicationCacheDirectory,
  memory: _memory,
);
final _animeCache = PosterByteCache(
  client: _client,
  root: getApplicationCacheDirectory,
  memory: _memory,
  anime: true,
  entryLimit: const int.fromEnvironment(
    'ZELUNA_ANIME_COVERS',
    defaultValue: 2500,
  ).clamp(2000, 3000),
  byteLimit:
      const int.fromEnvironment(
        'ZELUNA_ANIME_COVER_MB',
        defaultValue: 250,
      ).clamp(200, 300) *
      1000000,
);

final _decoded = <Object, String>{};
int _visibleLoads = 0;
bool get visiblePostersBusy => _visibleLoads > 0 || _cache.busy;
Future<({int count, int bytes})> animeCoverUsage() => _animeCache.usage();

Future<void> clearAnimeCovers() async {
  for (final key in _decoded.keys.toList()) {
    PaintingBinding.instance.imageCache.evict(key);
  }
  _decoded.clear();
  await _animeCache.clearAnimeCovers();
}

/// Evict only our own resize keys. Decoded images must not bypass an expired
/// HTTP lifetime, and clearing covers must not clear unrelated Flutter images.
void trackAnimeCover(ImageProvider<Object> image, String url) {
  image.obtainKey(ImageConfiguration.empty).then((key) {
    final cache = PaintingBinding.instance.imageCache;
    if (!_animeCache.fresh(url) && cache.statusForKey(key).keepAlive) {
      cache.evict(key);
    }
    _decoded.remove(key);
    _decoded[key] = url;
    if (_decoded.length > 512) {
      final oldest = _decoded.keys.first;
      _decoded.remove(oldest);
      cache.evict(oldest, includeLive: false);
    }
  });
}

bool canWarmAnimePoster(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !_publicArtwork(uri)) return false;
  final original = _publicCdn(uri)
      ? uri
      : Uri.tryParse(uri.queryParameters['url'] ?? '');
  if (original == null) return false;
  return switch (original.host) {
    'lain.bgm.tv' => RegExp(
      r'^/(?:r/\d+/)?pic/cover/[lcmsg]/',
    ).hasMatch(original.path),
    'api.bgm.tv' => true,
    's4.anilist.co' =>
      original.path.contains('/anime/cover/') ||
          original.path.contains('/anime/banner/'),
    'media.kitsu.app' => original.path.startsWith('/anime/'),
    'image.tmdb.org' => original.path.startsWith('/t/p/'),
    _ => false,
  };
}

Future<void> warmAnimePoster(String url) async {
  if (canWarmAnimePoster(url)) await _animeCache.load(url);
}

ImageProvider<Object> createPosterImageProvider(
  String url, {
  required bool allowHtmlFallback,
  bool anime = false,
}) {
  final uri = Uri.tryParse(url);
  return uri != null && (anime ? canWarmAnimePoster(url) : _publicArtwork(uri))
      ? PosterImageProvider(url, anime: anime)
      : NetworkImage(url);
}

bool _publicArtwork(Uri uri) {
  if (uri.host.isEmpty ||
      uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      uri.port != 443) {
    return false;
  }
  final base = Uri.tryParse(defaultPlaybackBackendEndpoint);
  if (base != null &&
      base.scheme == 'https' &&
      base.host.isNotEmpty &&
      uri.origin == base.origin &&
      uri.path ==
          '${base.path.replaceFirst(RegExp(r'/+$'), '')}/api/v3/catalog/image') {
    if (uri.queryParametersAll.length != 1 ||
        uri.queryParametersAll['url']?.length != 1) {
      return false;
    }
    final upstream = Uri.tryParse(uri.queryParameters['url']!);
    return upstream != null && _publicCdn(upstream);
  }
  return _publicCdn(uri);
}

bool _publicCdn(Uri uri) =>
    uri.scheme == 'https' &&
    uri.port == 443 &&
    uri.userInfo.isEmpty &&
    !uri.hasFragment &&
    ((!uri.hasQuery &&
            const {
              'lain.bgm.tv',
              'image.tmdb.org',
              'static.tvmaze.com',
              'images.metahub.space',
              's4.anilist.co',
              'media.kitsu.app',
            }.contains(uri.host)) ||
        (uri.host == 'api.bgm.tv' &&
            RegExp(r'^/v0/subjects/\d+/image$').hasMatch(uri.path) &&
            uri.query == 'type=common'));

class PosterImageProvider extends ImageProvider<PosterImageProvider> {
  const PosterImageProvider(this.url, {this.anime = false});
  final String url;
  final bool anime;
  @override
  Future<PosterImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);
  @override
  ImageStreamCompleter loadImage(
    PosterImageProvider key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(codec: _load(decode), scale: 1);
  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    final store = anime ? _animeCache : _cache;
    if (anime) _visibleLoads++;
    try {
      final bytes = await store.load(url);
      try {
        return await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
      } catch (_) {
        await store.invalidate(url);
        rethrow;
      }
    } catch (_) {
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(this));
      rethrow;
    } finally {
      if (anime) _visibleLoads--;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is PosterImageProvider && other.url == url && other.anime == anime;
  @override
  int get hashCode => Object.hash(url, anime);
}
