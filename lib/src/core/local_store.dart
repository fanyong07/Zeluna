import 'package:hive_ce_flutter/hive_flutter.dart';

abstract interface class ValueStore {
  Object? get(String key);

  Future<void> put(String key, Object? value);
}

abstract interface class CacheStore implements ValueStore {
  Future<void> delete(String key);
}

abstract interface class EnumerableStore implements ValueStore {
  Iterable<String> get keys;
}

/// Writes related changes in one operation. Domains that persist multiple
/// keys still own their recovery protocols for interrupted disk writes.
abstract interface class BatchStore {
  Object? get(String key);

  Future<void> putAll(Map<String, Object?> values);
}

final class HiveStore implements CacheStore, EnumerableStore, BatchStore {
  const HiveStore(this._box);

  final Box<dynamic> _box;

  @override
  Iterable<String> get keys => _box.keys.whereType<String>();

  @override
  Object? get(String key) => _box.get(key);

  @override
  Future<void> put(String key, Object? value) => _box.put(key, value);

  @override
  Future<void> putAll(Map<String, Object?> values) => _box.putAll(values);

  Future<void> flush() => _box.flush();

  @override
  Future<void> delete(String key) => _box.delete(key);
}
