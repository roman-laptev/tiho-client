/// Удержание экрана включённым, пока идёт видеозвонок.
///
/// Пока пользователь смотрит видеозвонок (собеседника или своё превью),
/// системный таймаут не должен гасить и блокировать экран. Аудиозвонок экран
/// не удерживает — он гаснет как обычно.
///
/// Реализация — пакет `wakelock_plus`:
/// - Android/iOS — нативный флаг экрана (`FLAG_KEEP_SCREEN_ON` /
///   `idleTimerDisabled`);
/// - Linux — `org.freedesktop.portal.Inhibit` через D-Bus
///   (xdg-desktop-portal), нативной регистрации плагина не требуется;
/// - macOS/Windows — свои плагины пакета.
///
/// В тестах подменяется фейком (см. `callWakeLockProvider` в
/// `call_provider.dart`).
library;

import 'package:flutter/foundation.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// «Не гасить экран» на время видеозвонка.
abstract class CallWakeLock {
  /// Включить удержание экрана (идемпотентно).
  Future<void> enable();

  /// Выключить удержание экрана (идемпотентно).
  Future<void> disable();
}

/// Платформенная реализация поверх `wakelock_plus`.
class PlatformCallWakeLock implements CallWakeLock {
  /// Удержание включено нами: плагин не считает ссылки, поэтому выключаем
  /// только то, что включили сами (иначе погасили бы чужой wakelock —
  /// например, от `chewie` при проигрывании видео в чате).
  bool _enabled = false;

  @override
  Future<void> enable() async {
    if (_enabled) return;
    _enabled = true;
    try {
      await WakelockPlus.enable();
    } catch (e) {
      // Платформа не дала удержать экран (Linux без xdg-desktop-portal и
      // т.п.) — звонок продолжаем, экран просто гаснет по таймауту.
      debugPrint('CallWakeLock enable error: $e');
    }
  }

  @override
  Future<void> disable() async {
    if (!_enabled) return;
    _enabled = false;
    try {
      await WakelockPlus.disable();
    } catch (e) {
      debugPrint('CallWakeLock disable error: $e');
    }
  }
}
