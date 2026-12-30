part of 'profile_page.dart';

Future<void> _copyDownloadPath(BuildContext context, String path) async {
  try {
    await Clipboard.setData(ClipboardData(text: path));
    if (context.mounted) _showToast(context, '路径已复制');
  } catch (_) {
    if (context.mounted) _showToast(context, '无法写入剪贴板，请选中路径手动复制');
  }
}

Future<void> _openFolder(
  BuildContext context,
  AnimeController controller,
  String path,
) async {
  try {
    await controller.revealDownload(path);
  } catch (error) {
    if (context.mounted) {
      _showToast(
        context,
        error is DownloadLocationError ? error.message : '无法打开目录，请检查文件或磁盘是否可用',
      );
    }
  }
}

class _TaskPath extends ConsumerWidget {
  const _TaskPath({required this.path, required this.temporary});
  final String path;
  final bool temporary;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final windows = !kIsWeb && AppLayout.isWindows(context);
    final title = temporary ? '临时文件位置' : '文件位置';
    final theme = Theme.of(context);
    final folder = RegExp(
      r'\.hls[\\/]index\.m3u8$',
      caseSensitive: false,
    ).hasMatch(path);
    return Tooltip(
      message: path,
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: () {
          final account = PageAccount(ref);
          showDialog<void>(
            context: context,
            builder: (dialog) => AlertDialog(
              title: Text(title),
              scrollable: true,
              content: SizedBox(
                width: 500,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SelectableText(path, style: theme.textTheme.bodyMedium),
                    if (folder || temporary) ...[
                      const SizedBox(height: 12),
                      Text(
                        temporary
                            ? '下载完成后，以文件位置为准。'
                            : '这是分片视频的播放清单。移动或备份时，请保留整个 .hls 文件夹。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: context.inkMuted,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialog),
                  child: const Text('关闭'),
                ),
                if (windows)
                  TextButton(
                    onPressed: () {
                      Navigator.pop(dialog);
                      if (account.current != null) {
                        _openFolder(context, account.controller, path);
                      }
                    },
                    child: const Text('打开文件夹'),
                  ),
                FilledButton(
                  onPressed: () {
                    Navigator.pop(dialog);
                    if (account.current != null) {
                      _copyDownloadPath(context, path);
                    }
                  },
                  child: const Text('复制路径'),
                ),
              ],
            ),
          );
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.folder_open_outlined,
                size: 15,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  '$title · $path',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 15,
                color: theme.colorScheme.primary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DownloadLocationPanel extends ConsumerStatefulWidget {
  const _DownloadLocationPanel();
  @override
  ConsumerState<_DownloadLocationPanel> createState() =>
      _DownloadLocationPanelState();
}

class _DownloadLocationPanelState
    extends ConsumerState<_DownloadLocationPanel> {
  late final _account = PageAccount(ref);
  DownloadLocation? _location;
  bool _busy = false;
  bool _unavailable = false;
  bool get _current => mounted && _account.current != null;

  @override
  void initState() {
    super.initState();
    if (_account.controller.isDownloadDomainReady) unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final location = await _account.controller.downloadLocation();
      if (_current) {
        setState(() {
          _location = location;
          _unavailable = false;
        });
      }
    } catch (_) {
      if (_current) setState(() => _unavailable = true);
    }
  }

  Future<String?> _pick(DownloadLocation location) async {
    if (location.canBrowse) {
      return FilePicker.getDirectoryPath(dialogTitle: '选择下载位置');
    }
    return showDialog<String>(
      context: context,
      builder: (dialog) => SimpleDialog(
        title: const Text('选择存储空间'),
        children: [
          for (final (index, path) in location.storageParents.indexed)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialog, path),
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(index == 0 ? '设备存储' : '外部存储 $index'),
                subtitle: Text(path),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _change({bool restore = false}) async {
    final current = _location;
    if (_busy || current == null || !_current) return;
    setState(() => _busy = true);
    try {
      final parent = restore ? null : await _pick(current);
      if (!_current || (parent == null && !restore)) return;
      final plan = await _account.controller.planDownloadLocation(parent);
      if (!mounted || !_current) return;
      if (plan.sameLocation && plan.count == 0) {
        _showToast(context, '已经保存在这个目录');
        return;
      }
      final result = await showDialog<DownloadLocationResult>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) =>
            _DownloadChangeDialog(plan: plan, controller: _account.controller),
      );
      if (!_current || result == null) return;
      await _load();
      if (!mounted || !_current) return;
      final message = result.moved == 0
          ? '新下载将保存到所选目录'
          : '已迁移 ${result.moved} 项下载';
      _showToast(
        context,
        result.retained == 0
            ? message
            : '$message，${result.retained} 份旧文件仍被使用或未能清理，已保留',
      );
    } catch (error) {
      if (mounted && _current) {
        _showToast(
          context,
          error is DownloadLocationError
              ? error.message
              : '无法使用该文件夹，请检查磁盘或访问权限',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_unavailable) {
      return ListTile(
        title: const Text('无法读取下载位置'),
        trailing: TextButton(onPressed: _load, child: const Text('重试')),
      );
    }
    final location = _location;
    if (location == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final actions = Wrap(
      spacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        IconButton(
          tooltip: '复制保存位置',
          onPressed: () => _copyDownloadPath(context, location.path),
          icon: const Icon(Icons.copy_rounded, size: 19),
        ),
        if (location.canReveal)
          IconButton(
            tooltip: '打开下载文件夹',
            onPressed: () =>
                _openFolder(context, _account.controller, location.path),
            icon: const Icon(Icons.folder_open_rounded, size: 21),
          ),
        if (location.path != location.defaultPath)
          TextButton(
            onPressed: _busy ? null : () => _change(restore: true),
            child: const Text('恢复默认'),
          ),
        if (location.canBrowse || location.storageParents.isNotEmpty)
          OutlinedButton(
            onPressed: _busy ? null : _change,
            child: const Text('更改位置'),
          ),
      ],
    );
    final info = Row(
      children: [
        Icon(Icons.folder_outlined, color: theme.colorScheme.primary),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '下载保存位置',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              SelectableText(
                location.path,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: context.inkMuted,
                ),
              ),
            ],
          ),
        ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: AppPanel(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: LayoutBuilder(
          builder: (context, box) =>
              box.maxWidth < 660 ||
                  MediaQuery.textScalerOf(context).scale(14) > 19
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [info, const SizedBox(height: 8), actions],
                )
              : Row(
                  children: [
                    Expanded(child: info),
                    const SizedBox(width: 14),
                    actions,
                  ],
                ),
        ),
      ),
    );
  }
}

class _DownloadChangeDialog extends StatefulWidget {
  const _DownloadChangeDialog({required this.plan, required this.controller});
  final DownloadLocationPlan plan;
  final AnimeController controller;
  @override
  State<_DownloadChangeDialog> createState() => _DownloadChangeDialogState();
}

class _DownloadChangeDialogState extends State<_DownloadChangeDialog> {
  late bool _migrate = widget.plan.count > 0;
  bool _running = false;
  String? _error;
  int _done = 0, _total = 0;
  Future<void> _confirm() async {
    if (_running) return;
    setState(() {
      _running = true;
      _error = null;
      _done = _total = 0;
    });
    try {
      final result = await widget.controller.changeDownloadLocation(
        widget.plan,
        migrate: _migrate,
        onProgress: (done, total) {
          if (mounted &&
              (total != _total ||
                  done == total ||
                  done - _done >= 1024 * 1024)) {
            setState(() {
              _done = done;
              _total = total;
            });
          }
        },
      );
      if (mounted) Navigator.pop(context, result);
    } catch (error) {
      if (mounted) {
        setState(() {
          _running = false;
          _error = error is DownloadLocationError
              ? error.message
              : '未能更改下载目录，请检查可用空间和文件状态后重试';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final plan = widget.plan;
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_running,
      child: AlertDialog(
        title: Text(plan.sameLocation ? '迁移到当前目录' : '更改下载位置'),
        scrollable: true,
        content: SizedBox(
          width: 470,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '保存到',
                style: theme.textTheme.labelLarge?.copyWith(
                  color: context.inkMuted,
                ),
              ),
              const SizedBox(height: 6),
              SelectableText(plan.target),
              const SizedBox(height: 14),
              if (plan.count > 0) ...[
                CheckboxListTile(
                  value: _migrate,
                  onChanged: _running || plan.sameLocation
                      ? null
                      : (value) => setState(() {
                          _migrate = value == true;
                          _error = null;
                        }),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('迁移已下载内容'),
                  subtitle: Text(
                    '当前账号 ${plan.count} 项 · ${_downloadBytesLabel(plan.bytes)}',
                  ),
                ),
                Text(
                  _migrate
                      ? '逐个复制并校验，成功后清理旧副本。请保持磁盘连接。'
                      : '仅更改新下载的保存位置，旧文件留在原目录。',
                ),
              ],
              const SizedBox(height: 8),
              Text(
                '下载中和已暂停的任务仍使用原目录。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: context.inkMuted,
                ),
              ),
              if (_running) ...[
                const SizedBox(height: 16),
                LinearProgressIndicator(
                  value: _total > 0 ? _done / _total : null,
                ),
                const SizedBox(height: 6),
                Text(
                  _total > 0
                      ? '正在迁移 ${_downloadBytesLabel(_done)} / ${_downloadBytesLabel(_total)}'
                      : '正在检查目录…',
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _running ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _running ? null : _confirm,
            child: Text(_migrate ? '确认迁移' : '确认更改'),
          ),
        ],
      ),
    );
  }
}
