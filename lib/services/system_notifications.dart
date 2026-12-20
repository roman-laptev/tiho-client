import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Системные уведомления: Android, macOS и десктоп (Linux/Windows).
///
/// - Android и macOS — нативный канал `tiho/notifications` (Kotlin + Swift),
///   поведение прежнее. Android дополнительно:
///   - `getInitialChatId` — холодный старт по тапу на уведомление (chatId
///     лежит в intent запуска MainActivity);
///   - канал `tiho/background` — управление foreground service, который
///     держит WebSocket в фоне (собственные пуши без FCM).
/// - Linux/Windows — плагин `flutter_local_notifications` (Linux —
///   org.freedesktop.Notifications через DBus, Windows — Toast).
///
/// На остальных платформах методы — no-op.
class SystemNotifications {
  SystemNotifications._();

  static const MethodChannel _channel = MethodChannel('tiho/notifications');

  /// Канал управления foreground service Android (start/stop).
  static const MethodChannel _backgroundChannel = MethodChannel(
    'tiho/background',
  );

  /// Иконка приложения для уведомлений Linux/Windows: тот же PNG, что у окна
  /// (`linux/runner/icons/app_icon.png`), объявлен в `pubspec.yaml` как asset.
  static const String _appIconAsset = 'linux/runner/icons/app_icon.png';

  static bool _permissionRequested = false;
  static bool _permissionGranted = false;

  /// Обработчик тапа по уведомлению (запоминаем в [init]: плагин десктопа
  /// может доставить нажатие и после ленивой инициализации).
  static void Function(String chatId)? _onTap;

  /// Готовность инициализации плагина десктопа. `show` ждёт её, чтобы
  /// уведомление не потерялось, если сообщение пришло сразу после старта.
  static Future<void>? _pluginReady;

  /// Id следующего уведомления плагина (уникальный, чтобы новые сообщения
  /// не подменяли уже показанные — на Linux это `replaces_id`).
  static int _nextId = 1;

  /// Подмена плагина в тестах (`FlutterLocalNotificationsPlugin` — синглтон
  /// с приватным конструктором, поэтому подменяем его через это поле).
  @visibleForTesting
  static FlutterLocalNotificationsPlugin? debugPlugin;

  /// Платформу берём из `defaultTargetPlatform`, а не из `Platform.isMacOS`:
  /// так ветки можно покрыть юнит-тестами (`debugDefaultTargetPlatformOverride`).
  static bool get isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static bool get isMacOS =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  static bool get isLinux =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.linux;

  static bool get isWindows =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  /// Десктоп: следим за фокусом окна (`windowFocusedProvider`).
  static bool get isDesktop => isLinux || isMacOS || isWindows;

  /// Десктоп-платформы, где уведомления показывает `flutter_local_notifications`
  /// (macOS остаётся на нативном канале Notification Center).
  static bool get isPluginDesktop => isLinux || isWindows;

  static bool get isSupported => isAndroid || isMacOS || isLinux || isWindows;

  /// Сброс закэшированного разрешения — только для тестов.
  @visibleForTesting
  static void debugResetPermission() {
    _permissionRequested = false;
    _permissionGranted = false;
  }

  /// Сбрасывает состояние инициализации плагина — только для тестов.
  @visibleForTesting
  static void debugResetPlugin() {
    _onTap = null;
    _pluginReady = null;
    _nextId = 1;
    debugPlugin = null;
  }

  /// Регистрирует канал и обработчик нажатия на системное уведомление.
  ///
  /// На Android дополнительно забирает chatId «холодного старта»: если
  /// приложение запущено тапом по уведомлению, в intent запуска лежит extra
  /// `chatId` — передаём его в [onTap] (на macOS поведение прежнее).
  /// На Linux/Windows инициализирует плагин `flutter_local_notifications`.
  static void init({required void Function(String chatId) onTap}) {
    if (!isSupported) return;
    _onTap = onTap;
    // Android/macOS — прежний нативный канал (обработчик тапа + холодный
    // старт по intent на Android).
    if (isAndroid || isMacOS) {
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
      return;
    }
    // Linux/Windows — плагин локальных уведомлений (инициализация
    // асинхронная; show дождётся её через [_pluginReady]).
    _pluginReady = _initializePlugin();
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
  ///
  /// На Linux/Windows разрешение не запрашивается (плагин/DE сами решают,
  /// показывать ли уведомление) — сразу true.
  static Future<bool> requestPermission() async {
    if (!isSupported) return false;
    if (isPluginDesktop) return true;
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
  /// Android — канал «Сообщения», высокий приоритет, Linux/Windows — плагин
  /// `flutter_local_notifications`, иконка приложения).
  ///
  /// [avatarPath] — путь к файлу аватарки отправителя (1:1) или группы
  /// (Android: большая иконка уведомления). null/пусто/файла нет — нативная
  /// сторона сама покажет иконку приложения (фоллбек). На Linux/Windows
  /// аватарка не используется: там всегда иконка приложения.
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
    // Linux/Windows — плагин (нативный канал `tiho/notifications` там не
    // зарегистрирован).
    if (isPluginDesktop) {
      await _showWithPlugin(title: title, body: body, chatId: chatId);
      return;
    }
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

  /// Плагин десктопных уведомлений (Linux/Windows). В тестах подменяется
  /// через [debugPlugin].
  static FlutterLocalNotificationsPlugin get _plugin =>
      debugPlugin ?? FlutterLocalNotificationsPlugin();

  /// Инициализирует плагин десктопа: Linux — org.freedesktop.Notifications
  /// (DBus), Windows — Toast. Нажатие на уведомление возвращает payload
  /// (chatId) в [_handleNotificationResponse].
  static Future<void> _initializePlugin() async {
    try {
      await _plugin.initialize(
        settings: InitializationSettings(
          linux: LinuxInitializationSettings(
            defaultActionName: 'Открыть',
            defaultIcon: AssetsLinuxIcon(_appIconAsset),
          ),
          windows: const WindowsInitializationSettings(
            appName: 'Тихий',
            appUserModelId: 'com.example.messenger_client.Tiho',
            guid: 'd7c2a1e4-5b6f-4a8e-9c3d-1f2a3b4c5d6e',
          ),
        ),
        onDidReceiveNotificationResponse: _handleNotificationResponse,
      );
    } catch (e) {
      debugPrint('SystemNotifications plugin init error: $e');
    }
  }

  /// Тап по уведомлению плагина: payload — это chatId из [show].
  static void _handleNotificationResponse(NotificationResponse response) {
    final payload = response.payload;
    if (payload == null || payload.isEmpty) return;
    _onTap?.call(payload);
  }

  /// Показ уведомления через `flutter_local_notifications` (Linux/Windows).
  static Future<void> _showWithPlugin({
    required String title,
    required String body,
    required String chatId,
  }) async {
    try {
      // Ждём инициализацию: если сообщение пришло сразу после старта или
      // init не вызывали — инициализируемся здесь.
      await (_pluginReady ??= _initializePlugin());
      final id = _nextId;
      // Плагин требует id в диапазоне int32 (0x7fffffff), после — по кругу.
      _nextId = id >= 0x7fffffff ? 1 : id + 1;
      await _plugin.show(
        id: id,
        title: title,
        body: body,
        notificationDetails: NotificationDetails(
          linux: LinuxNotificationDetails(
            icon: AssetsLinuxIcon(_appIconAsset),
            urgency: LinuxNotificationUrgency.normal,
          ),
          windows: const WindowsNotificationDetails(),
        ),
        payload: chatId,
      );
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
