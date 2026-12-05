import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/anime_controller.dart';
import 'app_chrome.dart';

/// Prompts for confirmation when disabling Safe Mode, while re-enabling Safe
/// Mode applies immediately without friction.
Future<void> toggleSafeModeWithConfirmation(
  BuildContext context,
  WidgetRef ref,
  bool nextSafeMode,
) async {
  if (nextSafeMode) {
    await ref.read(animeControllerProvider.notifier).setSafeMode(true);
    return;
  }
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('关闭安全模式？'),
      content: const Text(
        '关闭后将显示并允许加载成人采集源、Bangumi 里番及伦理分类内容；你可以随时重新开启安全模式恢复过滤。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('保持开启'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('确认关闭'),
        ),
      ],
    ),
  );
  if (confirmed == true) {
    await ref.read(animeControllerProvider.notifier).setSafeMode(false);
  }
}

/// Prominent Safe Mode switch panel shown on the main Settings hub.
class SafeModeSettingsCard extends ConsumerWidget {
  const SafeModeSettingsCard({super.key, required this.safeMode});

  final bool safeMode;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final compact = MediaQuery.sizeOf(context).width < 760;
    final accent = safeMode ? AppColors.success : scheme.tertiary;
    return AppPanel(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 14 : 18,
        vertical: compact ? 12 : 14,
      ),
      borderColor: accent.withValues(alpha: 0.32),
      child: Row(
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: accent.withValues(alpha: context.isDarkMode ? 0.18 : 0.12),
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(
                color: accent.withValues(
                  alpha: context.isDarkMode ? 0.34 : 0.22,
                ),
              ),
            ),
            child: SizedBox.square(
              dimension: compact ? 38 : 42,
              child: Icon(
                safeMode ? Icons.shield_outlined : Icons.shield_moon_outlined,
                color: accent,
                size: compact ? 20 : 22,
              ),
            ),
          ),
          SizedBox(width: compact ? 12 : 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      '安全模式',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(width: 8),
                    SmallBadge(
                      label: safeMode ? '已开启' : '已关闭',
                      active: safeMode,
                      compact: true,
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  safeMode ? '默认开启，不加载成人采集源、里番与伦理分类内容' : '已允许加载成人采集源、里番及伦理分类内容',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Switch(
            key: const ValueKey('settingsSafeModeSwitch'),
            value: safeMode,
            onChanged: (value) =>
                toggleSafeModeWithConfirmation(context, ref, value),
          ),
        ],
      ),
    );
  }
}
