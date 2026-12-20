import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/services/system_notifications.dart';

import 'fake_notifications_plugin.dart';

/// Тесты обёртки системных уведомлений (`SystemNotifications`).
///
/// Нативный канал `tiho/notifications` подменяется моком, платформа —
/// через `debugDefaultTargetPlatformOverride`. Для Linux плагин
/// `flutter_local_notifications` подменяется через [FakeNotificationsPlugin].
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('tiho/notifications');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> calls;

  /// Даёт завершиться асинхронным вызовам (unawaited / initialize плагина).
  Future<void> settle() async {
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// Ставит мок канала; [permission] — ответ на `requestPermission`.
  void mockChannel({bool permission = true}) {
    calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'requestPermission') return permission;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }

  /// Включает «macOS» на время теста.
  void useMacOS() {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
  }

  // Разрешение кэшируется статически (один запрос за запуск) — сбрасываем
  // перед каждым тестом, чтобы тесты не зависели от порядка запуска.
  setUp(() {
    SystemNotifications.debugResetPermission();
    SystemNotifications.debugResetPlugin();
  });

  test('на других платформах show — no-op (канал не вызывается)', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    mockChannel();

    await SystemNotifications.show(title: 'Боб', body: 'привет', chatId: 'c');

    expect(SystemNotifications.isSupported, isFalse);
    expect(calls, isEmpty);
  });

  test('на macOS разрешение запрашивается один раз за запуск', () async {
    useMacOS();
    mockChannel();

    expect(SystemNotifications.isSupported, isTrue);
    expect(await SystemNotifications.requestPermission(), isTrue);
    expect(await SystemNotifications.requestPermission(), isTrue);
    expect(
      calls.where((call) => call.method == 'requestPermission'),
      hasLength(1),
    );
  });

  test('на macOS show передаёт title/body/chatId в канал', () async {
    useMacOS();
    mockChannel();

    await SystemNotifications.show(
      title: 'Боб',
      body: 'привет',
      chatId: 'chatB',
    );

    final show = calls.firstWhere((call) => call.method == 'show');
    expect(show.arguments, {
      'title': 'Боб',
      'body': 'привет',
      'chatId': 'chatB',
    });
  });

  test('отказ в разрешении не мешает show (нативный fallback)', () async {
    useMacOS();
    mockChannel(permission: false);

    await SystemNotifications.show(title: 'Боб', body: 'привет', chatId: 'c');

    // Разрешение запрошено, но даже при отказе show уходит в нативный код:
    // Swift сам включает fallback (звук, Dock-бейдж, подпрыгивание иконки).
    expect(
      calls.where((call) => call.method == 'requestPermission'),
      hasLength(1),
    );
    expect(calls.where((call) => call.method == 'show'), hasLength(1));
  });

  test('notificationTap вызывает onTap с chatId', () async {
    useMacOS();
    mockChannel();
    final tapped = <String>[];
    SystemNotifications.init(onTap: tapped.add);

    await messenger.handlePlatformMessage(
      'tiho/notifications',
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('notificationTap', {'chatId': 'chatB'}),
      ),
      (_) {},
    );

    expect(tapped, ['chatB']);
  });

  test('notificationTap с пустым chatId игнорируется', () async {
    useMacOS();
    mockChannel();
    final tapped = <String>[];
    SystemNotifications.init(onTap: tapped.add);

    await messenger.handlePlatformMessage(
      'tiho/notifications',
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('notificationTap', {'chatId': ''}),
      ),
      (_) {},
    );

    expect(tapped, isEmpty);
  });

  group('Linux (flutter_local_notifications)', () {
    const backgroundChannel = MethodChannel('tiho/background');
    late FakeNotificationsPlugin plugin;
    late List<MethodCall> backgroundCalls;

    /// Включает «Linux» на время теста.
    void useLinux() {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
    }

    /// Мок канала foreground service (`tiho/background`).
    void mockBackgroundChannel() {
      backgroundCalls = <MethodCall>[];
      messenger.setMockMethodCallHandler(backgroundChannel, (call) async {
        backgroundCalls.add(call);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(backgroundChannel, null),
      );
    }

    setUp(() {
      plugin = FakeNotificationsPlugin();
      SystemNotifications.debugPlugin = plugin;
    });

    test('isSupported/isLinux/isPluginDesktop на Linux', () {
      useLinux();
      expect(SystemNotifications.isSupported, isTrue);
      expect(SystemNotifications.isLinux, isTrue);
      expect(SystemNotifications.isAndroid, isFalse);
      expect(SystemNotifications.isMacOS, isFalse);
      expect(SystemNotifications.isPluginDesktop, isTrue);
    });

    test('init инициализирует плагин LinuxInitializationSettings', () async {
      useLinux();
      SystemNotifications.init(onTap: (_) {});
      await settle();

      final linux = plugin.settings?.linux;
      expect(linux, isNotNull);
      expect(linux!.defaultActionName, 'Открыть');
      final icon = linux.defaultIcon;
      expect(icon, isA<AssetsLinuxIcon>());
      expect(
        (icon! as AssetsLinuxIcon).relativePath,
        'linux/runner/icons/app_icon.png',
      );
    });

    test('show передаёт title/body/payload и иконку приложения', () async {
      useLinux();
      SystemNotifications.init(onTap: (_) {});
      await settle();

      await SystemNotifications.show(
        title: 'Тихий',
        body: 'bob: привет',
        chatId: 'chatB',
      );

      expect(plugin.shows, hasLength(1));
      final call = plugin.shows.single;
      expect(call.title, 'Тихий');
      expect(call.body, 'bob: привет');
      expect(call.payload, 'chatB');
      final linux = call.details?.linux;
      expect(linux, isNotNull);
      final icon = linux!.icon;
      expect(icon, isA<AssetsLinuxIcon>());
      expect(
        (icon! as AssetsLinuxIcon).relativePath,
        'linux/runner/icons/app_icon.png',
      );
      expect(linux.urgency, LinuxNotificationUrgency.normal);
    });

    test('show без init — плагин инициализируется лениво', () async {
      useLinux();

      await SystemNotifications.show(
        title: 'Тихий',
        body: 'bob: привет',
        chatId: 'c',
      );

      expect(plugin.settings, isNotNull);
      expect(plugin.shows, hasLength(1));
    });

    test('несколько уведомлений получают разные id', () async {
      useLinux();
      SystemNotifications.init(onTap: (_) {});
      await settle();

      await SystemNotifications.show(title: 'Тихий', body: 'a', chatId: 'c1');
      await SystemNotifications.show(title: 'Тихий', body: 'b', chatId: 'c2');

      expect(plugin.shows.map((s) => s.id).toSet(), hasLength(2));
    });

    test('requestPermission на Linux — true без вызова канала', () async {
      useLinux();
      mockChannel();

      expect(await SystemNotifications.requestPermission(), isTrue);
      expect(calls, isEmpty);
    });

    test('тап по уведомлению открывает чат по payload', () async {
      useLinux();
      final tapped = <String>[];
      SystemNotifications.init(onTap: tapped.add);
      await settle();

      plugin.onResponse?.call(
        const NotificationResponse(
          id: 1,
          payload: 'chatB',
          notificationResponseType:
              NotificationResponseType.selectedNotification,
        ),
      );

      expect(tapped, ['chatB']);
    });

    test('тап с пустым payload игнорируется', () async {
      useLinux();
      final tapped = <String>[];
      SystemNotifications.init(onTap: tapped.add);
      await settle();

      plugin.onResponse?.call(
        const NotificationResponse(
          id: 1,
          payload: '',
          notificationResponseType:
              NotificationResponseType.selectedNotification,
        ),
      );

      expect(tapped, isEmpty);
    });

    test('startBackground/stopBackground на Linux — no-op', () async {
      useLinux();
      mockBackgroundChannel();

      await SystemNotifications.startBackground();
      await SystemNotifications.stopBackground();

      expect(backgroundCalls, isEmpty);
    });
  });

  group('Android', () {
    const backgroundChannel = MethodChannel('tiho/background');
    late List<MethodCall> backgroundCalls;

    /// Включает «Android» на время теста.
    void useAndroid() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
    }

    /// Мок канала foreground service (`tiho/background`).
    void mockBackgroundChannel() {
      backgroundCalls = <MethodCall>[];
      messenger.setMockMethodCallHandler(backgroundChannel, (call) async {
        backgroundCalls.add(call);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(backgroundChannel, null),
      );
    }

    test('isSupported/isAndroid на Android', () {
      useAndroid();
      expect(SystemNotifications.isSupported, isTrue);
      expect(SystemNotifications.isAndroid, isTrue);
      expect(SystemNotifications.isMacOS, isFalse);
    });

    test('разрешение POST_NOTIFICATIONS запрашивается один раз', () async {
      useAndroid();
      mockChannel(permission: true);

      expect(await SystemNotifications.requestPermission(), isTrue);
      expect(await SystemNotifications.requestPermission(), isTrue);
      expect(
        calls.where((call) => call.method == 'requestPermission'),
        hasLength(1),
      );
    });

    test('show передаёт title/body/chatId в канал', () async {
      useAndroid();
      mockChannel();

      await SystemNotifications.show(
        title: 'Тихий',
        body: 'bob: привет',
        chatId: 'chatB',
      );

      final show = calls.firstWhere((call) => call.method == 'show');
      expect(show.arguments, {
        'title': 'Тихий',
        'body': 'bob: привет',
        'chatId': 'chatB',
      });
    });

    test('show передаёт avatarPath, если он задан', () async {
      useAndroid();
      mockChannel();

      await SystemNotifications.show(
        title: 'Тихий',
        body: 'bob: привет',
        chatId: 'chatB',
        avatarPath: '/tmp/avatars/v1.jpg',
      );

      final show = calls.firstWhere((call) => call.method == 'show');
      expect(show.arguments, {
        'title': 'Тихий',
        'body': 'bob: привет',
        'chatId': 'chatB',
        'avatarPath': '/tmp/avatars/v1.jpg',
      });
    });

    test('init забирает chatId холодного старта', () async {
      useAndroid();
      calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'getInitialChatId') return 'chatCold';
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final tapped = <String>[];

      SystemNotifications.init(onTap: tapped.add);
      await settle();

      expect(tapped, ['chatCold']);
    });

    test('init без холодного старта onTap не вызывает', () async {
      useAndroid();
      mockChannel();
      final tapped = <String>[];

      SystemNotifications.init(onTap: tapped.add);
      await settle();

      expect(tapped, isEmpty);
    });

    test('notificationTap (тёплый старт) вызывает onTap', () async {
      useAndroid();
      mockChannel();
      final tapped = <String>[];
      SystemNotifications.init(onTap: tapped.add);
      await settle();

      await messenger.handlePlatformMessage(
        'tiho/notifications',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('notificationTap', {'chatId': 'chatWarm'}),
        ),
        (_) {},
      );

      expect(tapped, ['chatWarm']);
    });

    test('startBackground/stopBackground шлют start/stop', () async {
      useAndroid();
      mockBackgroundChannel();

      await SystemNotifications.startBackground();
      await SystemNotifications.stopBackground();

      expect(backgroundCalls.map((c) => c.method).toList(), ['start', 'stop']);
    });

    test('на macOS startBackground/stopBackground — no-op', () async {
      useMacOS();
      mockBackgroundChannel();

      await SystemNotifications.startBackground();
      await SystemNotifications.stopBackground();

      expect(backgroundCalls, isEmpty);
    });
  });
}
