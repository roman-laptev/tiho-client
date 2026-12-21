import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../services/app_version.dart';

/// Загрузчик сведений о сборке.
///
/// Вынесен в отдельный провайдер, чтобы в тестах подменять плагин без
/// нативного канала (`PackageInfo.fromPlatform` в тестах недоступен).
final packageInfoLoaderProvider = Provider<Future<PackageInfo> Function()>(
  (ref) => PackageInfo.fromPlatform,
);

/// Подпись версии клиента для строки «Настройки» в списке чатов:
/// «ver. 1.2.1 (4) release».
///
/// Версия и номер сборки читаются из самого артефакта (Android:
/// versionName/versionCode из манифеста, Linux:
/// data/flutter_assets/version.json) — Flutter генерирует их из `version:`
/// в pubspec.yaml, поэтому после бампа версии в pubspec подпись меняется
/// сама, без `--dart-define`. Если плагин недоступен (например, в
/// widget-тестах), показываем прочерк вместо версии.
final appVersionProvider = FutureProvider<String>((ref) async {
  final load = ref.watch(packageInfoLoaderProvider);
  try {
    final info = await load();
    return formatAppVersion(
      version: info.version,
      buildNumber: info.buildNumber,
      mode: appBuildMode,
    );
  } catch (_) {
    return formatAppVersion(version: '', buildNumber: '', mode: appBuildMode);
  }
});
