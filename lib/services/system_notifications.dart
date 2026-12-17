import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Системные уведомления macOS (Notification Center).
///
/// На других платформах методы — no-op: там работают штатные in-app
/// баннеры/уведомления ОС приложения.
class SystemNotifications {
  SystemNotifications._();

  static const MethodChannel _channel = MethodChannel('tiho/notifications');

  static bool _permissionRequested = false;
  static bool _permissionGranted = false;

  /// Платформу берём из `defaultTargetPlatform`, а не из `Platform.isMacOS`:
  /// так ветку можно покрыть юнит-тестами (`debugDefaultTargetPlatformOverride`).
  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  /// Сброс закэшированного разрешения — только для тестов.
  @visibleForTesting
  static void debugResetPermission() {
    _permissionRequested = false;
    _permissionGranted = false;
  }

  /// Регистрирует канал и обработчик нажатия на системное уведомление.
  static void init({required void Function(String chatId) onTap}) {
    if (!isSupported) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'notificationTap') {
        final args = call.arguments;
        final chatId = args is Map ? args['chatId'] as String? : null;
        if (chatId != null && chatId.isNotEmpty) {
          onTap(chatId);
        }
      }
      return null;
    });
  }

  /// Запрашивает разрешение на уведомления (один раз за запуск).
  static Future<bool> requestPermission() async {
    if (!isSupported) return false;
    if (_permissionRequested) return _permissionGranted;
    _permissionRequested = true;
    try {
      _permissionGranted =
          await _channel.invokeMethod<bool>('requestPermission') ?? false;
    } catch (e) {
      debugPrint('SystemNotifications permission error: $e');
      _permissionGranted = false;
    }
    return _permissionGranted;
  }

  /// Показывает системное уведомление macOS.
  ///
  /// Если Notification Center недоступен (например, на macOS 27 для ad-hoc
  /// подписи), нативная часть сама включает fallback: звук, Dock-бейдж и
  /// подпрыгивание иконки.
  static Future<void> show({
    required String title,
    required String body,
    required String chatId,
  }) async {
    if (!isSupported) return;
    // Пытаемся получить разрешение один раз; даже при отказе/ошибке всё равно
    // вызываем show — Swift сам покажет fallback-сигнал.
    await requestPermission();
    try {
      await _channel.invokeMethod<void>('show', {
        'title': title,
        'body': body,
        'chatId': chatId,
      });
    } catch (e) {
      debugPrint('SystemNotifications show error: $e');
    }
  }
}
