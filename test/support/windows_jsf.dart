import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

/// flutter_tester has its own executable directory. Load the same pinned
/// x64 runtime that CMake installs for Zeluna, regardless of the host PATH.
Future<void> preloadJsfForWindowsTests() async {
  if (!Platform.isWindows) return;
  final library = File('third_party/winpthreads/libwinpthread-1.dll').absolute;
  if (sha256.convert(await library.readAsBytes()).toString() !=
      '8aea76a1541fa76faf73b2c44eeb718dacd988d05c5c6970761a5c4ef94b776c') {
    throw StateError('Unexpected winpthreads runtime');
  }
  DynamicLibrary.open(library.path);
  DynamicLibrary.open(File.fromUri(await _resolveJsfDllUri()).path);
}

Future<Uri> _resolveJsfDllUri() async {
  try {
    final packageUri = await Isolate.resolvePackageUri(
      Uri.parse('package:jsf/jsf.dart'),
    );
    if (packageUri != null) return packageUri.resolve('../windows/jsf.dll');
  } on UnsupportedError {
    // The Flutter test runner does not expose package URI resolution on every
    // host, so fall back to the same package configuration it compiled with.
  }
  final configFile = File('.dart_tool/package_config.json').absolute;
  final config = jsonDecode(await configFile.readAsString()) as Map;
  final packages = config['packages'] as List? ?? const [];
  final jsf = packages.whereType<Map>().firstWhere(
    (entry) => entry['name'] == 'jsf',
    orElse: () => throw StateError('Unable to locate jsf in package_config.'),
  );
  final rootUri = configFile.uri.resolve(jsf['rootUri'].toString());
  final directoryUri = rootUri.path.endsWith('/')
      ? rootUri
      : rootUri.replace(path: '${rootUri.path}/');
  return directoryUri.resolve('windows/jsf.dll');
}
