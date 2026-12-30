import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import 'app_design.dart';
import 'poster_image_provider.dart';
import 'windows_poster_grid.dart';

/// Whether a subject's rating deserves pixels. Backend fallbacks emit a
/// uniform 10.0 with no vote count; those placeholders stay hidden.
bool shouldShowPosterRating({double? score, int? ratingTotal}) {
  if (score == null || score <= 0 || score > 10) return false;
  if (score >= 10 && (ratingTotal == null || ratingTotal <= 0)) return false;
  return true;
}

String? animeArtworkKey(AnimeSubject subject) =>
    !kIsWeb &&
        (subject.id > 0 || (subject.stableKey?.trim().isNotEmpty ?? false)) &&
        subjectContentTypeOf(subject) == SubjectContentType.anime &&
        usesAnimationSources(subject)
    ? subject.identityKey
    : null;

/// One tap transfers the exact size already decoded by that card. No global
/// title map or second network lookup is needed for the transition.
final class PosterPreview {
  const PosterPreview._(
    this.work,
    this.cover,
    this.relay,
    this.image,
    this.tag,
  );
  final String work;
  final String cover;
  final Uri? relay;
  final ImageProvider<Object> image;
  final Object? tag;
}

class PosterCard extends StatefulWidget {
  const PosterCard({
    super.key,
    required this.subject,
    required this.onTap,
    this.onOpenWithPoster,
    this.trailing,
    this.badge,
    this.landscape = false,
  });

  final AnimeSubject subject;
  final VoidCallback onTap;
  final ValueChanged<PosterPreview>? onOpenWithPoster;
  final Widget? trailing;
  final String? badge;
  final bool landscape;

  @override
  State<PosterCard> createState() => _PosterCardState();
}

class _PosterCardState extends State<PosterCard> {
  bool _hovered = false;
  bool _pressed = false;
  Record? _inputs;
  Widget? _card;
  PosterPreview? _preview;
  Object _tag = Object();

  @override
  void didUpdateWidget(covariant PosterCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.subject.identityKey != oldWidget.subject.identityKey ||
        widget.subject.coverUrl != oldWidget.subject.coverUrl ||
        widget.landscape != oldWidget.landscape) {
      _preview = null;
      _tag = Object();
    }
  }

  // A parent may replace the action without changing anything visible.
  void _tap() {
    final shown = _preview;
    final open = widget.onOpenWithPoster;
    if (shown != null &&
        open != null &&
        shown.work == animeArtworkKey(widget.subject) &&
        shown.cover == widget.subject.coverUrl?.trim() &&
        shown.relay == PosterNetworkScope.catalogBaseOf(context)) {
      open(shown);
    } else {
      widget.onTap();
    }
  }

  void _setPressed(bool value) {
    if (_pressed == value || !mounted) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final reduceMotion =
        MediaQuery.disableAnimationsOf(context) ||
        PosterNetworkScope.reduceMotionOf(context);
    final desktop = !widget.landscape && AppLayout.isWindows(context);
    // Public catalog metadata is remapped to a new subject on each build.
    // Compare the visible values, retaining no previous subject or tap closure.
    final subject = widget.subject;
    final animeKey = animeArtworkKey(subject);
    final transfer =
        animeKey != null &&
        !widget.landscape &&
        widget.onOpenWithPoster != null;
    final title = subject.title;
    final subtitle = subject.subtitle;
    final status = widget.badge ?? subject.status;
    final score =
        shouldShowPosterRating(
          score: subject.ratingScore,
          ratingTotal: subject.ratingTotal,
        )
        ? subject.ratingScore
        : null;
    final primary = widget.landscape
        ? _networkUrl(subject.bannerUrl)
        : subject.coverUrl;
    final secondary = widget.landscape ? _networkUrl(subject.coverUrl) : null;
    final inputs = (
      animeKey,
      transfer,
      desktop,
      title,
      subtitle,
      status,
      score,
      primary,
      secondary,
      widget.landscape,
      widget.trailing,
      _hovered,
      _pressed,
      theme,
      reduceMotion,
    );
    if (_card != null && _inputs == inputs) return _card!;
    _inputs = inputs;
    final duration = reduceMotion ? Duration.zero : AppMotion.standard;
    final scaleDuration = reduceMotion
        ? Duration.zero
        : _pressed
        ? AppMotion.quick
        : AppMotion.standard;
    final outline = Border.all(
      color: _hovered || _pressed
          ? scheme.primary.withValues(alpha: 0.72)
          : scheme.outlineVariant.withValues(alpha: 0.45),
      width: _hovered || _pressed ? 1.2 : 0.6,
    );
    final share = transfer && !desktop && !reduceMotion;
    final art = PosterArt(
      coverUrl: primary,
      fallbackCoverUrl: secondary,
      title: title,
      allowHtmlFallback: !widget.landscape,
      retainOnResize: desktop,
      animeKey: animeKey,
      onPreview: transfer ? (value) => _preview = value : null,
      heroTag: share ? _tag : null,
    );
    return _card = Semantics(
      button: true,
      label: '查看$title',
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        cursor: SystemMouseCursors.click,
        child: Listener(
          onPointerDown: (_) => _setPressed(true),
          onPointerUp: (_) => _setPressed(false),
          onPointerCancel: (_) => _setPressed(false),
          child: AnimatedScale(
            scale: desktop
                ? 1
                : _pressed
                ? 0.97
                : _hovered
                ? 1.018
                : 1,
            duration: scaleDuration,
            curve: Curves.easeOutCubic,
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: _tap,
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
                          border: desktop ? null : outline,
                          boxShadow: _hovered && !desktop
                              ? AppShadows.posterHover
                              : null,
                        ),
                        // Paint focus inside the same 2:3 frame. A border on
                        // the container itself would resize the decoded image.
                        foregroundDecoration: desktop
                            ? BoxDecoration(
                                borderRadius: BorderRadius.circular(
                                  AppRadius.sm,
                                ),
                                border: outline,
                              )
                            : null,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(
                            AppRadius.sm - 0.6,
                          ),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              if (share) Hero(tag: _tag, child: art) else art,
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
                              if (score != null)
                                Positioned(
                                  right: 6,
                                  bottom: 6,
                                  child: _RatingPill(score: score),
                                ),
                              if (_hovered && !desktop)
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
                                    onTap: _tap,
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
                    if (desktop)
                      _WindowsPosterCaption(
                        title: title,
                        subtitle: subtitle,
                        trailing: widget.trailing,
                        highlighted: _hovered || _pressed,
                      )
                    else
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
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelLarge?.copyWith(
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
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(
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

class _WindowsPosterCaption extends StatelessWidget {
  const _WindowsPosterCaption({
    required this.title,
    required this.subtitle,
    required this.trailing,
    required this.highlighted,
  });

  final String title;
  final String subtitle;
  final Widget? trailing;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return SizedBox(
      height: WindowsPosterGrid.captionHeightOf(context),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(1, 4, 1, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              height: WindowsPosterGrid.titleHeightOf(context),
              child: Row(
                children: [
                  Expanded(
                    child: Tooltip(
                      message: title,
                      excludeFromSemantics: true,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelLarge?.copyWith(
                          color: highlighted
                              ? scheme.primary
                              : scheme.onSurface,
                          fontWeight: FontWeight.w600,
                          fontSize: WindowsPosterGrid.titleSize,
                          height: WindowsPosterGrid.lineHeight,
                        ),
                      ),
                    ),
                  ),
                  if (trailing != null)
                    SizedBox(width: 28, height: 26, child: trailing),
                ],
              ),
            ),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
                fontSize: WindowsPosterGrid.subtitleSize,
                height: WindowsPosterGrid.lineHeight,
              ),
            ),
          ],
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
    this.reduceMotion = false,
    required super.child,
  });
  final Uri? catalogBase;
  final bool reduceMotion;
  static bool reduceMotionOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<PosterNetworkScope>()
          ?.reduceMotion ??
      false;
  static Uri? catalogBaseOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<PosterNetworkScope>()
      ?.catalogBase;
  @override
  bool updateShouldNotify(PosterNetworkScope oldWidget) =>
      catalogBase != oldWidget.catalogBase ||
      reduceMotion != oldWidget.reduceMotion;
}

class PosterArt extends StatefulWidget {
  const PosterArt({
    super.key,
    required this.coverUrl,
    this.title = '',
    this.fallbackCoverUrl,
    this.fit = BoxFit.cover,
    this.alignment = Alignment.center,
    this.allowHtmlFallback = true,
    this.retainOnResize = false,
    this.animeKey,
    this.preview,
    this.heroTag,
    this.onPreview,
  });

  final String? animeKey;
  final PosterPreview? preview;
  final Object? heroTag;
  final ValueChanged<PosterPreview>? onPreview;

  final String? coverUrl;
  final String? fallbackCoverUrl;
  final String title;
  final BoxFit fit;
  final AlignmentGeometry alignment;
  final bool allowHtmlFallback;

  /// Desktop browsing can request several sizes of the same art during a drag.
  final bool retainOnResize;

  @override
  State<PosterArt> createState() => _PosterArtState();
}

class _PosterArtState extends State<PosterArt> {
  List<String> _urls = const [];
  var _index = 0;
  var _advanceScheduled = false;
  Key? _painted;
  Record? _inputs;
  Widget? _art;

  void _tryNext(List<String> urls, int index) {
    if (_advanceScheduled || !identical(_urls, urls) || index != _index) return;
    _advanceScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // A new list can reuse the same primary URL but have different fallbacks.
      if (!mounted || !identical(_urls, urls)) return;
      setState(() {
        _index++;
        _advanceScheduled = false;
        _art = null;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    // Reuse the layout subtree for parent-only rebuilds. Its own constraints,
    // device scale and catalog relay remain live LayoutBuilder dependencies.
    final inputs = (
      widget.coverUrl,
      widget.fallbackCoverUrl,
      widget.title,
      widget.fit,
      widget.alignment,
      widget.allowHtmlFallback,
      widget.retainOnResize,
      widget.animeKey,
      widget.preview,
      widget.heroTag,
      kIsWeb ? Uri.base : null,
    );
    if (_art != null && _inputs == inputs) return _art!;
    _inputs = inputs;
    final fallbackColor = _fallbackColor(widget.coverUrl, widget.title);
    Widget placeholder({bool loading = false}) => PosterPlaceholder(
      color: fallbackColor,
      title: widget.title,
      loading: loading,
    );
    final secondary = _networkUrl(widget.fallbackCoverUrl);
    final primary = _networkUrl(widget.coverUrl) ?? secondary;
    if (primary == null) {
      _urls = const [];
      _painted = null;
      return _art = placeholder();
    }

    return _art = LayoutBuilder(
      builder: (context, constraints) {
        final ratio = MediaQuery.devicePixelRatioOf(context);
        // Limit one dimension so decoding preserves the source aspect ratio.
        final retain = widget.retainOnResize;
        final requested = _decodeDimension(constraints.maxWidth, ratio);
        // Small resizes should not issue a new image request for every pixel.
        final width = retain && requested != null
            ? _desktopDecodeWidth(requested)
            : requested;
        final height = width == null
            ? _decodeDimension(constraints.maxHeight, ratio)
            : null;
        final relay = PosterNetworkScope.catalogBaseOf(context);
        final next = posterImageCandidates(
          primary,
          targetPixelWidth: width,
          catalogProxyBase: relay,
          webProxyBase: kIsWeb ? Uri.base : null,
          fallbackValues: [
            if (secondary != null && secondary != primary) secondary,
          ],
        );
        if (!listEquals(_urls, next)) {
          _urls = next;
          _index = 0;
          _advanceScheduled = false;
        }
        if (_urls.isEmpty) return placeholder();
        final urls = _urls;
        final index = _index;
        final url = urls[index];
        final hasFallback = index < urls.length - 1;
        // Keep the frame across resolution changes only. A different title's
        // artwork, fallback or catalog must never inherit the previous frame.
        final id = widget.animeKey;
        final key = retain
            ? ValueKey((id, primary, secondary, relay))
            : id == null
            ? ValueKey(url)
            : ValueKey((id, url));
        if (key != _painted) _painted = null;
        final source = createPosterImageProvider(
          url,
          allowHtmlFallback: widget.allowHtmlFallback,
          anime: id != null,
        );
        final sized = ResizeImage.resizeIfNeeded(width, height, source);
        final transferable = id != null && canWarmAnimePoster(url);
        if (transferable) trackAnimeCover(sized, url);
        final preview = widget.preview;
        final sameCover =
            preview != null &&
            id == preview.work &&
            preview.relay == relay &&
            (preview.cover == primary || preview.cover == secondary);
        Widget waiting(bool loading) => sameCover
            ? Image(
                image: preview.image,
                fit: widget.fit,
                alignment: widget.alignment,
                filterQuality: FilterQuality.low,
                excludeFromSemantics: true,
                errorBuilder: (_, _, _) => placeholder(loading: loading),
              )
            : placeholder(loading: loading);
        return Image(
          image: sized,
          key: key,
          gaplessPlayback: retain,
          fit: widget.fit,
          alignment: widget.alignment,
          filterQuality: FilterQuality.low,
          frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
            if (frame != null &&
                transferable &&
                identical(_urls, urls) &&
                _index == index &&
                widget.animeKey == id) {
              widget.onPreview?.call(
                PosterPreview._(id, primary, relay, sized, widget.heroTag),
              );
            }
            if (retain && _painted == key) return child;
            if (retain && frame != null) _painted = key;
            if (wasSynchronouslyLoaded) return child;
            if (frame == null) {
              return waiting(true);
            }
            // Never insert a transparent frame in front of a ready card.
            // A detail upgrade still blends over the existing small image.
            if ((transferable && !sameCover) ||
                MediaQuery.disableAnimationsOf(context) ||
                PosterNetworkScope.reduceMotionOf(context)) {
              return child;
            }
            return TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: 1),
              duration: AppMotion.standard,
              curve: Curves.easeOut,
              child: child,
              builder: (context, opacity, child) {
                final image = Opacity(opacity: opacity, child: child);
                return sameCover && opacity < 1
                    ? Stack(
                        fit: StackFit.expand,
                        children: [waiting(false), image],
                      )
                    : image;
              },
            );
          },
          errorBuilder: (context, error, stackTrace) {
            if (hasFallback) _tryNext(urls, index);
            return waiting(hasFallback);
          },
        );
      },
    );
  }
}

class BackdropArt extends StatelessWidget {
  const BackdropArt({
    super.key,
    required this.bannerUrl,
    required this.posterUrl,
    this.animeKey,
    this.preview,
  });

  final String? animeKey;
  final PosterPreview? preview;

  final String? bannerUrl;
  final String? posterUrl;

  @override
  Widget build(BuildContext context) {
    final banner = _networkUrl(bannerUrl);
    final poster = _networkUrl(posterUrl);
    if (banner != null) {
      return PosterArt(
        coverUrl: banner,
        fallbackCoverUrl: poster,
        animeKey: animeKey,
        preview: preview,
        allowHtmlFallback: false,
      );
    }
    if (poster == null) {
      return const PosterArt(coverUrl: null);
    }
    final isMobile =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS);
    final background = Transform.scale(
      scale: isMobile ? 1.08 : 1.16,
      child: PosterArt(
        coverUrl: poster,
        allowHtmlFallback: false,
        animeKey: animeKey,
        preview: preview,
      ),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        if (isMobile)
          background
        else
          ImageFiltered(
            imageFilter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
            child: background,
          ),
        ColoredBox(
          color: isMobile ? const Color(0xA6000000) : const Color(0x70000000),
        ),
        if (!isMobile || animeKey == null)
          Center(
            child: FractionallySizedBox(
              widthFactor: 0.72,
              heightFactor: 0.86,
              child: PosterArt(
                coverUrl: poster,
                animeKey: animeKey,
                preview: preview,
                fit: BoxFit.contain,
                allowHtmlFallback: false,
              ),
            ),
          ),
      ],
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
    // Like a poster, this sits under the media scrim with light lettering.
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color.alphaBlend(color.withValues(alpha: 0.32), AppColors.panel),
            AppColors.bg,
          ],
        ),
      ),
      // The backdrop already has a title and controls over it.
      child: title.isEmpty
          ? null
          : LayoutBuilder(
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
                            style: Theme.of(context).textTheme.titleSmall
                                ?.copyWith(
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

String? _networkUrl(String? raw) {
  final value = raw?.trim() ?? '';
  return _isNetworkUrl(value) ? value : null;
}

bool _isNetworkUrl(String value) =>
    value.startsWith('http://') || value.startsWith('https://');

int _desktopDecodeWidth(int width) {
  final step = width <= 400
      ? 20
      : width <= 800
      ? 50
      : 128;
  return ((width + step - 1) ~/ step) * step;
}

int? _decodeDimension(double logicalPixels, double pixelRatio) {
  if (!logicalPixels.isFinite ||
      logicalPixels <= 0 ||
      !pixelRatio.isFinite ||
      pixelRatio <= 0) {
    return null;
  }
  return (logicalPixels * pixelRatio).ceil().clamp(1, 2048);
}

String? nextAnimeCover(
  AnimeSubject subject, {
  required double width,
  required double pixelRatio,
  required bool desktop,
  required Uri? relay,
}) {
  if (animeArtworkKey(subject) == null) return null;
  final requested = _decodeDimension(width, pixelRatio);
  if (requested == null) return null;
  final urls = posterImageCandidates(
    subject.coverUrl ?? '',
    targetPixelWidth: desktop ? _desktopDecodeWidth(requested) : requested,
    catalogProxyBase: relay,
  );
  // A speculative request never skips the configured relay or tries fallbacks.
  return urls.isNotEmpty && canWarmAnimePoster(urls.first) ? urls.first : null;
}

@visibleForTesting
List<String> posterImageCandidates(
  String value, {
  int? targetPixelWidth,
  Uri? webProxyBase,
  Uri? catalogProxyBase,
  Iterable<String> fallbackValues = const [],
}) {
  if (!_isNetworkUrl(value.trim())) return const [];
  final upstream = <String>{};
  final candidates = <String>{};
  for (final raw in [value, ...fallbackValues]) {
    var url = raw.trim();
    if (!_isNetworkUrl(url)) continue;
    var uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) continue;
    final bangumi = uri.host == 'lain.bgm.tv' || uri.host == 'api.bgm.tv';
    if (bangumi && uri.scheme == 'http') {
      uri = uri.replace(scheme: 'https');
      url = uri.toString();
    }
    final sizes = _sizedPosterCandidates(uri, url, targetPixelWidth ?? 400);
    upstream.addAll(sizes);
    // Keep all native relay attempts ahead of web relay and direct URLs.
    if (catalogProxyBase != null &&
        bangumi &&
        uri.scheme == 'https' &&
        uri.userInfo.isEmpty) {
      final root = catalogProxyBase.path.replaceFirst(_trailingSlashes, '');
      for (final size in sizes) {
        candidates.add(
          catalogProxyBase
              .replace(
                path: '$root/api/v3/catalog/image',
                queryParameters: {'url': size},
              )
              .toString(),
        );
      }
    }
  }
  if (webProxyBase != null) {
    final proxy = webProxyBase.resolve('/image-proxy');
    for (final url in upstream) {
      candidates.add(proxy.replace(queryParameters: {'url': url}).toString());
    }
  }
  if (candidates.isEmpty) return upstream.toList(growable: false);
  return (candidates..addAll(upstream)).toList(growable: false);
}

final _trailingSlashes = RegExp(r'/+$');
final _bangumiSize = RegExp(r'^/pic/cover/[lcmsg]/');
final _anilistSize = RegExp(r'/cover/(?:medium|large)/');
final _tvMazeSize = RegExp(
  r'/uploads/images/(?:medium_portrait|original_untouched)/',
);

Set<String> _sizedPosterCandidates(Uri uri, String original, int width) {
  final candidates = <String>{};
  final host = uri.host;
  final path = uri.path;
  void add(String sized) => candidates.add(uri.replace(path: sized).toString());
  void pair(RegExp pattern, String small, String large, int threshold) {
    final match = pattern.firstMatch(path);
    if (match == null) return;
    final (first, second) = width <= threshold
        ? (small, large)
        : (large, small);
    add(path.replaceRange(match.start, match.end, first));
    add(path.replaceRange(match.start, match.end, second));
  }

  if (host == 'lain.bgm.tv') {
    final coverAt = path.indexOf('/pic/cover/');
    if (coverAt >= 0) {
      final cover = path
          .substring(coverAt)
          .replaceFirst(_bangumiSize, '/pic/cover/l/');
      final size = switch (width) {
        <= 200 => 200,
        <= 400 => 400,
        <= 600 => 600,
        _ => 800,
      };
      add('/r/$size$cover');
      if (size != 400) add('/r/400$cover');
    }
  } else if (host.endsWith('.anilist.co') || host == 'anilist.co') {
    pair(_anilistSize, '/cover/medium/', '/cover/large/', 360);
  } else if (host == 'static.tvmaze.com') {
    pair(
      _tvMazeSize,
      '/uploads/images/medium_portrait/',
      '/uploads/images/original_untouched/',
      420,
    );
  } else if (host == 'image.tmdb.org' && !uri.hasQuery) {
    // w500 is used for both posters and portraits; w185 works for both.
    if (path.startsWith('/t/p/w500/') && width <= 185) {
      add(path.replaceFirst('/w500/', '/w185/'));
    } else if (path.startsWith('/t/p/w1280/') && width <= 780) {
      final size = width <= 300 ? 'w300' : 'w780';
      add(path.replaceFirst('/w1280/', '/$size/'));
    }
  }
  return candidates..add(original);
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
