import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Системные уведомления: macOS (Notification Center) и Android.
///
/// На других платформах методы — no-op: там работают штатные in-app
/// баннеры/уведомления ОС приложения.
///
/// Android дополнительно:
/// - `getInitialChatId` — холодный старт по тапу на уведомление (chatId
///   лежит в intent запуска MainActivity);
/// - канал `tiho/background` — управление foreground service, который держит
///   WebSocket в фоне (собственные пуши без FCM).
class SystemNotifications {
  SystemNotifications._();

  static const MethodChannel _channel = MethodChannel('tiho/notifications');

  /// Канал управления foreground service Android (start/stop).
  static const MethodChannel _backgroundChannel = MethodChannel(
    'tiho/background',
  );

  static bool _permissionRequested = false;
  static bool _permissionGranted = false;

  /// Платформу берём из `defaultTargetPlatform`, а не из `Platform.isMacOS`:
  /// так ветки можно покрыть юнит-тестами (`debugDefaultTargetPlatformOverride`).
  static bool get isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static bool get isMacOS =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  static bool get isSupported => isAndroid || isMacOS;

  /// Сброс закэшированного разрешения — только для тестов.
  @visibleForTesting
  static void debugResetPermission() {
    _permissionRequested = false;
    _permissionGranted = false;
  }

  /// Регистрирует канал и обработчик нажатия на системное уведомление.
  ///
  /// На Android дополнительно забирает chatId «холодного старта»: если
  /// приложение запущено тапом по уведомлению, в intent запуска лежит extra
  /// `chatId` — передаём его в [onTap] (на macOS поведение прежнее).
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
    if (isAndroid) {
      unawaited(_deliverInitialChatId(onTap));
    }
  }

  /// Забирает chatId из intent запуска (Android, холодный старт по тапу).
  /// Ошибку канала (например, в тестах) глотаем — чат просто не откроется.
  static Future<void> _deliverInitialChatId(
    void Function(String chatId) onTap,
  ) async {
    try {
      final initial = await _channel.invokeMethod<String>('getInitialChatId');
      if (initial != null && initial.isNotEmpty) onTap(initial);
    } catch (e) {
      debugPrint('SystemNotifications getInitialChatId error: $e');
    }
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

  /// Показывает системное уведомление (macOS — Notification Center,
  /// Android — канал «Сообщения», высокий приоритет).
  ///
  /// [avatarPath] — путь к файлу аватарки отправителя (1:1) или группы
  /// (Android: большая иконка уведомления). null/пусто/файла нет — нативная
  /// сторона сама покажет иконку приложения (фоллбек).
  ///
  /// На macOS, если Notification Center недоступен (например, macOS 27 для
  /// ad-hoc подписи), нативная часть сама включает fallback: звук, Dock-бейдж
  /// и подпрыгивание иконки.
  static Future<void> show({
    required String title,
    required String body,
    required String chatId,
    String? avatarPath,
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
        // Ключ передаём, только когда есть путь: без аватарки аргументы
        // остаются прежними (нативная сторона покажет иконку приложения).
        if (avatarPath != null && avatarPath.isNotEmpty)
          'avatarPath': avatarPath,
      });
    } catch (e) {
      debugPrint('SystemNotifications show error: $e');
    }
  }

  /// Запускает foreground service Android: держит процесс и WebSocket живыми,
  /// пока приложение в фоне (собственные пуши без FCM). На других
  /// платформах — no-op.
  static Future<void> startBackground() async {
    if (!isAndroid) return;
    try {
      await _backgroundChannel.invokeMethod<void>('start');
    } catch (e) {
      debugPrint('SystemNotifications startBackground error: $e');
    }
  }

  /// Останавливает foreground service Android (выход из аккаунта, вытеснение
  /// другим устройством, выключение настройки «Уведомления в фоне»).
  static Future<void> stopBackground() async {
    if (!isAndroid) return;
    try {
      await _backgroundChannel.invokeMethod<void>('stop');
    } catch (e) {
      debugPrint('SystemNotifications stopBackground error: $e');
    }
  }
}
