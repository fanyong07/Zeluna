import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/anime_controller.dart';
import '../shared_ui/app_navigation.dart';
import 'download_network.dart';

export 'download_network.dart'
    show isUnmeteredNetwork, unmeteredNetworkCheckerProvider;

enum DownloadPermit { standard, mobileOnce }

Future<DownloadPermit?> confirmDownloadNetwork(
  BuildContext context,
  WidgetRef ref,
) async {
  if (!ref.read(animeControllerProvider).requireValue.misc.wifiOnlyCache) {
    return DownloadPermit.standard;
  }
  final network = await ref.read(unmeteredNetworkCheckerProvider)();
  if (!context.mounted) return null;
  if (network == true) return DownloadPermit.standard;
  if (network == null) {
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(const SnackBar(content: Text('无法确认当前网络，请连接 Wi-Fi 后重试')));
    return null;
  }
  final allowed = await confirmAction(
    context,
    title: '当前不是 Wi-Fi 网络',
    message: '本次选中的下载可能消耗移动流量。暂停后继续需重新确认，不影响其他下载。',
    confirm: '仅本次使用流量下载',
  );
  return allowed ? DownloadPermit.mobileOnce : null;
}
