import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/anime_controller.dart';

/// A callback may outlive both the widget and the account that created it.
/// Re-read the live state before committing an edit, even within one frame.
final class PageAccount {
  PageAccount(this._ref)
    : controller = _ref.read(animeControllerProvider.notifier),
      _id = _ref
          .read(animeControllerProvider)
          .value
          ?.accountSession
          .current
          ?.id {
    _version = controller.accountContextVersion;
  }

  final WidgetRef _ref;
  final AnimeController controller;
  final String? _id;
  late final int _version;

  Key get key => ValueKey((controller, _id, _version));

  AnimeState? get current {
    if (!_ref.context.mounted ||
        !controller.isAccountViewCurrent ||
        !controller.isAccountContextCurrent(_version) ||
        !identical(controller, _ref.read(animeControllerProvider.notifier))) {
      return null;
    }
    final state = _ref.read(animeControllerProvider).value;
    return state?.accountSession.current?.id == _id ? state : null;
  }
}
