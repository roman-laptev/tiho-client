import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/battery_optimization.dart';
import 'notifications_provider.dart';

/// Ключ prefs: пользователю уже предлагали отключить оптимизацию батареи.
/// Храним, чтобы не показывать диалог при каждом запуске.
const String kBatteryOptimizationPromptedKey = 'battery_optimization_prompted';

/// Статус «приложение исключено из оптимизации батареи» (Android).
///
/// true — фон не ограничивается (или не Android); false — оптимизация
/// включена. Инвалидируйте (`ref.invalidate`), чтобы перечитать статус после
/// возврата из системных настроек.
final batteryOptimizationIgnoringProvider = FutureProvider<bool>((ref) async {
  return BatteryOptimization.isIgnoringBatteryOptimizations();
});

/// Нужно ли показать диалог «отключите оптимизацию батареи».
///
/// Диалог показывается один раз: только если это Android, включены фоновые
/// уведомления, оптимизация батареи включена и мы ещё не спрашивали. Факт
/// показа сохраняется в prefs сразу до показа — после «Позже» повторно не
/// просим (пункт в настройках остаётся доступным вручную).
class BatteryOptimizationPromptNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  /// Проверяет условия и, если нужно, поднимает флаг показа диалога.
  Future<void> maybePrompt() async {
    if (state) return;
    if (!BatteryOptimization.isSupported) return;
    if (!ref.read(backgroundNotificationsEnabledProvider)) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(kBatteryOptimizationPromptedKey) ?? false) return;
      // Уже отключено — просить не о чем.
      final ignoring =
          await BatteryOptimization.isIgnoringBatteryOptimizations();
      if (ignoring) return;
      // Записываем ДО показа: если пользователь закроет диалог или
      // приложение, при следующем запуске повторно не спрашиваем.
      await prefs.setBool(kBatteryOptimizationPromptedKey, true);
      state = true;
    } catch (_) {
      // prefs/канал недоступны — просто не показываем диалог.
    }
  }

  /// Диалог обработан — сбрасываем флаг.
  void dismiss() => state = false;
}

final batteryOptimizationPromptProvider =
    NotifierProvider<BatteryOptimizationPromptNotifier, bool>(
      BatteryOptimizationPromptNotifier.new,
    );
