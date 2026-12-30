import 'package:flutter/painting.dart';

typedef PosterImageProvider = NetworkImage;

ImageProvider<Object> createPosterImageProvider(
  String url, {
  required bool allowHtmlFallback,
  bool anime = false,
}) => NetworkImage(
  url,
  webHtmlElementStrategy: allowHtmlFallback
      ? WebHtmlElementStrategy.fallback
      : WebHtmlElementStrategy.never,
);

bool get visiblePostersBusy => false;
bool canWarmAnimePoster(String url) => false;
Future<void> warmAnimePoster(String url) async {}
void trackAnimeCover(ImageProvider<Object> image, String url) {}
Future<({int count, int bytes})> animeCoverUsage() async =>
    (count: 0, bytes: 0);
Future<void> clearAnimeCovers() async {}
