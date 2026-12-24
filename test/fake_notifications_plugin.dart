import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Поддельный плагин `flutter_local_notifications` для тестов десктопной
/// ветки (`SystemNotifications.debugPlugin`).
///
/// `FlutterLocalNotificationsPlugin` — синглтон с приватным конструктором,
/// поэтому подменяется через `implements` и поле `debugPlugin`.
class FakeNotificationsPlugin implements FlutterLocalNotificationsPlugin {
  /// Настройки, переданные в последний `initialize`.
  InitializationSettings? settings;

  /// Обработчик нажатия, переданный в `initialize`.
  DidReceiveNotificationResponseCallback? onResponse;

  /// Показанные уведомления (аргументы вызовов `show`).
  final List<
    ({
      int id,
      String? title,
      String? body,
      NotificationDetails? details,
      String? payload,
    })
  >
  shows = [];

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async {
    this.settings = settings;
    onResponse = onDidReceiveNotificationResponse;
    return true;
  }

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    shows.add((
      id: id,
      title: title,
      body: body,
      details: notificationDetails,
      payload: payload,
    ));
  }

  /// Отменённые уведомления (id вызовов `cancel`).
  final List<int> cancels = [];

  @override
  Future<void> cancel({required int id, String? tag}) async {
    cancels.add(id);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
