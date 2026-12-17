import 'app_update_models.dart';

Future<void> withUpdateLock(String path, Future<void> Function() action) =>
    throw const UpdateFailure('unsupported_platform', '当前平台不支持 Windows 安装器');
