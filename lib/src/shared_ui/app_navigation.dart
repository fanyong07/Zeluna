import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

class UnavailableContentPage extends StatelessWidget {
  const UnavailableContentPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      leading: BackButton(onPressed: () => safeNavigateBack(context)),
    ),
    body: const Center(child: Text('当前内容不可用')),
  );
}

void safeNavigateBack(BuildContext context, {String fallbackRoute = '/'}) {
  final navigator = Navigator.of(context);
  if (navigator.canPop()) {
    navigator.pop();
    return;
  }
  GoRouter.of(context).go(fallbackRoute);
}

/// Only an explicit affirmative action grants permission. Dismissing the
/// dialog has the same effect as cancelling. The caller owns any subsequent
/// account, lifetime or configuration checks.
Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  required String message,
  required String confirm,
  String cancel = '取消',
  Key? confirmKey,
  bool emphasize = true,
}) async {
  final result = await showDialog<bool>(
    context: context,
    builder: (dialog) {
      void finish(bool approved) => Navigator.of(dialog).pop(approved);
      return AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(onPressed: () => finish(false), child: Text(cancel)),
          if (emphasize)
            FilledButton(
              key: confirmKey,
              onPressed: () => finish(true),
              child: Text(confirm),
            )
          else
            TextButton(
              key: confirmKey,
              onPressed: () => finish(true),
              child: Text(confirm),
            ),
        ],
      );
    },
  );
  return result == true;
}
