import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../domain/anime_models.dart';
import 'app_design.dart';
import 'poster_image_provider.dart';

/// Whether a subject's rating deserves pixels. Backend fallbacks emit a
/// uniform 10.0 with no vote count; those placeholders stay hidden.
bool shouldShowPosterRating({double? score, int? ratingTotal}) {
  if (score == null || score <= 0 || score > 10) return false;
  if (score >= 10 && (ratingTotal == null || ratingTotal <= 0)) return false;
  return true;
}

class PosterCard extends StatefulWidget {
  const PosterCard({
    super.key,
    required this.subject,
    required this.onTap,
    this.trailing,
    this.badge,
    this.landscape = false,
  });

  final AnimeSubject subject;
  final VoidCallback onTap;
  final Widget? trailing;
  final String? badge;
  final bool landscape;

  @override
  State<PosterCard> createState() => _PosterCardState();
}

class _PosterCardState extends State<PosterCard> {
  bool _hovered = false;
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed == value || !mounted) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final duration = reduceMotion ? Duration.zero : AppMotion.standard;
    final scaleDuration = reduceMotion
        ? Duration.zero
        : _pressed
        ? AppMotion.quick
        : AppMotion.standard;
    final status = widget.badge ?? widget.subject.status;
    final hasRating = shouldShowPosterRating(
      score: widget.subject.ratingScore,
      ratingTotal: widget.subject.ratingTotal,
    );

    return Semantics(
      button: true,
      label: '查看${widget.subject.title}',
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        cursor: SystemMouseCursors.click,
        child: Listener(
          onPointerDown: (_) => _setPressed(true),
          onPointerUp: (_) => _setPressed(false),
          onPointerCancel: (_) => _setPressed(false),
          child: AnimatedScale(
            scale: _pressed
                ? 0.97
                : _hovered
                ? 1.018
                : 1,
            duration: scaleDuration,
            curve: Curves.easeOutCubic,
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: widget.onTap,
                borderRadius: BorderRadius.circular(AppRadius.md),
                hoverColor: Colors.transparent,
                splashColor: scheme.primary.withValues(alpha: 0.14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: AnimatedContainer(
                        duration: duration,
                        curve: Curves.easeOutCubic,
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          border: Border.all(
                            color: _hovered || _pressed
                                ? scheme.primary.withValues(alpha: 0.72)
                                : scheme.outlineVariant.withValues(alpha: 0.45),
                            width: _hovered || _pressed ? 1.2 : 0.6,
                          ),
                          boxShadow: _hovered ? AppShadows.posterHover : null,
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(
                            AppRadius.sm - 0.6,
                          ),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              if (widget.landscape)
                                _PosterCardBackdropArt(
                                  bannerUrl: widget.subject.bannerUrl,
                                  posterUrl: widget.subject.coverUrl,
                                  title: widget.subject.title,
                                )
                              else
                                PosterArt(
                                  coverUrl: widget.subject.coverUrl,
                                  title: widget.subject.title,
                                ),
                              const DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: AppGradients.mediaScrim,
                                ),
                              ),
                              if (status.trim().isNotEmpty)
                                Positioned(
                                  left: 6,
                                  top: 6,
                                  right: 6,
                                  child: Align(
                                    alignment: Alignment.topRight,
                                    child: _MediaPill(text: status),
                                  ),
                                ),
                              if (hasRating)
                                Positioned(
                                  right: 6,
                                  bottom: 6,
                                  child: _RatingPill(
                                    score: widget.subject.ratingScore!,
                                  ),
                                ),
                              if (_hovered)
                                const Positioned.fill(
                                  child: Center(child: _HoverPlayButton()),
                                ),
                              // Foreground ink surface so touch ripples remain
                              // visible above opaque poster artwork on Android.
                              Positioned.fill(
                                child: Material(
                                  type: MaterialType.transparency,
                                  child: InkWell(
                                    key: const ValueKey('posterCardInk'),
                                    onTap: widget.onTap,
                                    hoverColor: Colors.transparent,
                                    splashColor: scheme.primary.withValues(
                                      alpha: 0.24,
                                    ),
                                    highlightColor: scheme.primary.withValues(
                                      alpha: 0.10,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(2, 6, 2, 1),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              Expanded(
                                child: Text(
                                  widget.subject.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.labelLarge
                                      ?.copyWith(
                                        color: _hovered
                                            ? scheme.primary
                                            : scheme.onSurface,
                                        fontWeight: FontWeight.w700,
                                        fontSize: 12.5,
                                        height: 1.25,
                                      ),
                                ),
                              ),
                              if (widget.trailing != null) ...[
                                const SizedBox(width: 2),
                                widget.trailing!,
                              ],
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            widget.subject.subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  fontWeight: FontWeight.w400,
                                  fontSize: 11,
                                  height: 1.2,
                                ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Artwork uses the selected catalog backend; video traffic is never relayed.
class PosterNetworkScope extends InheritedWidget {
  const PosterNetworkScope({
    super.key,
    required this.catalogBase,
    required super.child,
  });
  final Uri? catalogBase;
  static Uri? catalogBaseOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<PosterNetworkScope>()
      ?.catalogBase;
  @override
  bool updateShouldNotify(PosterNetworkScope oldWidget) =>
      catalogBase != oldWidget.catalogBase;
}

class PosterArt extends StatelessWidget {
  const PosterArt({
    super.key,
    required this.coverUrl,
    required this.title,
    this.fallbackCoverUrl,
    this.fit = BoxFit.cover,
    this.alignment = Alignment.center,
    this.allowHtmlFallback = true,
  });

  final String? coverUrl;
  final String? fallbackCoverUrl;
  final String title;
  final BoxFit fit;
  final AlignmentGeometry alignment;
  final bool allowHtmlFallback;

  @override
  Widget build(BuildContext context) {
    final fallbackColor = _fallbackColor(coverUrl, title);
    final primaryUrl = coverUrl?.trim() ?? '';
    final secondaryUrl = fallbackCoverUrl?.trim() ?? '';
    final url = _isNetworkUrl(primaryUrl) ? primaryUrl : secondaryUrl;
    if (_isNetworkUrl(url)) {
      return LayoutBuilder(
        builder: (context, constraints) {
          final pixelRatio = MediaQuery.devicePixelRatioOf(context);
          final cacheWidth = _decodeDimension(
            constraints.hasBoundedWidth ? constraints.maxWidth : null,
            pixelRatio,
          );
          // Specifying both decode dimensions stretches the bitmap before
          // BoxFit gets a chance to crop it. One bound preserves source ratio.
          final cacheHeight = cacheWidth == null
              ? _decodeDimension(
                  constraints.hasBoundedHeight ? constraints.maxHeight : null,
                  pixelRatio,
                )
              : null;
          final candidates = posterImageCandidates(
            url,
            targetPixelWidth: cacheWidth,
            webProxyBase: kIsWeb ? Uri.base : null,
            catalogProxyBase: PosterNetworkScope.catalogBaseOf(context),
            fallbackValues:
                _isNetworkUrl(primaryUrl) &&
                    _isNetworkUrl(secondaryUrl) &&
                    primaryUrl != secondaryUrl
                ? [secondaryUrl]
                : const [],
          );
          return _RetryingNetworkImage(
            urls: candidates,
            fit: fit,
            alignment: alignment,
            cacheWidth: cacheWidth,
            cacheHeight: cacheHeight,
            allowHtmlFallback: allowHtmlFallback,
            fallbackColor: fallbackColor,
            title: title,
          );
        },
      );
    }
    return PosterPlaceholder(color: fallbackColor, title: title);
  }
}

class _PosterCardBackdropArt extends StatelessWidget {
  const _PosterCardBackdropArt({
    required this.bannerUrl,
    required this.posterUrl,
    required this.title,
  });

  final String? bannerUrl;
  final String? posterUrl;
  final String title;

  @override
  Widget build(BuildContext context) {
    final banner = bannerUrl?.trim() ?? '';
    final poster = posterUrl?.trim() ?? '';
    return PosterArt(
      coverUrl: _isNetworkUrl(banner) ? banner : null,
      fallbackCoverUrl: _isNetworkUrl(poster) ? poster : null,
      title: title,
      allowHtmlFallback: false,
    );
  }
}

class BackdropArt extends StatelessWidget {
  const BackdropArt({
    super.key,
    required this.bannerUrl,
    required this.posterUrl,
    required this.title,
  });

  final String? bannerUrl;
  final String? posterUrl;
  final String title;

  @override
  Widget build(BuildContext context) {
    final banner = bannerUrl?.trim() ?? '';
    if (_isNetworkUrl(banner)) {
      return PosterArt(
        coverUrl: banner,
        fallbackCoverUrl: _isNetworkUrl(posterUrl?.trim() ?? '')
            ? posterUrl!.trim()
            : null,
        title: title,
        allowHtmlFallback: false,
      );
    }
    final poster = posterUrl?.trim() ?? '';
    if (!_isNetworkUrl(poster)) {
      return PosterArt(coverUrl: null, title: title);
    }
    final isMobile =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS);
    return Stack(
      fit: StackFit.expand,
      children: [
        if (isMobile)
          Transform.scale(
            scale: 1.08,
            child: PosterArt(
              coverUrl: poster,
              title: title,
              allowHtmlFallback: false,
            ),
          )
        else
          ImageFiltered(
            imageFilter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
            child: Transform.scale(
              scale: 1.16,
              child: PosterArt(
                coverUrl: poster,
                title: title,
                allowHtmlFallback: false,
              ),
            ),
          ),
        ColoredBox(
          color: isMobile ? const Color(0xA6000000) : const Color(0x70000000),
        ),
        Center(
          child: FractionallySizedBox(
            widthFactor: 0.72,
            heightFactor: 0.86,
            child: PosterArt(
              coverUrl: poster,
              title: title,
              fit: BoxFit.contain,
              allowHtmlFallback: false,
            ),
          ),
        ),
      ],
    );
  }
}

class _RetryingNetworkImage extends StatefulWidget {
  const _RetryingNetworkImage({
    required this.urls,
    required this.fit,
    required this.alignment,
    required this.cacheWidth,
    required this.cacheHeight,
    required this.allowHtmlFallback,
    required this.fallbackColor,
    required this.title,
  });

  final List<String> urls;
  final BoxFit fit;
  final AlignmentGeometry alignment;
  final int? cacheWidth;
  final int? cacheHeight;
  final bool allowHtmlFallback;
  final Color fallbackColor;
  final String title;

  @override
  State<_RetryingNetworkImage> createState() => _RetryingNetworkImageState();
}

class _RetryingNetworkImageState extends State<_RetryingNetworkImage> {
  var _index = 0;
  var _advanceScheduled = false;

  @override
  void didUpdateWidget(covariant _RetryingNetworkImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.urls, widget.urls)) {
      _index = 0;
      _advanceScheduled = false;
    }
  }

  void _tryNext(String failedUrl) {
    if (_advanceScheduled || _index >= widget.urls.length - 1) return;
    _advanceScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final currentUrl = widget.urls[_index];
      setState(() {
        if (currentUrl == failedUrl && _index < widget.urls.length - 1) {
          _index++;
        }
        _advanceScheduled = false;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.urls.isEmpty) {
      return PosterPlaceholder(
        color: widget.fallbackColor,
        title: widget.title,
      );
    }
    final safeIndex = _index.clamp(0, widget.urls.length - 1);
    final url = widget.urls[safeIndex];
    final hasFallback = safeIndex < widget.urls.length - 1;
    return Image(
      image: ResizeImage.resizeIfNeeded(
        widget.cacheWidth,
        widget.cacheHeight,
        createPosterImageProvider(
          url,
          allowHtmlFallback: widget.allowHtmlFallback,
        ),
      ),
      key: ValueKey(url),
      fit: widget.fit,
      alignment: widget.alignment,
      filterQuality: FilterQuality.low,
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
        if (wasSynchronouslyLoaded) return child;
        if (frame == null) {
          return PosterPlaceholder(
            color: widget.fallbackColor,
            title: widget.title,
            loading: true,
          );
        }
        if (MediaQuery.disableAnimationsOf(context)) return child;
        return TweenAnimationBuilder<double>(
          tween: Tween(begin: 0, end: 1),
          duration: AppMotion.standard,
          curve: Curves.easeOut,
          child: child,
          builder: (context, opacity, child) =>
              Opacity(opacity: opacity, child: child),
        );
      },
      errorBuilder: (context, error, stackTrace) {
        if (hasFallback) _tryNext(url);
        return PosterPlaceholder(
          color: widget.fallbackColor,
          title: widget.title,
          loading: hasFallback,
        );
      },
    );
  }
}

class PosterPlaceholder extends StatelessWidget {
  const PosterPlaceholder({
    super.key,
    required this.color,
    required this.title,
    this.loading = false,
  });

  final Color color;
  final String title;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color.alphaBlend(
              color.withValues(alpha: 0.52),
              scheme.surfaceContainer,
            ),
            scheme.surfaceContainerLowest,
          ],
        ),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final shortest = constraints.biggest.shortestSide;
          if (!shortest.isFinite || shortest <= 10) {
            return const SizedBox.shrink();
          }
          if (loading) {
            return Center(
              child: Icon(
                Icons.image_outlined,
                size: (shortest * 0.28).clamp(14.0, 26.0),
                color: Colors.white.withValues(alpha: 0.62),
              ),
            );
          }

          final showTitle =
              constraints.maxHeight >= 82 && constraints.maxWidth >= 72;
          final iconSize = (shortest * 0.30).clamp(14.0, 28.0);
          if (!showTitle) {
            return Center(
              child: Icon(
                Icons.movie_filter_rounded,
                size: iconSize,
                color: Colors.white.withValues(alpha: 0.68),
              ),
            );
          }
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.movie_filter_rounded,
                    size: iconSize,
                    color: Colors.white.withValues(alpha: 0.78),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.w800,
                        height: 1.25,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _HoverPlayButton extends StatelessWidget {
  const _HoverPlayButton();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: 0.94),
        shape: BoxShape.circle,
        boxShadow: AppShadows.elevated,
      ),
      child: SizedBox.square(
        dimension: 44,
        child: Icon(
          Icons.play_arrow_rounded,
          color: scheme.onPrimary,
          size: 28,
        ),
      ),
    );
  }
}

class _MediaPill extends StatelessWidget {
  const _MediaPill({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final ongoing = text.contains('连载') || text.contains('更新');
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xCC0D0D10),
        borderRadius: BorderRadius.circular(AppRadius.xs),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2.5),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (ongoing) ...[
              Container(
                width: 5,
                height: 5,
                decoration: BoxDecoration(
                  color:
                      Theme.of(context).colorScheme.primary == AppColors.primary
                      ? AppColors.success
                      : Theme.of(context).colorScheme.primary,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 4),
            ],
            Flexible(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                  fontSize: 10,
                  height: 1.2,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RatingPill extends StatelessWidget {
  const _RatingPill({required this.score});

  final double score;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xCC0D0D10),
        borderRadius: BorderRadius.circular(AppRadius.xs),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 2.5),
        child: Text(
          '★ ${score.toStringAsFixed(1)}',
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: AppColors.gold,
            fontWeight: FontWeight.w700,
            fontSize: 10.5,
            height: 1.2,
            letterSpacing: 0,
          ),
        ),
      ),
    );
  }
}

bool _isNetworkUrl(String value) =>
    value.startsWith('http://') || value.startsWith('https://');

int? _decodeDimension(double? logicalPixels, double pixelRatio) {
  if (logicalPixels == null ||
      !logicalPixels.isFinite ||
      logicalPixels <= 0 ||
      !pixelRatio.isFinite ||
      pixelRatio <= 0) {
    return null;
  }
  return (logicalPixels * pixelRatio).ceil().clamp(1, 2048);
}

@visibleForTesting
List<String> posterImageCandidates(
  String value, {
  int? targetPixelWidth,
  Uri? webProxyBase,
  Uri? catalogProxyBase,
  Iterable<String> fallbackValues = const [],
}) {
  final source = _normalizeArtworkUrl(value.trim());
  if (!_isNetworkUrl(source)) return const [];
  final upstream = <String>{};
  for (final rawValue in [source, ...fallbackValues]) {
    final candidate = _normalizeArtworkUrl(rawValue.trim());
    if (!_isNetworkUrl(candidate)) continue;
    upstream.addAll(_sizedPosterCandidates(candidate, targetPixelWidth));
  }
  final upstreamList = upstream.toList(growable: false);
  final candidates = <String>{};
  if (catalogProxyBase != null) {
    for (final url in upstreamList) {
      final parsed = Uri.parse(url);
      if (parsed.scheme == 'https' &&
          parsed.userInfo.isEmpty &&
          const {'lain.bgm.tv', 'api.bgm.tv'}.contains(parsed.host)) {
        candidates.add(
          catalogProxyBase
              .replace(
                path:
                    '${catalogProxyBase.path.replaceFirst(RegExp(r'/+$'), '')}/api/v3/catalog/image',
                queryParameters: {'url': url},
              )
              .toString(),
        );
      }
    }
  }
  if (webProxyBase != null) {
    for (final url in upstreamList) {
      candidates.add(_imageProxyUrl(url, webProxyBase));
    }
  }
  for (final url in upstreamList) {
    candidates.add(url);
  }
  return candidates.toList(growable: false);
}

List<String> _sizedPosterCandidates(String value, int? targetPixelWidth) {
  final normalized = _normalizeArtworkUrl(value);
  final uri = Uri.tryParse(normalized);
  if (uri == null) return [normalized];
  final candidates = <String>{};
  final host = uri.host.toLowerCase();
  final width = targetPixelWidth ?? 400;

  if (host == 'lain.bgm.tv') {
    final coverAt = uri.path.indexOf('/pic/cover/');
    if (coverAt >= 0) {
      final coverPath = uri.path
          .substring(coverAt)
          .replaceFirst(RegExp(r'^/pic/cover/(?:l|c|m|s|g)/'), '/pic/cover/l/');
      final size = switch (width) {
        <= 200 => 200,
        <= 400 => 400,
        <= 600 => 600,
        _ => 800,
      };
      candidates.add(uri.replace(path: '/r/$size$coverPath').toString());
      if (size != 400) {
        candidates.add(uri.replace(path: '/r/400$coverPath').toString());
      }
    }
  } else if (host.endsWith('.anilist.co') || host == 'anilist.co') {
    final coverSize = RegExp(r'/cover/(?:medium|large)/');
    if (coverSize.hasMatch(uri.path)) {
      final preferred = width <= 360 ? 'medium' : 'large';
      final alternate = preferred == 'medium' ? 'large' : 'medium';
      candidates.add(
        uri
            .replace(
              path: uri.path.replaceFirst(coverSize, '/cover/$preferred/'),
            )
            .toString(),
      );
      candidates.add(
        uri
            .replace(
              path: uri.path.replaceFirst(coverSize, '/cover/$alternate/'),
            )
            .toString(),
      );
    }
  } else if (host == 'image.tmdb.org' && !uri.hasQuery) {
    // w500 is used for both posters and portraits; w185 works for both.
    final path = uri.path;
    if (path.startsWith('/t/p/w500/') && width <= 185) {
      candidates.add(
        uri.replace(path: path.replaceFirst('/w500/', '/w185/')).toString(),
      );
    } else if (path.startsWith('/t/p/w1280/') && width <= 780) {
      final size = width <= 300 ? 'w300' : 'w780';
      candidates.add(
        uri.replace(path: path.replaceFirst('/w1280/', '/$size/')).toString(),
      );
    }
  } else if (host == 'static.tvmaze.com') {
    final imageSize = RegExp(
      r'/uploads/images/(?:medium_portrait|original_untouched)/',
    );
    if (imageSize.hasMatch(uri.path)) {
      final preferred = width <= 420 ? 'medium_portrait' : 'original_untouched';
      final alternate = preferred == 'medium_portrait'
          ? 'original_untouched'
          : 'medium_portrait';
      candidates.add(
        uri
            .replace(
              path: uri.path.replaceFirst(
                imageSize,
                '/uploads/images/$preferred/',
              ),
            )
            .toString(),
      );
      candidates.add(
        uri
            .replace(
              path: uri.path.replaceFirst(
                imageSize,
                '/uploads/images/$alternate/',
              ),
            )
            .toString(),
      );
    }
  }

  candidates.add(normalized);
  return candidates.toList(growable: false);
}

String _normalizeArtworkUrl(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null || uri.scheme != 'http') return value;
  final host = uri.host.toLowerCase();
  if (host != 'lain.bgm.tv' && host != 'api.bgm.tv') return value;
  return uri.replace(scheme: 'https').toString();
}

String _imageProxyUrl(String value, Uri baseUri) {
  return baseUri
      .resolve('/image-proxy')
      .replace(queryParameters: {'url': value})
      .toString();
}

Color _fallbackColor(String? value, String title) {
  if (value != null && value.startsWith('demo:')) {
    final hex = value.substring(5);
    return Color(int.tryParse(hex, radix: 16) ?? 0xFF3A4561);
  }
  const palette = <Color>[
    Color(0xFF292929),
    Color(0xFF343434),
    Color(0xFF3E3E3E),
    Color(0xFF242424),
    Color(0xFF484848),
    Color(0xFF303030),
  ];
  final hash = title.runes.fold<int>(0, (sum, rune) => sum + rune);
  return palette[hash.abs() % palette.length];
}
