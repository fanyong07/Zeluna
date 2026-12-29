import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/anime_controller.dart';
import 'startup_overlay.dart';

class AccountRecoveryView extends ConsumerStatefulWidget {
  const AccountRecoveryView({super.key});

  @override
  ConsumerState<AccountRecoveryView> createState() => _AccountRecoveryState();
}

class _AccountRecoveryState extends ConsumerState<AccountRecoveryView> {
  bool _busy = false;
  bool _failed = false;

  Future<void> _retry() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await ref.read(animeControllerProvider.notifier).retryAccountActivation();
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _failed ? '账号资料仍未加载完成，请检查可用存储空间后重试。' : '账号切换未完成，请重新加载账号资料。',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _busy ? null : _retry,
                child: Text(_busy ? '正在加载…' : '重新加载'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class AsyncAnimeGate extends ConsumerWidget {
  const AsyncAnimeGate({super.key, this.select, required this.builder});

  final Object? Function(AnimeState state)? select;

  final Widget Function(BuildContext context, AnimeState state) builder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final project = select;
    final AsyncValue<AnimeState> async;
    if (project == null) {
      async = ref.watch(animeControllerProvider);
    } else {
      ref.watch(
        animeControllerProvider.select((result) {
          final value = result.value;
          return (
            result.isLoading,
            result.hasError,
            value == null ? null : project(value),
          );
        }),
      );
      async = ref.read(animeControllerProvider);
    }
    return async.when(
      data: (state) => _RestoreStartupSystemUi(child: builder(context, state)),
      loading: () => const ZelunaStartupView(),
      error: (error, stackTrace) => error is AccountViewUnavailable
          ? const AccountRecoveryView()
          : Scaffold(
              backgroundColor: Colors.black,
              body: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 360),
                  child: const Text(
                    '内容暂时加载失败，请稍后重试。',
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
            ),
    );
  }
}

bool _startupSystemUiRestored = false;

class _RestoreStartupSystemUi extends StatefulWidget {
  const _RestoreStartupSystemUi({required this.child});

  final Widget child;

  @override
  State<_RestoreStartupSystemUi> createState() =>
      _RestoreStartupSystemUiState();
}

class _RestoreStartupSystemUiState extends State<_RestoreStartupSystemUi> {
  @override
  void initState() {
    super.initState();
    if (_startupSystemUiRestored) return;
    _startupSystemUiRestored = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (kIsWeb ||
          (defaultTargetPlatform != TargetPlatform.android &&
              defaultTargetPlatform != TargetPlatform.iOS)) {
        return;
      }
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class ZelunaStartupView extends StatelessWidget {
  const ZelunaStartupView({super.key});

  @override
  Widget build(BuildContext context) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: startupSystemUi,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Semantics(
          label: 'Zeluna 正在启动',
          container: true,
          child: const SizedBox.expand(
            key: ValueKey<String>('zeluna-startup-background'),
          ),
        ),
      ),
    );
  }
}
