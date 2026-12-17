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
}
