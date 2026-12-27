import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

const guestCredentialScope = 'guest';

String credentialScope(String? accountId) {
  final normalized = accountId?.trim() ?? '';
  if (normalized.isEmpty) return guestCredentialScope;
  return sha256.convert(utf8.encode(normalized)).toString().substring(0, 24);
}

abstract interface class CredentialBackend {
  Future<String?> read(String key);

  Future<void> write(String key, String value);

  Future<void> delete(String key);
}

class FlutterSecureCredentialBackend implements CredentialBackend {
  const FlutterSecureCredentialBackend({
    this.storage = const FlutterSecureStorage(),
  });

  final FlutterSecureStorage storage;

  @override
  Future<String?> read(String key) => storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => storage.delete(key: key);
}
