import 'dart:convert';

import 'package:http/http.dart' as http;

final _jsonUtf8 = json.fuse(utf8);

/// Decode directly from response bytes. Callers still decide whether a malformed
/// response is an error, a partial result or an empty page.
Object? decodeCatalogJson(http.Response response) =>
    _jsonUtf8.decode(response.bodyBytes);

Map<String, dynamic> catalogObject(Object? value) => switch (value) {
  Map<String, dynamic>() => value,
  Map() => value.cast<String, dynamic>(),
  _ => const {},
};

Map<String, dynamic> decodeCatalogObject(http.Response response) =>
    catalogObject(decodeCatalogJson(response));

Iterable<Map<String, dynamic>> catalogRows(Object? value) =>
    catalogList(value).whereType<Map<String, dynamic>>();

List<Object?> catalogList(Object? value) => value is List ? value : const [];

/// A provider may return a quoted score. Non-finite numbers cannot be written
/// to a JSON cache and would also break the integer ranking calculation.
double? finiteCatalogScore(Object? value) {
  if (value == null) return null;
  final parsed = value is num ? value.toDouble() : double.tryParse('$value');
  return parsed?.isFinite == true ? parsed : null;
}
