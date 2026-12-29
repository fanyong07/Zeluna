import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

const _network = MethodChannel('app.anime.anime/network-status');
const _changes = EventChannel('app.anime.anime/download-network-changes');

bool get checksDownloadNetwork =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

// true is Wi-Fi or Ethernet, false is mobile, null means no reliable answer.
// A missing Android plugin must not silently authorize cellular traffic.
Future<bool?> isUnmeteredNetwork({MethodChannel? channel}) async {
  if (!checksDownloadNetwork) return true;
  try {
    return await (channel ?? _network)
        .invokeMethod<bool>('downloadNetwork')
        .timeout(const Duration(seconds: 3));
  } catch (_) {
    return null;
  }
}

final unmeteredNetworkCheckerProvider = Provider<Future<bool?> Function()>(
  (ref) => isUnmeteredNetwork,
);

// One Android listener for all active downloads. Re-read the current default
// route after a change instead of trusting an earlier callback's network ID.
final downloadNetworkChanges = _changes.receiveBroadcastStream().map<void>(
  (_) {},
);
