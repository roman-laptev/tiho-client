/// Подпись версии клиента для интерфейса («ver. 1.2.1 (4) release»).
///
/// Строка показывается последней (неактивной) строкой меню «три точки» в
/// списке чатов: так на устройстве видно, какая версия и какая сборка
/// (release/debug/profile) запущены.
library;

import 'package:flutter/foundation.dart' show kProfileMode, kReleaseMode;

/// Режим текущей сборки: `release`, `profile` или `debug`.
///
/// `flutter build ... --release` даёт release, `flutter run` — debug.
const String appBuildMode = kReleaseMode
    ? 'release'
    : (kProfileMode ? 'profile' : 'debug');

/// Собрать подпись версии: «ver. 1.2.1 (4) release».
///
/// [version] и [buildNumber] приходят из артефакта сборки (`version:` в
/// pubspec.yaml → Android versionName/versionCode, Linux version.json).
/// Пустые значения заменяются прочерком, чтобы подпись не выглядела
/// поломанной, если плагин не смог прочитать данные.
String formatAppVersion({
  required String version,
  required String buildNumber,
  required String mode,
}) {
  final v = version.trim();
  final b = buildNumber.trim();
  return [
    'ver.',
    v.isEmpty ? '—' : v,
    if (b.isNotEmpty) '($b)',
    mode,
  ].join(' ');
}
