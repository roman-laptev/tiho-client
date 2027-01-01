import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/system_notifications.dart';

/// Ключ prefs: пользователю уже предлагали разрешить полноэкранные
/// уведомления (звонок на заблокированном экране). Храним, чтобы не показывать
/// диалог при каждом запуске.
const String kFullScreenIntentPromptedKey = 'full_screen_intent_prompted';

/// Статус «разрешены ли полноэкранные уведомления» (Android).
///
/// true — разрешено (или не Android / версия Android ниже 14, где разрешение
/// установочное); false — пользователь разрешение не выдал, звонок на
/// заблокированном экране показывается обычным уведомлением с кнопками.
/// Инвалидируйте (`ref.invalidate`), чтобы перечитать статус после возврата из
/// системных настроек.
final fullScreenIntentAllowedProvider = FutureProvider<bool>((ref) async {
  return SystemNotifications.canUseFullScreenIntent();
});

/// Нужно ли показать диалог «разрешите звонки на заблокированном экране».
///
/// Диалог показывается один раз: только на Android, только если разрешения
/// нет и мы ещё не спрашивали. Факт показа сохраняется в prefs сразу до
/// показа — после «Позже» повторно не просим (пункт в настройках остаётся
/// доступным вручную).
class FullScreenIntentPromptNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  /// Проверяет условия и, если нужно, поднимает флаг показа диалога.
  Future<void> maybePrompt() async {
    if (state) return;
    if (!SystemNotifications.isAndroid) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(kFullScreenIntentPromptedKey) ?? false) return;
      // Уже разрешено — просить не о чем.
      final allowed = await SystemNotifications.canUseFullScreenIntent();
      if (allowed) return;
      // Записываем ДО показа: если пользователь закроет диалог или
      // приложение, при следующем запуске повторно не спрашиваем.
      await prefs.setBool(kFullScreenIntentPromptedKey, true);
      state = true;
    } catch (_) {
      // prefs/канал недоступны — просто не показываем диалог.
    }
  }

  /// Диалог обработан — сбрасываем флаг.
  void dismiss() => state = false;
}

final fullScreenIntentPromptProvider =
    NotifierProvider<FullScreenIntentPromptNotifier, bool>(
      FullScreenIntentPromptNotifier.new,
    );
