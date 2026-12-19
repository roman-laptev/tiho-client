import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/services/system_notifications.dart';

/// Тесты обёртки системных уведомлений macOS (`SystemNotifications`).
///
/// Нативный канал `tiho/notifications` подменяется моком, платформа —
/// через `debugDefaultTargetPlatformOverride`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('tiho/notifications');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> calls;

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
  setUp(SystemNotifications.debugResetPermission);

  test('на других платформах show — no-op (канал не вызывается)', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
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

    /// Даёт завершиться асинхронным вызовам канала (unawaited).
    Future<void> settle() async {
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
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
