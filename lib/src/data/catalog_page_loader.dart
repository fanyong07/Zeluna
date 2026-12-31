import '../catalog/animated_film_catalog.dart';
import '../catalog/catalog_query.dart';
import '../domain/subject_content_type.dart';
import 'bangumi_metadata_repository.dart';
import 'zeluna_backend_catalog_repository.dart';

/// Use the same public relay and rate limit policy for both anime formats.
/// A general movie or TV request never fans out into the anime index.
Future<CatalogPageResult> loadCatalogPage(
  CatalogQuery query, {
  required BangumiMetadataRepository bangumi,
  required ZelunaBackendCatalogRepository? backend,
  String? cursor,
}) {
  Future<CatalogPageResult> animePage(CatalogQuery q, String? next) =>
      bangumi.withPublicCatalogFallback(
        () => bangumi.queryCatalog(q, cursor: next),
        backend == null
            ? null
            : () => backend.queryAnimeCatalog(q, cursor: next),
        preferRelay: true,
      );

  Future<CatalogPageResult> screenPage(CatalogQuery q, String? next) async {
    if (backend == null) throw StateError('片库服务未连接');
    return backend.queryCatalog(q, cursor: next);
  }

  if (query.contentType == SubjectContentType.anime) {
    return animePage(query, cursor);
  }
  if (query.movieScope == CatalogMovieScope.animation) {
    return queryAnimatedFilms(
      query,
      cursor: cursor,
      films: screenPage,
      bangumi: animePage,
    );
  }
  return screenPage(query, cursor);
}
