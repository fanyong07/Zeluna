import 'package:flutter/painting.dart';

typedef PosterImageProvider = NetworkImage;

ImageProvider<Object> createPosterImageProvider(
  String url, {
  required bool allowHtmlFallback,
}) => NetworkImage(
  url,
  webHtmlElementStrategy: allowHtmlFallback
      ? WebHtmlElementStrategy.fallback
      : WebHtmlElementStrategy.never,
);
