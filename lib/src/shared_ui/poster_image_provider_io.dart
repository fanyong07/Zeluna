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
final _cache = PosterByteCache(
  client: _client,
  root: getApplicationCacheDirectory,
  memoryLimit: 24 * 1024 * 1024,
);

ImageProvider<Object> createPosterImageProvider(
  String url, {
  required bool allowHtmlFallback,
}) {
  final uri = Uri.tryParse(url);
  return uri != null && _publicArtwork(uri)
      ? PosterImageProvider(url)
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
  const PosterImageProvider(this.url);
  final String url;
  @override
  Future<PosterImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);
  @override
  ImageStreamCompleter loadImage(
    PosterImageProvider key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(codec: _load(decode), scale: 1);
  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    try {
      final bytes = await _cache.load(url);
      try {
        return await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
      } catch (_) {
        await _cache.invalidate(url);
        rethrow;
      }
    } catch (_) {
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(this));
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is PosterImageProvider && other.url == url;
  @override
  int get hashCode => url.hashCode;
}
