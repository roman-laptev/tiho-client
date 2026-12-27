import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/services/system_notifications.dart';

import 'fake_notifications_plugin.dart';

/// Тесты уведомлений о входящем звонке (Модуль 4):
/// - Linux — плагин `flutter_local_notifications`: `showCall` с payload
///   `call:<id>`, кнопки «Принять»/«Отклонить» (action), `cancelCall`;
/// - Android — нативный канал `tiho/notifications`: `showCall`/`cancelCall`
///   и входящий `callAction` от кнопок уведомления.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('tiho/notifications');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// Даёт завершиться асинхронным вызовам (unawaited / initialize плагина).
  Future<void> settle() async {
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  setUp(() {
    SystemNotifications.debugResetPermission();
    SystemNotifications.debugResetPlugin();
  });

  group('Linux: уведомление о звонке через плагин', () {
    late FakeNotificationsPlugin plugin;

    void useLinux() {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
    }

    setUp(() {
      plugin = FakeNotificationsPlugin();
      SystemNotifications.debugPlugin = plugin;
    });

    test('showCall: заголовок, тело, payload call:<id>, кнопки', () async {
      useLinux();
      SystemNotifications.init(onTap: (_) {});
      await settle();

      await SystemNotifications.showCall(callId: 'c-1', peerName: 'Алиса');

      expect(plugin.shows, hasLength(1));
      final call = plugin.shows.single;
      expect(call.title, 'Входящий звонок');
      expect(call.body, 'Алиса звонит');
      expect(call.payload, 'call:c-1');
      final linux = call.details?.linux;
      expect(linux, isNotNull);
      expect(linux!.urgency, LinuxNotificationUrgency.critical);
      expect(linux.actions.map((a) => a.key), ['accept', 'reject']);
      expect(linux.actions.map((a) => a.label), ['Принять', 'Отклонить']);
    });

    test('showCall с пустым именем — «Неизвестный»', () async {
      useLinux();
      SystemNotifications.init(onTap: (_) {});
      await settle();

      await SystemNotifications.showCall(callId: 'c-2', peerName: '  ');

      expect(plugin.shows.single.body, 'Неизвестный звонит');
    });

    test('showCall(video: true): заголовок «Входящий видеозвонок»', () async {
      useLinux();
      SystemNotifications.init(onTap: (_) {});
      await settle();

      await SystemNotifications.showCall(
        callId: 'c-3',
        peerName: 'Алиса',
        video: true,
      );

      final call = plugin.shows.single;
      expect(call.title, 'Входящий видеозвонок');
      expect(call.body, 'Алиса звонит');
      expect(call.payload, 'call:c-3');
      // Кнопки и важность те же, что у аудиозвонка (docs/video/06).
      final linux = call.details!.linux!;
      expect(linux.urgency, LinuxNotificationUrgency.critical);
      expect(linux.actions.map((a) => a.key), ['accept', 'reject']);
    });

    test(
      'повторный showCall того же звонка — тот же id (без дублей)',
      () async {
        useLinux();
        SystemNotifications.init(onTap: (_) {});
        await settle();

        await SystemNotifications.showCall(callId: 'c-1', peerName: 'Алиса');
        await SystemNotifications.showCall(callId: 'c-1', peerName: 'Алиса');
        await SystemNotifications.showCall(callId: 'c-2', peerName: 'Боб');

        final ids = plugin.shows.map((s) => s.id).toList();
        expect(ids[0], ids[1]);
        expect(ids[2], isNot(ids[0]));
      },
    );

    test('cancelCall убирает уведомление этого звонка', () async {
      useLinux();
      SystemNotifications.init(onTap: (_) {});
      await settle();

      await SystemNotifications.showCall(callId: 'c-1', peerName: 'Алиса');
      await SystemNotifications.showCall(callId: 'c-2', peerName: 'Боб');
      final firstId = plugin.shows[0].id;
      final secondId = plugin.shows[1].id;

      await SystemNotifications.cancelCall('c-1');

      expect(plugin.cancels, [firstId]);
      expect(plugin.cancels, isNot(contains(secondId)));
      // Повторная отмена — no-op (id уже забыт).
      await SystemNotifications.cancelCall('c-1');
      expect(plugin.cancels, [firstId]);
    });

    test('клик по уведомлению звонка — onCallTap, не onTap чата', () async {
      useLinux();
      final chats = <String>[];
      final calls = <String>[];
      SystemNotifications.init(onTap: chats.add, onCallTap: calls.add);
      await settle();

      plugin.onResponse?.call(
        const NotificationResponse(
          id: 1,
          payload: 'call:c-7',
          notificationResponseType:
              NotificationResponseType.selectedNotification,
        ),
      );

      expect(calls, ['c-7']);
      expect(chats, isEmpty);
    });

    test('кнопки уведомления → onCallAction(accept/reject, callId)', () async {
      useLinux();
      final actions = <String>[];
      SystemNotifications.init(
        onTap: (_) {},
        onCallAction: (action, callId) => actions.add('$action:$callId'),
      );
      await settle();

      plugin.onResponse?.call(
        const NotificationResponse(
          id: 1,
          actionId: 'accept',
          payload: 'call:c-7',
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
        ),
      );
      plugin.onResponse?.call(
        const NotificationResponse(
          id: 1,
          actionId: 'reject',
          payload: 'call:c-8',
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
        ),
      );

      expect(actions, ['accept:c-7', 'reject:c-8']);
    });
  });

  group('Android: канал tiho/notifications', () {
    late List<MethodCall> calls;

    void useAndroid() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
    }

    void mockChannel() {
      calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'requestPermission') return true;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }

    test('showCall передаёт callId и имя в нативный канал', () async {
      useAndroid();
      mockChannel();
      SystemNotifications.init(onTap: (_) {});

      await SystemNotifications.showCall(callId: 'c-1', peerName: 'Алиса');

      final call = calls.firstWhere((c) => c.method == 'showCall');
      final args = Map<String, dynamic>.from(call.arguments as Map);
      expect(args['callId'], 'c-1');
      expect(args['peerName'], 'Алиса');
      expect(args['video'], isFalse);
      expect(args.containsKey('avatarPath'), isFalse);
    });

    test(
      'showCall(video: true) передаёт video: true в нативный канал',
      () async {
        useAndroid();
        mockChannel();
        SystemNotifications.init(onTap: (_) {});

        await SystemNotifications.showCall(
          callId: 'c-2',
          peerName: 'Алиса',
          video: true,
        );

        final call = calls.firstWhere((c) => c.method == 'showCall');
        final args = Map<String, dynamic>.from(call.arguments as Map);
        expect(args['video'], isTrue);
      },
    );

    test('cancelCall передаёт callId в нативный канал', () async {
      useAndroid();
      mockChannel();
      SystemNotifications.init(onTap: (_) {});

      await SystemNotifications.cancelCall('c-1');

      final call = calls.firstWhere((c) => c.method == 'cancelCall');
      expect((call.arguments as Map)['callId'], 'c-1');
    });

    test('callAction из канала (кнопка «Принять») → onCallAction', () async {
      useAndroid();
      mockChannel();
      final actions = <String>[];
      SystemNotifications.init(
        onTap: (_) {},
        onCallAction: (action, callId) => actions.add('$action:$callId'),
      );

      // Нативная сторона шлёт callAction при нажатии кнопки уведомления.
      await messenger.handlePlatformMessage(
        'tiho/notifications',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('callAction', <String, String>{
            'action': 'accept',
            'callId': 'c-9',
          }),
        ),
        (_) {},
      );

      expect(actions, ['accept:c-9']);
    });

    test('callAction без callId игнорируется', () async {
      useAndroid();
      mockChannel();
      final actions = <String>[];
      SystemNotifications.init(
        onTap: (_) {},
        onCallAction: (action, callId) => actions.add('$action:$callId'),
      );

      await messenger.handlePlatformMessage(
        'tiho/notifications',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('callAction', <String, String>{'action': 'reject'}),
        ),
        (_) {},
      );

      expect(actions, isEmpty);
    });
  });
}
