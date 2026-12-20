import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Управление оптимизацией батареи Android (фоновая работа FGS).
///
/// Некоторые прошивки (HyperOS/MIUI, EMUI и др.) морозят в фоне даже
/// foreground service, пока приложение не исключено из оптимизации батареи —
/// тогда сообщения в фоне перестают приходить. Здесь:
/// - проверка статуса ([isIgnoringBatteryOptimizations]);
/// - системный диалог «Отключить оптимизацию батареи?»
///   ([requestDisableBatteryOptimization]);
/// - переход на OEM-страницу «Автозапуск» ([openAutoStartSettings]).
///
/// Нативный канал `tiho/battery` регистрируется в `MainActivity` (Kotlin).
/// На других платформах все методы — no-op.
class BatteryOptimization {
  BatteryOptimization._();

  static const MethodChannel _channel = MethodChannel('tiho/battery');

  /// Платформа поддерживает управление (только Android).
  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Исключено ли приложение из оптимизации батареи.
  ///
  /// true — система не ограничивает фоновую работу. На других платформах
  /// таких ограничений нет — тоже true. При ошибке канала тоже true: не
  /// дёргаем пользователя ложным диалогом.
  static Future<bool> isIgnoringBatteryOptimizations() async {
    if (!isSupported) return true;
    try {
      return await _channel.invokeMethod<bool>(
            'isIgnoringBatteryOptimizations',
          ) ??
          true;
    } catch (e) {
      debugPrint('BatteryOptimization status error: $e');
      return true;
    }
  }

  /// Показывает системный диалог «Отключить оптимизацию батареи?».
  ///
  /// true — диалог (или список настроек оптимизации) открыт; false — прошивка
  /// не дала открыть (тогда имеет смысл предложить [openAutoStartSettings]).
  static Future<bool> requestDisableBatteryOptimization() async {
    if (!isSupported) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'requestDisableBatteryOptimization',
          ) ??
          false;
    } catch (e) {
      debugPrint('BatteryOptimization request error: $e');
      return false;
    }
  }

  /// Открывает OEM-страницу «Автозапуск» (Xiaomi/HyperOS, Huawei, Oppo, Vivo,
  /// Samsung и др.); фоллбек нативной стороны — страница приложения в
  /// системных настройках.
  static Future<bool> openAutoStartSettings() async {
    if (!isSupported) return false;
    try {
      return await _channel.invokeMethod<bool>('openAutoStartSettings') ??
          false;
    } catch (e) {
      debugPrint('BatteryOptimization autostart error: $e');
      return false;
    }
  }
}
