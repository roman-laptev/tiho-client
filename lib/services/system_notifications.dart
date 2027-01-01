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

  /// Канал foreground service активного звонка Android (Модуль 5):
  /// тип `microphone` + постоянное уведомление «Активный звонок · X».
  static const MethodChannel _callChannel = MethodChannel('tiho/call');

  /// Иконка приложения для уведомлений Linux/Windows: тот же PNG, что у окна
  /// (`linux/runner/icons/app_icon.png`), объявлен в `pubspec.yaml` как asset.
  static const String _appIconAsset = 'linux/runner/icons/app_icon.png';

  /// Префикс payload уведомлений о входящем звонке (`call:<callId>`):
  /// отличается от chatId уведомлений о сообщениях.
  static const String _callPayloadPrefix = 'call:';

  static bool _permissionRequested = false;
  static bool _permissionGranted = false;

  /// Обработчик тапа по уведомлению (запоминаем в [init]: плагин десктопа
  /// может доставить нажатие и после ленивой инициализации).
  static void Function(String chatId)? _onTap;

  /// Обработчик тапа по уведомлению о входящем звонке (Linux/Windows):
  /// payload — `call:<callId>`.
  static void Function(String callId)? _onCallTap;

  /// Обработчик кнопок «Принять»/«Отклонить» уведомления о звонке:
  /// Android — `callAction` из нативного канала, Linux — action плагина.
  /// Первый аргумент — `accept` или `reject`.
  static void Function(String action, String callId)? _onCallAction;

  /// id уведомлений плагина по `callId` — чтобы отменить нужное
  /// (`_plugin.cancel(id)`), когда звонок принят/отклонён/завершён.
  static final Map<String, int> _callNotificationIds = <String, int>{};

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
    _onCallTap = null;
    _onCallAction = null;
    _callNotificationIds.clear();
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
  static void init({
    required void Function(String chatId) onTap,
    void Function(String callId)? onCallTap,
    void Function(String action, String callId)? onCallAction,
  }) {
    if (!isSupported) return;
    _onTap = onTap;
    _onCallTap = onCallTap;
    _onCallAction = onCallAction;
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
        } else if (call.method == 'callAction') {
          // Кнопки «Принять»/«Отклонить» уведомления о входящем звонке.
          final args = call.arguments;
          final action = args is Map ? args['action'] as String? : null;
          final callId = args is Map ? args['callId'] as String? : null;
          if (action != null && callId != null && callId.isNotEmpty) {
            _onCallAction?.call(action, callId);
          }
        }
        return null;
      });
      if (isAndroid) {
        unawaited(_deliverInitialChatId(onTap));
        unawaited(_deliverInitialCallAction());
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

  /// Забирает действие кнопки «Принять» из intent запуска (Android, холодный
  /// старт по уведомлению о входящем звонке): нативная сторона отдаёт его один
  /// раз через `getInitialCallAction`. Ошибку канала (например, в тестах)
  /// глотаем — звонок просто не примется автоматически.
  static Future<void> _deliverInitialCallAction() async {
    try {
      final args = await _channel.invokeMethod<Map>('getInitialCallAction');
      final action = args?['action'] as String?;
      final callId = args?['callId'] as String?;
      if (action != null && callId != null && callId.isNotEmpty) {
        _onCallAction?.call(action, callId);
      }
    } catch (e) {
      debugPrint('SystemNotifications getInitialCallAction error: $e');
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

  /// Тап по уведомлению плагина: payload — chatId из [show] либо
  /// `call:<callId>` из [showCall]. У звонка дополнительно action кнопки
  /// («Принять»/«Отклонить»).
  static void _handleNotificationResponse(NotificationResponse response) {
    final payload = response.payload;
    if (payload == null || payload.isEmpty) return;
    if (payload.startsWith(_callPayloadPrefix)) {
      final callId = payload.substring(_callPayloadPrefix.length);
      if (callId.isEmpty) return;
      final actionId = response.actionId;
      if (actionId != null && actionId.isNotEmpty) {
        _onCallAction?.call(actionId, callId);
      } else {
        _onCallTap?.call(callId);
      }
      return;
    }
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

  /// Показывает системное уведомление о входящем звонке (Модуль 4).
  ///
  /// Android — канал `tiho_calls` (высокий приоритет) с кнопками «Принять» /
  /// «Отклонить» (нативный канал `tiho/notifications`, метод `showCall`).
  /// Linux/Windows — плагин: заголовок «Входящий звонок» (или «Входящий
  /// видеозвонок» при [video]), тело «X звонит»,
  /// кнопки `LinuxNotificationAction` («Принять»/«Отклонить»), payload
  /// `call:<callId>`. Клик по уведомлению — [init.onCallTap], кнопки —
  /// [init.onCallAction].
  static Future<void> showCall({
    required String callId,
    required String peerName,
    String? avatarPath,
    bool video = false,
  }) async {
    if (!isSupported) return;
    final name = peerName.trim().isEmpty ? 'Неизвестный' : peerName.trim();
    if (isPluginDesktop) {
      await _showCallWithPlugin(callId: callId, peerName: name, video: video);
      return;
    }
    await requestPermission();
    try {
      await _channel.invokeMethod<void>('showCall', {
        'callId': callId,
        'peerName': name,
        'video': video,
        if (avatarPath != null && avatarPath.isNotEmpty)
          'avatarPath': avatarPath,
      });
    } catch (e) {
      debugPrint('SystemNotifications showCall error: $e');
    }
  }

  /// Убирает уведомление о входящем звонке (звонок принят, отклонён или
  /// завершился/истёк таймаут).
  static Future<void> cancelCall(String callId) async {
    if (!isSupported) return;
    if (isPluginDesktop) {
      final id = _callNotificationIds.remove(callId);
      if (id == null) return;
      try {
        await (_pluginReady ??= _initializePlugin());
        await _plugin.cancel(id: id);
      } catch (e) {
        debugPrint('SystemNotifications cancelCall error: $e');
      }
      return;
    }
    try {
      await _channel.invokeMethod<void>('cancelCall', {'callId': callId});
    } catch (e) {
      debugPrint('SystemNotifications cancelCall error: $e');
    }
  }

  /// Разрешены ли полноэкранные уведомления (звонок на заблокированном
  /// экране Android).
  ///
  /// До Android 14 разрешение `USE_FULL_SCREEN_INTENT` установочное — true.
  /// На Android 14+ его выдаёт пользователь, и без него полноэкранное
  /// уведомление о входящем звонке не показывается (остаётся обычное
  /// уведомление с кнопками «Принять»/«Отклонить»). Не Android — true
  /// (ограничения нет), ошибка канала — true (не дёргаем пользователя
  /// ложным диалогом).
  static Future<bool> canUseFullScreenIntent() async {
    if (!isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('canUseFullScreenIntent') ??
          true;
    } catch (e) {
      debugPrint('SystemNotifications canUseFullScreenIntent error: $e');
      return true;
    }
  }

  /// Открывает системные настройки «Полноэкранные уведомления» приложения
  /// (Android 14+; на более старых — общие настройки уведомлений).
  ///
  /// true — настройки открылись; false — не Android или открыть не удалось.
  static Future<bool> openFullScreenIntentSettings() async {
    if (!isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'openFullScreenIntentSettings',
          ) ??
          false;
    } catch (e) {
      debugPrint('SystemNotifications openFullScreenIntentSettings error: $e');
      return false;
    }
  }

  /// Снимает показ приложения поверх экрана блокировки (звонок завершён).
  ///
  /// Флаги «показывать поверх keyguard» нативная сторона ставит сама, когда
  /// activity поднята полноэкранным уведомлением о звонке (или кнопкой
  /// «Принять»), — здесь только сбрасываем их, чтобы приложение не
  /// открывалось поверх блокировки после окончания звонка. На других
  /// платформах — no-op.
  static Future<void> clearCallLockScreen() async {
    if (!isAndroid) return;
    try {
      await _channel.invokeMethod<void>('clearCallLockScreen');
    } catch (e) {
      debugPrint('SystemNotifications clearCallLockScreen error: $e');
    }
  }

  /// Уведомление о звонке через `flutter_local_notifications` (Linux/Windows).
  static Future<void> _showCallWithPlugin({
    required String callId,
    required String peerName,
    bool video = false,
  }) async {
    try {
      await (_pluginReady ??= _initializePlugin());
      // Один id на callId: повторный показ того же звонка подменяет
      // уведомление, а не плодит копии (как `replaces_id` на Linux).
      var id = _callNotificationIds[callId];
      if (id == null) {
        id = _nextId;
        _nextId = id >= 0x7fffffff ? 1 : id + 1;
        _callNotificationIds[callId] = id;
      }
      await _plugin.show(
        id: id,
        title: video ? 'Входящий видеозвонок' : 'Входящий звонок',
        body: '$peerName звонит',
        notificationDetails: NotificationDetails(
          linux: LinuxNotificationDetails(
            icon: AssetsLinuxIcon(_appIconAsset),
            urgency: LinuxNotificationUrgency.critical,
            // Кнопки работают не во всех DE (GNOME может их не показать) —
            // тогда останется обычное уведомление и клик по нему.
            actions: const <LinuxNotificationAction>[
              LinuxNotificationAction(key: 'accept', label: 'Принять'),
              LinuxNotificationAction(key: 'reject', label: 'Отклонить'),
            ],
          ),
          windows: const WindowsNotificationDetails(),
        ),
        payload: '$_callPayloadPrefix$callId',
      );
    } catch (e) {
      debugPrint('SystemNotifications showCall error: $e');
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

  /// Запускает foreground service активного звонка Android (Модуль 5):
  /// тип `microphone`, для видеозвонка ([video]) — `camera|microphone`
  /// (микрофон/камера и процесс не заморозит система, пока идёт разговор) +
  /// постоянное уведомление «Активный звонок · X» с кнопкой «Завершить».
  /// На других платформах — no-op.
  ///
  /// Вызывать только с переднего плана: Android 14+ запрещает старт FGS типа
  /// `microphone` из фона (нативная сторона ошибку старта логирует).
  static Future<void> startCallForeground({
    required String callId,
    required String peerName,
    bool video = false,
  }) async {
    if (!isAndroid) return;
    try {
      await _callChannel.invokeMethod<void>('startCallForeground', {
        'callId': callId,
        'peerName': peerName,
        'video': video,
      });
    } catch (e) {
      debugPrint('SystemNotifications startCallForeground error: $e');
    }
  }

  /// Останавливает foreground service активного звонка Android (звонок
  /// завершён/отклонён/оборвался). На других платформах — no-op.
  static Future<void> stopCallForeground() async {
    if (!isAndroid) return;
    try {
      await _callChannel.invokeMethod<void>('stopCallForeground');
    } catch (e) {
      debugPrint('SystemNotifications stopCallForeground error: $e');
    }
  }

  /// Запускает звуковой сигнал звонка на Android: [kind] — `dial` (гудок
  /// исходящего при `calling`) или `ring` (рингтон входящего при `ringing`).
  ///
  /// Нативный `MediaPlayer` (loop, системный рингтон / гудок из `res/raw`),
  /// silent mode проверяется по `AudioManager.ringerMode`, аудиофокус WebRTC
  /// не трогается (см. `TihoCallSounds.kt`). На других платформах — no-op:
  /// на Linux сигнал играет `audioplayers` (см. `CallSoundPlayer`).
  static Future<void> startCallSound(String kind) async {
    if (!isAndroid) return;
    try {
      await _callChannel.invokeMethod<void>('startCallSound', {'kind': kind});
    } catch (e) {
      debugPrint('SystemNotifications startCallSound error: $e');
    }
  }

  /// Останавливает звуковой сигнал звонка (Android): звонок соединён,
  /// завершён, отклонён. На других платформах — no-op.
  static Future<void> stopCallSound() async {
    if (!isAndroid) return;
    try {
      await _callChannel.invokeMethod<void>('stopCallSound');
    } catch (e) {
      debugPrint('SystemNotifications stopCallSound error: $e');
    }
  }

  /// Включает датчик приближения (Android): пока звонок соединён и телефон у
  /// уха, экран гаснет (`PROXIMITY_SCREEN_OFF_WAKE_LOCK`, см.
  /// `TihoProximityLock.kt`). Нативная сторона сама не держит wakelock, если
  /// включена громкая связь или разговор идёт в наушники/Bluetooth.
  ///
  /// Вызывать при входе в `connected` и при выключении громкой связи; при
  /// `ended`/`dispose` и включении громкой связи — [disableProximityLock].
  /// На других платформах — no-op.
  static Future<void> enableProximityLock() async {
    if (!isAndroid) return;
    try {
      await _callChannel.invokeMethod<void>('enableProximityLock');
    } catch (e) {
      debugPrint('SystemNotifications enableProximityLock error: $e');
    }
  }

  /// Отпускает датчик приближения (Android): громкая связь, звонок завершён,
  /// dispose. Идемпотентно; на других платформах — no-op.
  static Future<void> disableProximityLock() async {
    if (!isAndroid) return;
    try {
      await _callChannel.invokeMethod<void>('disableProximityLock');
    } catch (e) {
      debugPrint('SystemNotifications disableProximityLock error: $e');
    }
  }

  /// «Закрепляет» аудио-менеджер flutter_webrtc за текущим звонком (Android).
  ///
  /// Плагин держит один статический `AudioSwitchManager.instance` на процесс:
  /// `start()` он зовёт только из `getUserMedia`/`onAddTrack`, а `stop()` — сам,
  /// когда закрыт последний `PeerConnection` (`peerConnectionDispose`). Из Dart
  /// `start()` недоступен (`Helper.ensureAudioSession` — только iOS/macOS),
  /// поэтому просим нативную сторону переактивировать менеджер и заново
  /// применить маршрут вывода: `speakerOn=false` — Bluetooth/проводные наушники
  /// → ухо, `speakerOn=true` — динамик. Идемпотентно; на других платформах —
  /// no-op.
  static Future<void> pinCallAudio({bool speakerOn = false}) async {
    if (!isAndroid) return;
    try {
      await _callChannel.invokeMethod<void>('pinCallAudio', {
        'speakerOn': speakerOn,
      });
    } catch (e) {
      debugPrint('SystemNotifications pinCallAudio error: $e');
    }
  }

  /// Отпускает аудио-менеджер звонка (Android): снимает аудиофокус, возвращает
  /// режим и маршрут. То же делает сам flutter_webrtc при dispose последнего
  /// `PeerConnection`; дублируем — на случай, когда `PeerConnection` не успел
  /// создаться (например, не выдан `RECORD_AUDIO`). На других платформах —
  /// no-op.
  static Future<void> releaseCallAudio() async {
    if (!isAndroid) return;
    try {
      await _callChannel.invokeMethod<void>('releaseCallAudio');
    } catch (e) {
      debugPrint('SystemNotifications releaseCallAudio error: $e');
    }
  }

  /// Подключены ли наушники/внешний маршрут вывода (Android): проводные,
  /// Bluetooth (SCO/A2DP), USB-гарнитура, слуховой аппарат, BLE — см.
  /// `TihoCallAudio.kt` (`getDevices(GET_DEVICES_OUTPUTS)`).
  ///
  /// Нужно для дефолта громкой связи в видеозвонке: наушники есть — маршрут не
  /// перебиваем. На других платформах, а также при ошибке канала — `false`
  /// («наушников нет»: на Linux разговорного динамика нет, а для видео громкая
  /// связь — безопасный дефолт).
  static Future<bool> hasExternalAudioRoute() async {
    if (!isAndroid) return false;
    try {
      return await _callChannel.invokeMethod<bool>('hasExternalAudioRoute') ??
          false;
    } catch (e) {
      debugPrint('SystemNotifications hasExternalAudioRoute error: $e');
      return false;
    }
  }

  /// Запрашивает разрешения звонка на Android: `RECORD_AUDIO` (обязательное —
  /// без него нет микрофона) и `BLUETOOTH_CONNECT` на Android 12+ (нужно для
  /// маршрутизации на Bluetooth-гарнитуры; отказ звонок не ломает).
  ///
  /// `true` — `RECORD_AUDIO` выдан (или платформа не Android, или канал
  /// недоступен — тогда разрешение попросит сам flutter_webrtc в
  /// `getUserMedia`).
  static Future<bool> requestCallPermissions() async {
    if (!isAndroid) return true;
    try {
      final granted = await _callChannel.invokeMethod<bool>(
        'requestCallPermissions',
      );
      return granted ?? true;
    } catch (e) {
      debugPrint('SystemNotifications requestCallPermissions error: $e');
      return true;
    }
  }
}
