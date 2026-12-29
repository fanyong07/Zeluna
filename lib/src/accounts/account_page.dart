import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/async_anime_gate.dart';
import '../data/anime_controller.dart';
import '../shared_ui/app_chrome.dart';
import '../shared_ui/app_navigation.dart';
import '../sync/sync_controller.dart';
import 'cloud_account_repository.dart';
import 'local_account_repository.dart';

enum _AccountPageMode { manage, login, register, resetPassword, password }

enum _RemovalTarget { device, cloud }

class AccountSettingsPage extends ConsumerStatefulWidget {
  const AccountSettingsPage({super.key});

  @override
  ConsumerState<AccountSettingsPage> createState() =>
      _AccountSettingsPageState();
}

class _AccountSettingsPageState extends ConsumerState<AccountSettingsPage> {
  final _email = TextEditingController();
  final _nickname = TextEditingController();
  final _verificationCode = TextEditingController();
  final _currentPassword = TextEditingController();
  final _newPassword = TextEditingController();
  final _confirmNewPassword = TextEditingController();
  late final _secretFields = [
    _verificationCode,
    _currentPassword,
    _newPassword,
    _confirmNewPassword,
  ];
  final _scrollController = ScrollController();

  _AccountPageMode _mode = _AccountPageMode.login;
  String? _boundAccountId;
  ({String text, bool failed})? _notice;
  bool _busy = false;
  bool _showPassword = false;

  @override
  void dispose() {
    _email.dispose();
    _nickname.dispose();
    for (final controller in _secretFields) {
      controller.dispose();
    }
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AsyncAnimeGate(
      select: (state) => (state.accountSession, state.profile),
      builder: (context, state) {
        _bindAccount(state.accountSession.current);
        return AppChrome(
          active: ChromeDestination.favorite,
          showSearch: false,
          title: '账号管理',
          onBack: () => safeNavigateBack(context, fallbackRoute: '/profile'),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final contentWidth = constraints.maxWidth > 980
                  ? 980.0
                  : constraints.maxWidth;
              final horizontal = contentWidth < 760 ? 14.0 : 24.0;
              return Align(
                alignment: Alignment.topCenter,
                child: SizedBox(
                  width: contentWidth,
                  height: constraints.maxHeight,
                  child: ListView(
                    controller: _scrollController,
                    padding: EdgeInsets.fromLTRB(
                      horizontal,
                      6,
                      horizontal,
                      120,
                    ),
                    children: [
                      _AccountStatusCard(session: state.accountSession),
                      if (state.accountSession.hasPendingCleanup) ...[
                        const SizedBox(height: 14),
                        _PendingCleanupNotice(
                          busy: _busy,
                          onRetry: _retryPendingCleanup,
                        ),
                      ],
                      const SizedBox(height: 14),
                      if (_notice case final notice?) ...[
                        _MessageBanner(
                          message: notice.text,
                          icon: notice.failed
                              ? Icons.error_outline_rounded
                              : Icons.check_circle_outline_rounded,
                          color: context.ink,
                        ),
                        const SizedBox(height: 14),
                      ],
                      switch (_mode) {
                        _AccountPageMode.manage
                            when state.accountSession.isSignedIn =>
                          _buildManage(state),
                        _AccountPageMode.password
                            when state.accountSession.isSignedIn =>
                          _buildChangePassword(),
                        _AccountPageMode.register ||
                        _AccountPageMode.resetPassword => _verificationForm(
                          state.accountSession,
                        ),
                        _ => _buildLogin(state.accountSession),
                      },
                    ],
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildManage(AnimeState state) {
    final account = state.accountSession.current!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppPanel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionTitle(
                title: '个人资料',
                subtitle: '昵称会显示在“我的”页面',
                icon: Icons.badge_outlined,
              ),
              const SizedBox(height: 18),
              _nicknameField(submit: () => _saveNickname(state)),
              const SizedBox(height: 14),
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.icon(
                  onPressed: _busy ? null : () => _saveNickname(state),
                  icon: const Icon(Icons.save_outlined),
                  label: const Text('保存昵称'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        AppPanel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionTitle(
                title: '登录与安全',
                subtitle: '密码在云端校验，登录信息保存在系统的加密存储里',
                icon: Icons.shield_outlined,
              ),
              const SizedBox(height: 12),
              _manageAction(
                Icons.password_rounded,
                '修改密码',
                '需要先验证当前密码',
                () => _selectMode(_AccountPageMode.password),
              ),
              _manageAction(
                Icons.switch_account_outlined,
                '切换账号',
                state.accountSession.available.length > 1
                    ? '本机还有 ${state.accountSession.available.length - 1} 个其他账号'
                    : '使用另一个已注册邮箱登录',
                () => _prepareLogin(null),
              ),
              _manageAction(
                Icons.person_add_alt_1_outlined,
                '创建新账号',
                '新账号拥有独立的收藏、追番、历史和偏好',
                _startRegistration,
              ),
              _manageAction(
                Icons.download_outlined,
                '导出我的账号数据',
                '保存为 JSON，包含云端资料、收藏、历史与本人发布内容',
                _exportAccountData,
              ),
              _manageAction(
                Icons.logout_rounded,
                '退出登录',
                '账号数据会保留，下次登录可继续使用',
                _signOut,
              ),
              _manageAction(
                Icons.delete_forever_outlined,
                '清除此设备的账号数据',
                '云端账号会保留，本机收藏与历史将被删除',
                () => _confirmRemoval(account, _RemovalTarget.device),
              ),
              _manageAction(
                Icons.person_off_outlined,
                '永久删除云端账号',
                '7 天内可撤销；私有数据删除，公开内容匿名保留',
                () => _confirmRemoval(account, _RemovalTarget.cloud),
              ),
            ],
          ),
        ),
        if (state.accountSession.available.length > 1) ...[
          const SizedBox(height: 14),
          _KnownAccountsCard(
            accounts: state.accountSession.available,
            currentId: account.id,
            onSelected: _prepareLogin,
          ),
        ],
      ],
    );
  }

  Widget _manageAction(
    IconData icon,
    String title,
    String subtitle,
    VoidCallback action,
  ) {
    return InkWell(
      onTap: _busy ? null : action,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          children: [
            Icon(icon, color: context.ink),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 3,
                children: [
                  Text(
                    title,
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: context.ink,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                  Text(
                    subtitle,
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: context.inkMuted),
                  ),
                ],
              ),
            ),
            Icon(Icons.chevron_right_rounded, color: context.inkMuted),
          ],
        ),
      ),
    );
  }

  Widget _accountForm({
    required SectionTitle heading,
    required List<Widget> fields,
    required List<Widget> actions,
    String? notice,
    WrapCrossAlignment actionAlignment = WrapCrossAlignment.start,
    List<Widget> below = const [_CloudAccountNotice()],
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppPanel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              heading,
              const SizedBox(height: 18),
              for (final (index, field) in fields.indexed) ...[
                if (index != 0) const SizedBox(height: 12),
                field,
              ],
              if (notice != null) ...[
                const SizedBox(height: 14),
                Text(
                  notice,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: context.inkMuted,
                    height: 1.45,
                  ),
                ),
              ],
              const SizedBox(height: 18),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                crossAxisAlignment: actionAlignment,
                children: actions,
              ),
            ],
          ),
        ),
        for (final child in below) ...[const SizedBox(height: 14), child],
      ],
    );
  }

  TextField _field(
    TextEditingController controller,
    String label, {
    required List<String> autofillHints,
    String? hint,
    TextInputType? keyboardType,
    bool obscureText = false,
    Widget? suffixIcon,
    VoidCallback? submit,
  }) {
    return TextField(
      controller: controller,
      enabled: !_busy,
      keyboardType: keyboardType,
      textInputAction: submit == null
          ? TextInputAction.next
          : TextInputAction.done,
      obscureText: obscureText,
      autocorrect: false,
      enableSuggestions: !obscureText,
      autofillHints: autofillHints,
      onSubmitted: submit == null ? null : (_) => submit(),
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        suffixIcon: suffixIcon,
      ),
    );
  }

  Widget _nicknameField({VoidCallback? submit}) => _field(
    _nickname,
    '昵称',
    hint: '2 到 24 个字符',
    autofillHints: const [AutofillHints.name],
    submit: submit,
  );

  Widget _emailField({bool registering = false}) => _field(
    _email,
    '邮箱',
    hint: 'name@example.com',
    keyboardType: TextInputType.emailAddress,
    autofillHints: registering
        ? const [AutofillHints.newUsername, AutofillHints.email]
        : const [AutofillHints.username, AutofillHints.email],
  );

  Widget _codeField() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      spacing: 10,
      children: [
        Expanded(
          child: _field(
            _verificationCode,
            '邮箱验证码',
            hint: '6 位数字',
            keyboardType: TextInputType.number,
            autofillHints: const [AutofillHints.oneTimeCode],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 1),
          child: OutlinedButton(
            onPressed: _busy ? null : _requestCode,
            child: const Text('发送验证码'),
          ),
        ),
      ],
    );
  }

  Widget _passwordField(
    TextEditingController controller,
    String label, {
    bool newPassword = false,
    String? hint,
    bool toggle = true,
    VoidCallback? submit,
  }) {
    return _field(
      controller,
      label,
      hint: hint,
      obscureText: !_showPassword,
      autofillHints: newPassword
          ? const [AutofillHints.newPassword]
          : const [AutofillHints.password],
      submit: submit,
      suffixIcon: toggle ? _passwordVisibilityButton() : null,
    );
  }

  List<Widget> _passwordPair(
    VoidCallback submit, {
    bool registering = false,
    bool showToggle = true,
  }) {
    final label = registering ? '密码' : '新密码';
    return [
      _passwordField(
        _newPassword,
        label,
        newPassword: true,
        hint: '至少 8 个字符',
        toggle: showToggle,
      ),
      _passwordField(
        _confirmNewPassword,
        '确认$label',
        newPassword: true,
        toggle: false,
        submit: submit,
      ),
    ];
  }

  Widget _submitButton(
    IconData icon,
    String label,
    String pending,
    VoidCallback submit,
  ) {
    return FilledButton.icon(
      onPressed: _busy ? null : submit,
      icon: _busy
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(icon),
      label: Text(_busy ? pending : label),
    );
  }

  Widget _textButton(String label, VoidCallback action) =>
      TextButton(onPressed: _busy ? null : action, child: Text(label));

  Widget _buildLogin(LocalAccountSession session) {
    return _accountForm(
      heading: SectionTitle(
        title: session.isSignedIn ? '切换账号' : '登录',
        subtitle: '使用邮箱和密码登录云端账号',
        icon: Icons.login_rounded,
      ),
      fields: [
        _emailField(),
        _passwordField(_currentPassword, '密码', submit: _login),
      ],
      actionAlignment: WrapCrossAlignment.center,
      actions: [
        _submitButton(Icons.login_rounded, '登录', '正在验证', _login),
        _textButton('创建新账号', _startRegistration),
        _textButton('忘记密码', () => _selectMode(_AccountPageMode.resetPassword)),
        if (session.isSignedIn) _textButton('返回当前账号', _returnToManage),
      ],
      below: [
        if (session.available.isNotEmpty)
          _KnownAccountsCard(
            accounts: session.available,
            currentId: session.current?.id,
            onSelected: _prepareLogin,
          ),
        const _CloudAccountNotice(),
      ],
    );
  }

  Widget _verificationForm(LocalAccountSession session) {
    final registering = _mode == _AccountPageMode.register;
    final submit = registering ? _register : _resetPassword;
    final icon = registering
        ? Icons.person_add_alt_1_rounded
        : Icons.lock_reset_rounded;
    final registrationNotice = session.available.isEmpty
        ? '创建账号后，你现在的收藏、追番、历史和下载会转入新账号，游客空间会被清空。'
        : '新账号会从空白资料开始，不会看到其他账号的收藏、历史和个人偏好。';
    return _accountForm(
      heading: SectionTitle(
        title: registering ? '创建账号' : '重置密码',
        subtitle: registering ? '通过邮箱验证码创建云端账号' : '通过注册邮箱验证身份并设置新密码',
        icon: icon,
      ),
      fields: [
        if (registering) _nicknameField(),
        _emailField(registering: registering),
        _codeField(),
        ..._passwordPair(submit, registering: registering),
      ],
      notice: registering
          ? registrationNotice
          : '重置成功后，该账号在其他设备上的登录状态会全部失效，需要使用新密码重新登录。',
      actions: [
        _submitButton(
          icon,
          registering ? '创建并登录' : '确认重置',
          registering ? '正在创建' : '正在重置',
          submit,
        ),
        if (session.isSignedIn)
          _textButton('取消', _returnToManage)
        else
          _textButton(
            registering ? '已有账号，去登录' : '返回登录',
            () => _selectMode(_AccountPageMode.login),
          ),
      ],
    );
  }

  Widget _buildChangePassword() {
    return _accountForm(
      heading: const SectionTitle(
        title: '修改密码',
        subtitle: '修改成功后，下次登录请使用新密码',
        icon: Icons.password_rounded,
      ),
      fields: [
        _passwordField(_currentPassword, '当前密码'),
        ..._passwordPair(_changePassword, showToggle: false),
      ],
      actions: [
        FilledButton.icon(
          onPressed: _busy ? null : _changePassword,
          icon: const Icon(Icons.check_rounded),
          label: Text(_busy ? '正在修改' : '确认修改'),
        ),
        _textButton('取消', _returnToManage),
      ],
      below: const [],
    );
  }

  IconButton _passwordVisibilityButton() {
    return IconButton(
      tooltip: _showPassword ? '隐藏密码' : '显示密码',
      onPressed: () => setState(() => _showPassword = !_showPassword),
      icon: Icon(
        _showPassword
            ? Icons.visibility_off_outlined
            : Icons.visibility_outlined,
      ),
    );
  }

  LocalAccount? get _currentAccount =>
      ref.read(animeControllerProvider).value?.accountSession.current;

  void _bindAccount(LocalAccount? account) {
    if (_boundAccountId != account?.id) _loadAccount(account);
  }

  void _loadAccount(LocalAccount? account) {
    _boundAccountId = account?.id;
    _nickname.text = account?.nickname ?? '';
    _email.text = account?.email ?? '';
    _openForm(
      account == null ? _AccountPageMode.login : _AccountPageMode.manage,
    );
  }

  void _openForm(_AccountPageMode mode) {
    for (final controller in _secretFields) {
      controller.clear();
    }
    _showPassword = false;
    _mode = mode;
  }

  void _selectMode(_AccountPageMode mode) {
    setState(() {
      _notice = null;
      _openForm(mode);
    });
  }

  void _prepareLogin(LocalAccount? account) {
    if (_busy) return;
    _email.text = account?.email ?? '';
    _selectMode(_AccountPageMode.login);
  }

  void _returnToManage() {
    final account = _currentAccount;
    if (account == null) return;
    setState(() {
      _notice = null;
      _loadAccount(account);
    });
  }

  Future<void> _login() {
    final email = _email.text;
    final password = _currentPassword.text;
    return _runAccountAction(
      (controller) async {
        await controller.loginAccount(email: email, password: password);
        return '登录成功，已切换到该账号';
      },
      successMode: _AccountPageMode.manage,
      onPending: (error) async {
        final shouldCancel = await confirmAction(
          context,
          title: '账号正在删除冷静期',
          message:
              '账号计划于 ${_formatDeletionDeadline(error.dueAt)} 永久删除。'
              '截止前可以撤销，撤销后会立即恢复登录。',
          confirm: '撤销删除并登录',
          cancel: '暂不撤销',
        );
        if (!mounted) return;
        if (!shouldCancel) {
          setState(() => _notice = (text: '账号仍处于删除冷静期', failed: false));
          _revealMessage();
          return;
        }
        await _runAccountAction(
          (controller) async {
            await controller.cancelCloudAccountDeletionAndLogin(
              email: email,
              password: password,
            );
            return '账号删除已撤销，登录已恢复';
          },
          successMode: _AccountPageMode.manage,
          failure: '撤销没有完成，请稍后重试',
        );
      },
    );
  }

  bool _passwordsMatch({bool registering = false}) {
    if (_newPassword.text == _confirmNewPassword.text) return true;
    setState(
      () => _notice = (
        text: registering ? '两次输入的密码不一致' : '两次输入的新密码不一致',
        failed: true,
      ),
    );
    return false;
  }

  Future<void> _register() async {
    if (!_passwordsMatch(registering: true)) return;
    await _runAccountAction((controller) async {
      await controller.registerAccount(
        email: _email.text,
        nickname: _nickname.text,
        password: _newPassword.text,
        verificationCode: _verificationCode.text,
      );
      return '账号已创建并登录';
    }, successMode: _AccountPageMode.manage);
  }

  Future<void> _requestCode() => _runAccountAction((controller) async {
    if (_mode == _AccountPageMode.register) {
      await controller.requestRegistrationCode(_email.text);
    } else {
      await controller.requestPasswordResetCode(_email.text);
    }
    return '验证码已发送，请检查邮箱（10 分钟内有效）';
  });

  Future<void> _resetPassword() async {
    if (!_passwordsMatch()) return;
    await _runAccountAction((controller) async {
      await controller.resetAccountPassword(
        email: _email.text,
        verificationCode: _verificationCode.text,
        newPassword: _newPassword.text,
      );
      return '密码已重置，请使用新密码登录';
    }, successMode: _AccountPageMode.login);
  }

  Future<void> _saveNickname(AnimeState state) =>
      _runAccountAction((controller) async {
        await controller.updateProfile(
          state.profile.copyWith(nickname: _nickname.text),
        );
        return '昵称已更新';
      }, successMode: _AccountPageMode.manage);

  Future<void> _changePassword() async {
    if (!_passwordsMatch()) return;
    await _runAccountAction((controller) async {
      await controller.changeAccountPassword(
        currentPassword: _currentPassword.text,
        newPassword: _newPassword.text,
      );
      return '密码已修改';
    }, successMode: _AccountPageMode.manage);
  }

  Future<void> _signOut() => _runAccountAction((controller) async {
    await controller.signOutAccount();
    return '已退出登录，当前进入游客空间';
  }, successMode: _AccountPageMode.login);

  Future<void> _retryPendingCleanup() {
    final signedIn = _currentAccount != null;
    return _runAccountAction(
      (controller) async {
        await controller.retryPendingAccountCleanup();
        return '上次删除的账号数据已清理完成';
      },
      successMode: signedIn ? _AccountPageMode.manage : _AccountPageMode.login,
    );
  }

  Future<void> _confirmRemoval(
    LocalAccount account,
    _RemovalTarget target,
  ) async {
    final cloud = target == _RemovalTarget.cloud;
    final owner = ref.read(animeControllerProvider.notifier);
    final version = owner.accountContextVersion;
    var input = '';
    final confirmed = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        void submit(String value) {
          if (value.isNotEmpty) Navigator.of(dialogContext).pop(value);
        }

        return AlertDialog(
          scrollable: cloud,
          title: Text(cloud ? '永久删除云端账号？' : '清除此设备的账号数据？'),
          content: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: cloud ? 440 : 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (cloud) ...[
                  Text('“${account.nickname}”会立即冻结并退出所有设备。'),
                  const SizedBox(height: 10),
                  const Text(
                    '• 7 天内可使用邮箱和密码登录并撤销\n'
                    '• 期满删除云端收藏、历史、互动和账号资料\n'
                    '• 帖子、评论、弹幕及其图片会匿名保留\n'
                    '• 此设备上的本地数据不会自动删除',
                  ),
                ] else
                  Text(
                    '将删除“${account.nickname}”保存在此设备上的收藏、历史、偏好、下载记录和私密源配置，并退出登录。云端账号不会被删除。',
                  ),
                const SizedBox(height: 16),
                TextField(
                  onChanged: (value) => input = value,
                  autofocus: true,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  autofillHints: const [AutofillHints.password],
                  textInputAction: TextInputAction.done,
                  onSubmitted: submit,
                  decoration: const InputDecoration(labelText: '输入当前密码确认'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => submit(input),
              child: Text(cloud ? '进入 7 天冷静期' : '确认清除'),
            ),
          ],
        );
      },
    );
    if (confirmed == null || confirmed.isEmpty || !mounted) return;
    // A confirmation belongs to the account and session that opened it.
    if (!identical(owner, ref.read(animeControllerProvider.notifier)) ||
        !owner.isAccountContextCurrent(version) ||
        ref.read(animeControllerProvider).value?.accountSession.current?.id !=
            account.id) {
      return;
    }
    await _runAccountAction(
      (controller) async {
        if (!cloud) {
          await controller.deleteCurrentAccount(password: confirmed);
          return '此设备上的账号数据已清除，云端账号仍然保留';
        }
        final schedule = await controller.requestCloudAccountDeletion(
          password: confirmed,
        );
        return '删除申请已提交，计划于 ${_formatDeletionDeadline(schedule.dueAt)} 完成；截止前可登录撤销';
      },
      successMode: _AccountPageMode.login,
      failure: cloud ? '删除申请没有完成，请稍后重试' : '操作没有完成，请稍后重试',
    );
  }

  Future<void> _exportAccountData() => _runAccountAction((controller) async {
    final bytes = await controller.exportCurrentAccountData();
    final day = DateTime.now().toUtc().toIso8601String().substring(0, 10);
    final savedPath = await FilePicker.saveFile(
      dialogTitle: '导出 Zeluna 账号数据',
      fileName: 'zeluna-account-data-$day.json',
      type: FileType.custom,
      allowedExtensions: const ['json'],
      bytes: bytes,
    );
    return kIsWeb || savedPath != null ? '账号数据已导出' : '已取消导出';
  }, failure: '无法保存账号数据，请检查存储权限后重试');

  Future<void> _runAccountAction(
    Future<String> Function(AnimeController) action, {
    _AccountPageMode? successMode,
    String failure = '操作没有完成，请稍后重试',
    Future<void> Function(AccountDeletionPendingException)? onPending,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final message = await action(ref.read(animeControllerProvider.notifier));
      if (!mounted) return;
      setState(() {
        _busy = false;
        if (successMode != null) _openForm(successMode);
        _notice = (text: message, failed: false);
      });
    } catch (error) {
      if (!mounted) return;
      if (error is AccountDeletionPendingException &&
          error.canCancel &&
          onPending != null) {
        setState(() => _busy = false);
        await onPending(error);
        return;
      }
      setState(() {
        _busy = false;
        _notice = (
          text: error is AccountException ? error.message : failure,
          failed: true,
        );
      });
    }
    _revealMessage();
  }

  void _revealMessage() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _scrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    });
  }

  void _startRegistration() {
    _email.clear();
    _nickname.clear();
    _selectMode(_AccountPageMode.register);
  }
}

String _formatDeletionDeadline(DateTime value) {
  final local = value.toLocal();
  String twoDigits(int number) => number.toString().padLeft(2, '0');
  return '${local.year}-${twoDigits(local.month)}-${twoDigits(local.day)} '
      '${twoDigits(local.hour)}:${twoDigits(local.minute)}（本地时间）';
}

String _syncStatusLabel(SyncStatus status) => switch (status.phase) {
  SyncPhase.localOnly => '仅保存在本机',
  SyncPhase.checking => '正在检查同步',
  SyncPhase.pending =>
    status.pendingMutations == 0 ? '等待同步' : '${status.pendingMutations} 项等待同步',
  SyncPhase.synced => '已同步',
  SyncPhase.offline =>
    status.pendingMutations == 0
        ? '离线使用本机缓存'
        : '离线，${status.pendingMutations} 项待同步',
  SyncPhase.expired => '登录已失效，待重新登录同步',
  SyncPhase.error => '同步需要重试',
};

class _AccountStatusCard extends ConsumerWidget {
  const _AccountStatusCard({required this.session});
  final LocalAccountSession session;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final syncStatus =
        ref.watch(animeControllerProvider.select((s) => s.value?.syncStatus)) ??
        const SyncStatus.localOnly();
    final account = session.current;
    final veryCompact = MediaQuery.sizeOf(context).width < 380;
    return AppPanel(
      borderColor: account == null ? AppColors.border : AppColors.borderBright,
      child: Row(
        children: [
          CircleAvatar(
            radius: veryCompact ? 25 : 30,
            backgroundColor: account == null
                ? AppColors.panelHigh
                : AppColors.primary,
            child: Text(
              account?.avatarText ?? '游',
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
          SizedBox(width: veryCompact ? 12 : 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  account?.nickname ?? '游客模式',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    color: context.ink,
                    fontWeight: FontWeight.w900,
                  ),
                ),
                if (account != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    _syncStatusLabel(syncStatus),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color:
                          syncStatus.phase == SyncPhase.expired ||
                              syncStatus.phase == SyncPhase.error
                          ? context.ink
                          : context.inkMuted,
                    ),
                  ),
                ],
                const SizedBox(height: 4),
                Text(
                  account == null
                      ? '尚未登录，当前使用独立的游客空间'
                      : '${account.email}  ·  UID ${account.shortId}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: context.inkMuted,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
          if (!veryCompact) ...[
            const SizedBox(width: 10),
            SmallBadge(
              label: account == null ? '未登录' : _syncStatusLabel(syncStatus),
              active: syncStatus.phase == SyncPhase.synced,
            ),
          ],
        ],
      ),
    );
  }
}

class _KnownAccountsCard extends StatelessWidget {
  const _KnownAccountsCard({
    required this.accounts,
    required this.currentId,
    required this.onSelected,
  });

  final List<LocalAccount> accounts;
  final String? currentId;
  final ValueChanged<LocalAccount> onSelected;

  @override
  Widget build(BuildContext context) {
    return AppPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionTitle(
            title: '此设备保存的账号',
            subtitle: '共 ${accounts.length} 个，切换时仍需输入密码',
            icon: Icons.people_outline_rounded,
          ),
          const SizedBox(height: 12),
          for (final account in accounts)
            InkWell(
              onTap: account.id == currentId ? null : () => onSelected(account),
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 20,
                      backgroundColor: account.id == currentId
                          ? AppColors.primary
                          : Theme.of(context).colorScheme.surfaceContainerHigh,
                      child: Text(
                        account.avatarText,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            account.nickname,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelLarge
                                ?.copyWith(
                                  color: context.ink,
                                  fontWeight: FontWeight.w900,
                                ),
                          ),
                          Text(
                            _maskEmail(account.email),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: context.inkMuted),
                          ),
                        ],
                      ),
                    ),
                    if (account.id == currentId)
                      const SmallBadge(label: '当前', active: true)
                    else
                      Icon(Icons.login_rounded, color: context.inkMuted),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _CloudAccountNotice extends StatelessWidget {
  const _CloudAccountNotice();

  @override
  Widget build(BuildContext context) {
    return AppPanel(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12,
        children: [
          const Icon(Icons.cloud_done_outlined, color: AppColors.primary),
          Expanded(
            child: Text(
              '同一个邮箱可以在安卓和 Windows 上登录。登录信息保存在系统的加密存储里。收藏、追番、历史和播放进度会同步到账号；下载的视频和你自己填写的来源账号信息只留在本机，不会上传。',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: context.inkMuted,
                height: 1.45,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PendingCleanupNotice extends StatelessWidget {
  const _PendingCleanupNotice({required this.busy, required this.onRetry});

  final bool busy;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return AppPanel(
      borderColor: context.ink.withValues(alpha: 0.7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12,
        children: [
          Icon(Icons.cleaning_services_outlined, color: context.ink),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '有账号文件尚未清理完成',
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: context.ink,
                    fontWeight: FontWeight.w900,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '通常是文件正被其他程序占用；这不会阻止你使用或创建其他账号。',
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: context.inkMuted),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: busy ? null : onRetry,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('重新清理'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MessageBanner extends StatelessWidget {
  const _MessageBanner({
    required this.message,
    required this.color,
    required this.icon,
  });

  final String message;
  final Color color;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      liveRegion: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withValues(alpha: 0.45)),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 10,
            children: [
              Icon(icon, color: color, size: 20),
              Expanded(
                child: Text(
                  message,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: color,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _maskEmail(String email) {
  final separator = email.indexOf('@');
  if (separator <= 0 || separator == email.length - 1) return '***';
  final local = email.substring(0, separator);
  final domain = email.substring(separator + 1);
  final visible = local.runes.isEmpty
      ? ''
      : String.fromCharCode(local.runes.first);
  return '$visible***@$domain';
}
