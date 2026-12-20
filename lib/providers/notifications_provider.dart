import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/avatar_versions.dart';
import '../services/avatar_service.dart';
import '../services/system_notifications.dart';
import 'client_slot.dart';
import 'data_providers.dart';
import 'presence_provider.dart';
import 'profiles_provider.dart';
import 'server_config_provider.dart';

const String _kNotificationsKey = 'in_app_notifications';
const String _kBackgroundNotificationsKey = 'background_notifications';

/// Ключ навигатора: нужен, чтобы показать баннер в Overlay поверх всех роутов.
/// `_Root` лежит под стеком Navigator, поэтому рисовать баннер там бесполезно.
final navigatorKey = GlobalKey<NavigatorState>();

/// Наблюдатель роутов: `ChatScreen` по нему понимает, виден он сейчас или
/// перекрыт другим экраном (например, чатом, открытым по баннеру).
final routeObserver = RouteObserver<ModalRoute<void>>();

/// Чат, который открыт на экране прямо сейчас (null — мы не в чате).
/// Ставит `ChatScreen` в `initState`, сбрасывает в `dispose`.
class ActiveChatIdNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  void set(String? chatId) => state = chatId;
}

final activeChatIdProvider = NotifierProvider<ActiveChatIdNotifier, String?>(
  ActiveChatIdNotifier.new,
);

/// Активно ли окно приложения (в фокусе, видимо и не свёрнуто).
///
/// Обновляется из `main.dart` по событиям окна window_manager. Нужен, чтобы
/// показать системное уведомление macOS, когда окно не в фокусе/свёрнуто
/// (в том числе для сообщения в открытом чате).
class WindowFocusedNotifier extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool focused) {
    if (state != focused) state = focused;
  }
}

final windowFocusedProvider = NotifierProvider<WindowFocusedNotifier, bool>(
  WindowFocusedNotifier.new,
);

/// Включены ли in-app уведомления (переключатель в настройках).
class NotificationsEnabledNotifier extends Notifier<bool> {
  @override
  bool build() {
    // Асинхронная загрузка из prefs — обновит state после.
    _load();
    return true;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      state = prefs.getBool(_kNotificationsKey) ?? true;
    } catch (_) {}
  }

  Future<void> set(bool enabled) async {
    state = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kNotificationsKey, enabled);
    } catch (_) {}
  }
}

final notificationsEnabledProvider =
    NotifierProvider<NotificationsEnabledNotifier, bool>(
      NotificationsEnabledNotifier.new,
    );

/// Включены ли системные уведомления в фоне. Общая настройка для всех
/// платформ: на Android при выключении не поднимается foreground service
/// (сокет не держится в фоне и системных уведомлений нет), на десктопе
/// (Linux/macOS/Windows) системные уведомления при неактивном/свёрнутом окне
/// не показываются.
class BackgroundNotificationsEnabledNotifier extends Notifier<bool> {
  @override
  bool build() {
    // Асинхронная загрузка из prefs — обновит state после.
    _load();
    return true;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      state = prefs.getBool(_kBackgroundNotificationsKey) ?? true;
    } catch (_) {}
  }

  Future<void> set(bool enabled) async {
    state = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kBackgroundNotificationsKey, enabled);
    } catch (_) {}
  }
}

final backgroundNotificationsEnabledProvider =
    NotifierProvider<BackgroundNotificationsEnabledNotifier, bool>(
      BackgroundNotificationsEnabledNotifier.new,
    );

/// Данные баннера: из какого чата пришло сообщение и что показать.
class BannerData {
  const BannerData({
    required this.chatId,
    required this.from,
    required this.text,
    this.fromName,
    this.membersJson,
    this.groupName,
  });

  final String chatId;

  /// client_id отправителя (нужен для навигации/opponentId).
  final String from;

  /// Отображаемое имя отправителя (display_name, иначе client_id).
  final String? fromName;

  final String text;

  /// Участники чата (через запятую) — нужны, чтобы открыть групповой чат
  /// из баннера с правильной шапкой. null — неизвестно (личный чат).
  final String? membersJson;

  /// Название группы (chat_id без префикса) — для заголовка баннера
  /// «название: имя». null — личный чат.
  final String? groupName;
}

/// Показывает in-app баннер о новом сообщении в другом чате.
///
/// ⚠️ ВАЖНО: этот провайдер НЕ слушает сырые WS-кадры. Раньше он парсил
/// `frame['payload']`, но там лежит ШИФРОТЕКСТ (base64) — баннер показывал
/// мусор. Теперь текст приходит уже расшифрованным из `auth_provider`
/// (единственная точка расшифровки) через [onDecryptedMessage].
///
/// Правила (согласованы с пользователем):
/// - баннер только внутри чата (в списке чатов и настройках — не показываем
///   и не копим);
/// - свои сообщения и сообщения из открытого чата игнорируем;
/// - если окно не в фокусе/свёрнуто, на macOS показываем системное уведомление
///   (Notification Center), даже для сообщения в открытом чате;
/// - баннер висит 3 секунды, таймер при новых сообщениях НЕ перезапускается;
/// - `read` на сервер не отправляем — баннер чисто визуальный.
class NotificationNotifier extends Notifier<BannerData?> {
  Timer? _hideTimer;

  /// Длительность показа баннера.
  static const Duration showDuration = Duration(seconds: 3);

  @override
  BannerData? build() {
    // Провайдер ленивый: пока его никто не слушает, он не создаётся.
    // Держим его живым, чтобы баннеры работали и без подписчиков в UI.
    ref.keepAlive();
    ref.onDispose(() {
      _hideTimer?.cancel();
    });
    return null;
  }

  /// Вызывается из `auth_provider` ПОСЛЕ успешной расшифровки и записи
  /// сообщения в БД. [text] — уже открытый текст (обрезанный здесь),
  /// [mediaMime] — mime медиа (если сообщение с вложением), иначе null.
  ///
  /// Для сообщений, ожидающих ключ (`pending_key`), передаётся
  /// [pendingKey] = true — показываем «Ожидание ключа…», чтобы пользователь
  /// знал, что ему пришло сообщение, даже если ключ ещё в пути.
  void onDecryptedMessage({
    required String chatId,
    required String from,
    String? text,
    String? mediaMime,
    bool pendingKey = false,
  }) {
    if (!ref.read(notificationsEnabledProvider)) return;

    // Свои сообщения не уведомляем.
    final me = ref.read(clientIdProvider);
    if (me != null && from == me) return;

    final activeChatId = ref.read(activeChatIdProvider);
    final windowFocused = ref.read(windowFocusedProvider);

    final bannerText = _describe(
      text: text,
      mediaMime: mediaMime,
      pendingKey: pendingKey,
    );
    if (bannerText == null) return;

    // Группа определяется по префиксу chat_id (`grp:team`) — не зависим
    // от того, есть ли чат в локальной БД. Для группы в заголовке баннера
    // показываем «название: имя», для личного — только имя.
    final isGroup = chatId.startsWith('grp:');
    // Отображаемое имя отправителя: display_name, иначе client_id.
    final fromName = displayNameOf(
      ref.read(profilesProvider).value ?? const {},
      from,
    );
    // Название группы: сразу показываем фоллбек из chat_id (`grp:team` →
    // «team»), а если в локальной БД есть заданное участниками имя — ниже
    // подменяем его, не дожидаясь чтения из БД.
    final groupName = isGroup ? _groupNameOf(chatId) : null;

    // Android: приложение в фоне (сокет держит foreground service). In-app
    // баннер в фоне не нужен — показываем системное уведомление и выходим.
    // Заголовок всегда «Тихий», текст: «Название группы: текст» для групп
    // (название из локальной БД, фоллбек — из chat_id), «Имя: текст» для 1:1.
    if (SystemNotifications.isAndroid && _isAndroidBackground()) {
      if (!ref.read(backgroundNotificationsEnabledProvider)) return;
      unawaited(
        _showAndroidNotification(
          chatId: chatId,
          isGroup: isGroup,
          fromName: fromName,
          text: bannerText,
          from: from,
        ),
      );
      return;
    }

    // Linux/Windows: приложение в фоне или окно не в фокусе — показываем
    // системное уведомление через плагин (заголовок «Тихий», тело «Имя: текст»
    // для 1:1 и «Группа · Имя: текст» для групп). In-app баннер в фоне не
    // нужен — выходим, как в Android-ветке.
    if (SystemNotifications.isPluginDesktop && _isDesktopBackground()) {
      if (!ref.read(backgroundNotificationsEnabledProvider)) return;
      unawaited(
        _showDesktopNotification(
          chatId: chatId,
          isGroup: isGroup,
          fromName: fromName,
          text: bannerText,
        ),
      );
      return;
    }

    // Системное уведомление macOS, когда окно не в фокусе/свёрнуто — для
    // любого чата, включая открытый: пользователь окно сейчас не видит.
    // Настройка «Уведомления в фоне» учитывается и здесь.
    if (!windowFocused && ref.read(backgroundNotificationsEnabledProvider)) {
      unawaited(
        SystemNotifications.show(
          title: groupName != null ? '$groupName: $fromName' : fromName,
          body: bannerText,
          chatId: chatId,
        ),
      );
    }

    // Старое правило: баннер показываем только когда открыт какой-то чат
    // (в списке чатов и настройках — не показываем и не копим).
    if (activeChatId == null) return;

    // Сообщение из открытого чата — пользователь и так его видит.
    if (chatId == activeChatId) return;

    state = BannerData(
      chatId: chatId,
      from: from,
      fromName: fromName,
      text: bannerText,
      groupName: groupName,
    );

    // Участников и название группы подтягиваем из локальной БД (если чат
    // уже известен) — чтобы открыть чат из баннера с правильной шапкой.
    final db = ref.read(databaseProvider);
    if (db != null) {
      unawaited(
        db.getChat(chatId).then((c) {
          if (c == null) return;
          // Обновляем баннер, только если он всё ещё про этот чат.
          final cur = state;
          if (cur == null || cur.chatId != chatId) return;
          state = BannerData(
            chatId: chatId,
            from: from,
            fromName: fromName,
            text: bannerText,
            membersJson: c.membersJson,
            // Заданное участниками имя группы; фоллбек — из chat_id.
            groupName: isGroup
                ? (c.title.isNotEmpty ? c.title : _groupNameOf(chatId))
                : null,
          );
        }),
      );
    }

    // Таймер не перезапускаем: если баннер уже висит — он скроется
    // в изначально отведённое время.
    _hideTimer ??= Timer(showDuration, () {
      _hideTimer = null;
      state = null;
    });
  }

  /// Считается ли приложение фоновым для системных уведомлений Android.
  ///
  /// Фон — это `appForegroundProvider == false` (lifecycle `hidden/paused/
  /// detached`), а также `inactive`: окно уже потеряло фокус (Home, шторка,
  /// системный диалог), но `hidden` на медленном устройстве приходит на
  /// ~1–2 с позже — сообщение в этом окне иначе не даёт ни уведомления,
  /// ни баннера. Presence при этом не затрагиваем: `appForegroundProvider`
  /// на `inactive` по-прежнему не меняется (см. `auth_provider`).
  bool _isAndroidBackground() {
    if (!ref.read(appForegroundProvider)) return true;
    return WidgetsBinding.instance.lifecycleState == AppLifecycleState.inactive;
  }

  /// Считается ли приложение фоновым на десктопе (Linux/Windows): приложение
  /// ушло в фон (`appForegroundProvider == false`) или окно не в фокусе/
  /// свёрнуто (`windowFocusedProvider == false`, обновляется из `main.dart`
  /// по событиям window_manager).
  bool _isDesktopBackground() {
    if (!ref.read(appForegroundProvider)) return true;
    return !ref.read(windowFocusedProvider);
  }

  /// Системное уведомление десктопа (Linux/Windows) через
  /// `flutter_local_notifications`: заголовок «Тихий», тело «Имя: текст»
  /// для 1:1 и «Группа · Имя: текст» для групп.
  ///
  /// Название группы берём из локальной БД (имя, заданное участниками),
  /// фоллбек — из chat_id (`grp:team` → «team»).
  Future<void> _showDesktopNotification({
    required String chatId,
    required bool isGroup,
    required String fromName,
    required String text,
  }) async {
    var groupName = _groupNameOf(chatId);
    if (isGroup) {
      final db = ref.read(databaseProvider);
      if (db != null) {
        try {
          final chat = await db.getChat(chatId);
          if (chat != null && chat.title.isNotEmpty) groupName = chat.title;
        } catch (_) {}
      }
    }
    final body = isGroup ? '$groupName · $fromName: $text' : '$fromName: $text';
    await SystemNotifications.show(title: 'Тихий', body: body, chatId: chatId);
  }

  /// Системное уведомление Android (заголовок всегда «Тихий»).
  ///
  /// Для группы название берём из локальной БД (имя, заданное участниками),
  /// фоллбек — из chat_id (`grp:team` → «team»). Если чата в БД ещё нет или
  /// чтение не удалось — показываем с фоллбеком. Для 1:1 — имя отправителя.
  ///
  /// Иконка (большая): у группы — аватарка чата из БД, у 1:1 — аватарка
  /// отправителя из профиля. Файл берём из кэша (`avatars/<version>.jpg`),
  /// при отсутствии — докачиваем. Аватарки нет — нативная сторона покажет
  /// иконку приложения (фоллбек).
  Future<void> _showAndroidNotification({
    required String chatId,
    required bool isGroup,
    required String fromName,
    required String text,
    String? from,
  }) async {
    var name = isGroup ? _groupNameOf(chatId) : fromName;
    var version = '';
    if (isGroup) {
      final db = ref.read(databaseProvider);
      if (db != null) {
        try {
          final chat = await db.getChat(chatId);
          if (chat != null) {
            if (chat.title.isNotEmpty) name = chat.title;
            // Текущая версия, иначе последняя известная (картинка из кэша).
            version = displayVersion(
              chat.avatarVersion,
              chat.lastKnownAvatarVersion,
            );
          }
        } catch (_) {}
      }
    } else if (from != null) {
      final profile = (ref.read(profilesProvider).value ?? const {})[from];
      if (profile != null) {
        version = displayVersion(
          profile.avatarVersion,
          profile.lastKnownAvatarVersion,
        );
      }
    }
    final avatarPath = await _avatarPath(version);
    await SystemNotifications.show(
      title: 'Тихий',
      body: '$name: $text',
      chatId: chatId,
      avatarPath: avatarPath,
    );
  }

  /// Локальный путь к файлу аватарки по версии (null — версии нет, файла нет
  /// и скачать не удалось). Сначала смотрим кэш; если файла нет — качаем.
  Future<String?> _avatarPath(String version) async {
    if (version.isEmpty) return null;
    try {
      String? token;
      try {
        token = await ref
            .read(secureStorageProvider)
            .read(key: 'token_$kClientSlot');
      } catch (_) {
        token = null;
      }
      final svc = AvatarService(
        token: token ?? '',
        baseUrl: ref.read(httpBaseProvider),
      );
      final cached = await svc.cachedPath(version);
      if (cached != null) return cached;
      // Без токена скачать не сможем (и в тестах канал storage недоступен).
      if (token == null || token.isEmpty) return null;
      return await svc.download(version);
    } catch (_) {
      return null;
    }
  }

  /// Текст для баннера: для медиа — тип, для pending_key — «Ожидание ключа…»,
  /// иначе обрезанный открытый текст.
  String? _describe({
    String? text,
    String? mediaMime,
    bool pendingKey = false,
  }) {
    if (pendingKey) return 'Ожидание ключа…';
    if (mediaMime != null) {
      if (mediaMime.startsWith('image/')) return '📷 Фото';
      if (mediaMime.startsWith('video/')) return '🎬 Видео';
      return '📎 Файл';
    }
    final t = _shorten(text ?? '');
    return t.isEmpty ? null : t;
  }

  /// Название группы из chat_id: `grp:team` → «team».
  String _groupNameOf(String chatId) {
    final i = chatId.indexOf(':');
    return i >= 0 ? chatId.substring(i + 1) : chatId;
  }

  /// Обрезает текст до 60 символов, убирая переводы строк.
  String _shorten(String s) {
    var t = s.trim().replaceAll(RegExp(r'[\r\n]+'), ' ');
    if (t.length > 60) t = '${t.substring(0, 60)}...';
    return t;
  }

  /// Скрыть баннер вручную (например, по тапу).
  void dismiss() {
    _hideTimer?.cancel();
    _hideTimer = null;
    state = null;
  }
}

final notificationProvider =
    NotifierProvider<NotificationNotifier, BannerData?>(
      NotificationNotifier.new,
    );
