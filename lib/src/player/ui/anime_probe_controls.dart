import 'package:flutter/material.dart';

import '../../domain/anime_models.dart';
import '../../playback/anime_probe_session.dart';
import '../../playback/playback_request_identity.dart';

/// Retain the order seen on entry. Discoveries can append rows, but a late
/// latency or verification result may not move a row under a pointer.
final class AnimePanelOrder {
  final _positions = <Object, int>{};

  void stabilize(List<PlaybackLine> lines, {PlaybackLine? selected}) {
    if (_positions.isEmpty && selected != null) {
      _positions[playbackRouteKey(selected)] = 0;
    }
    final positions = {
      for (final line in lines)
        line: _positions.putIfAbsent(
          playbackRouteKey(line),
          () => _positions.length,
        ),
    };
    lines.sort((a, b) => positions[a]!.compareTo(positions[b]!));
  }

  void clear() => _positions.clear();
}

class AnimeLineScope extends InheritedNotifier<AnimeProbeSession> {
  const AnimeLineScope({
    super.key,
    required AnimeProbeSession session,
    required this.order,
    required this.onVisibility,
    required this.options,
    required this.pinned,
    this.reason,
    this.preferredReady = false,
    this.retry,
    required super.child,
  }) : super(notifier: session);

  final AnimePanelOrder order;
  final void Function(Object panel, bool visible) onVisibility;
  final void Function(BuildContext context, PlaybackLine line) options;
  final bool Function(PlaybackLine line) pinned;
  final String? reason;
  final bool preferredReady;
  final VoidCallback? retry;
  AnimeProbeSession get session => notifier!;

  static AnimeLineScope? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AnimeLineScope>();

  @override
  bool updateShouldNotify(AnimeLineScope oldWidget) =>
      super.updateShouldNotify(oldWidget) ||
      oldWidget.pinned != pinned ||
      oldWidget.reason != reason ||
      oldWidget.preferredReady != preferredReady ||
      oldWidget.retry != retry;
}

class AnimeProbePanel extends StatelessWidget {
  const AnimeProbePanel({super.key, required this.child, this.preview = false});
  final Widget child;
  final bool preview;

  @override
  Widget build(BuildContext context) {
    if (context.getInheritedWidgetOfExactType<AnimeLineScope>() == null) {
      return child;
    }
    return Column(
      children: [
        AnimeProbeToolbar(preview: preview),
        Expanded(child: child),
      ],
    );
  }
}

/// Each expanded surface owns one lease, including overlapping outgoing
/// panels. Collapsing the last one restores the background budget.
class AnimeProbeToolbar extends StatefulWidget {
  const AnimeProbeToolbar({super.key, this.preview = false});

  /// The portrait details page contains a list even without user interaction.
  /// Do not opt a metered device into testing the entire catalogue on mount.
  final bool preview;
  @override
  State<AnimeProbeToolbar> createState() => _AnimeProbeToolbarState();
}

class _AnimeProbeToolbarState extends State<AnimeProbeToolbar> {
  void Function(Object, bool)? _visibility;
  bool _requested = false;
  AnimeProbeSession? _session;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = AnimeLineScope.of(context);
    if (!identical(_session, scope?.session)) {
      _requested = false;
      _session = scope?.session;
    }
    final next = widget.preview && !_requested ? null : scope?.onVisibility;
    if (next == _visibility) return;
    _visibility?.call(this, false);
    _visibility = next;
    next?.call(this, true);
  }

  @override
  void dispose() {
    _visibility?.call(this, false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tools = AnimeLineScope.of(context);
    if (tools == null) return const SizedBox.shrink();
    final session = tools.session;
    if (session.total == 0 && tools.reason == null) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final label = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.35,
    );
    Widget action(String text, VoidCallback? tap) => TextButton(
      onPressed: tap,
      style: TextButton.styleFrom(
        minimumSize: const Size(36, 36),
        padding: const EdgeInsets.symmetric(horizontal: 6),
        textStyle: theme.textTheme.labelMedium,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Text(text),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (tools.reason case final reason?)
            Row(
              children: [
                Expanded(
                  child: Text(
                    reason,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: label,
                  ),
                ),
                action(tools.preferredReady ? '切换' : '重试', tools.retry),
              ],
            ),
          if (session.total != 0)
            Row(
              children: [
                Expanded(
                  child: Text(
                    '已测 ${session.completed} · 待测 ${session.pending}',
                    style: label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (session.stopped)
                  action('继续检测', () => _resume(tools))
                else if (widget.preview &&
                    !_requested &&
                    session.running == 0 &&
                    session.pending > 0)
                  action('继续检测', () => _resume(tools))
                else if (session.pending > 0)
                  action('停止检测', session.stop)
                else
                  action('全部重测', session.retestAll),
              ],
            ),
        ],
      ),
    );
  }

  void _resume(AnimeLineScope scope) {
    if (widget.preview && !_requested) {
      setState(() => _requested = true);
      _visibility = scope.onVisibility;
      _visibility!(this, true);
    }
    scope.session.resume();
  }
}

enum AnimeLineAction { pin, once, unpin, reset, retest, report, undo }

Future<bool> confirmAnimeRouteReset(BuildContext context) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('恢复本番默认顺序？'),
        content: const Text('清除本季的固定版本、自动记忆和本作上次使用的来源。全局偏好、观看进度和其他作品不变。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('恢复默认'),
          ),
        ],
      ),
    ) ??
    false;

Future<AnimeLineAction?> showAnimeLineOptions({
  required BuildContext context,
  required String name,
  required bool canPin,
  required bool hasPin,
  required bool pinned,
  required bool canSelect,
  required bool canReset,
  required bool reported,
  required bool canRetest,
  required Duration? response,
  required Duration? firstChunk,
  required Duration? firstFrame,
  String? reason,
}) => showDialog<AnimeLineAction>(
  context: context,
  builder: (context) {
    String ms(Duration? value) =>
        value == null ? '未测' : '${value.inMilliseconds} ms';
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.5,
    );
    Widget action(IconData icon, String label, AnimeLineAction value) =>
        SimpleDialogOption(
          onPressed: () => Navigator.of(context).pop(value),
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
          child: Row(
            children: [
              Icon(icon, size: 19, color: theme.colorScheme.primary),
              const SizedBox(width: 14),
              Expanded(child: Text(label, style: theme.textTheme.bodyMedium)),
            ],
          ),
        );
    return SimpleDialog(
      title: Text(name, maxLines: 2, overflow: TextOverflow.ellipsis),
      contentPadding: const EdgeInsets.only(top: 10, bottom: 12),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (reason != null)
                Text(reason, style: theme.textTheme.bodyMedium),
              Wrap(
                spacing: 14,
                runSpacing: 2,
                children: [
                  Text('响应 ${ms(response)}', style: muted),
                  Text('首块 ${ms(firstChunk)}', style: muted),
                  Text('解码首帧 ${ms(firstFrame)}', style: muted),
                ],
              ),
            ],
          ),
        ),
        const Divider(height: 20),
        if (canPin && !pinned)
          action(Icons.push_pin_outlined, '设为本番优先', AnimeLineAction.pin),
        if (canSelect)
          action(Icons.play_arrow_rounded, '仅本次使用', AnimeLineAction.once),
        if (hasPin)
          action(Icons.link_off_rounded, '取消本番偏好', AnimeLineAction.unpin),
        if (canReset)
          action(Icons.restore_rounded, '恢复默认顺序', AnimeLineAction.reset),
        if (canRetest)
          action(Icons.speed_rounded, '重测此线路', AnimeLineAction.retest),
        if (reported)
          action(Icons.undo_rounded, '撤销广告标记', AnimeLineAction.undo)
        else if (canSelect)
          action(Icons.flag_outlined, '标记疑似广告', AnimeLineAction.report),
        Align(
          alignment: Alignment.centerRight,
          child: Padding(
            padding: const EdgeInsets.only(right: 16),
            child: TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ),
        ),
      ],
    );
  },
);
