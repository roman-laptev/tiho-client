import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/data/database.dart';
import 'package:messenger_client/providers/data_providers.dart';
import 'package:messenger_client/providers/notifications_provider.dart';
import 'package:messenger_client/providers/presence_provider.dart';
import 'package:messenger_client/providers/profiles_provider.dart';
import 'package:messenger_client/services/system_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_notifications_plugin.dart';

/// Тесты фоновых системных уведомлений: Android (нативный канал) и
/// десктоп Linux (flutter_local_notifications).
///
/// Android: когда приложение в фоне (`appForegroundProvider == false`) или
/// окно уже потеряло фокус (`lifecycleState == inactive` — окно после Home,
/// пока `hidden` ещё не пришёл), вместо in-app баннера показывается системное
/// уведомление:
/// - заголовок всегда «Тихий»;
/// - текст «Название группы: текст» для групп (`grp:...`; название из
///   локальной БД, фоллбек — из chat_id), «Имя: текст» для 1:1;
/// - в фоне баннер НЕ ставится (ранний выход);
/// - настройка `background_notifications` (дефолт true) отключает показ.
///
/// Linux: системное уведомление, когда приложение не на переднем плане ИЛИ
/// окно не в фокусе:
/// - заголовок «Тихий»;
/// - тело «Имя: текст» для 1:1 и «Группа · Имя: текст» для групп;
/// - в фоне баннер НЕ ставится (ранний выход).
///
/// Ветка macOS (`windowFocusedProvider`) и Android не меняются; на macOS
/// настройка `background_notifications` тоже учитывается.

class _FakeEnabled extends NotificationsEnabledNotifier {
  _FakeEnabled(this._value);
  final bool _value;
  @override
  bool build() => _value;
}

class _FakeBackgroundEnabled extends BackgroundNotificationsEnabledNotifier {
  _FakeBackgroundEnabled(this._value);
  final bool _value;
  @override
  bool build() => _value;
}

class _FakeActiveChat extends ActiveChatIdNotifier {
  _FakeActiveChat(this._value);
  final String? _value;
  @override
  String? build() => _value;
}

class _FakeClientId extends ClientIdNotifier {
  _FakeClientId(this._value);
  final String? _value;
  @override
  String? build() => _value;
}

class _FakeWindowFocused extends WindowFocusedNotifier {
  _FakeWindowFocused(this._value);
  final bool _value;
  @override
  bool build() => _value;
}

class _FakeAppForeground extends AppForegroundNotifier {
  _FakeAppForeground(this._value);
  final bool _value;
  @override
  bool build() => _value;
}

/// Создаёт контейнер с заданными переопределениями.
ProviderContainer _container({
  bool enabled = true,
  bool backgroundEnabled = true,
  bool appForeground = false,
  String? activeChat,
  String? me = 'me',
  bool windowFocused = true,
  AppDatabase? db,
}) {
  final c = ProviderContainer(
    overrides: [
      notificationsEnabledProvider.overrideWith(() => _FakeEnabled(enabled)),
      backgroundNotificationsEnabledProvider.overrideWith(
        () => _FakeBackgroundEnabled(backgroundEnabled),
      ),
      appForegroundProvider.overrideWith(
        () => _FakeAppForeground(appForeground),
      ),
      activeChatIdProvider.overrideWith(() => _FakeActiveChat(activeChat)),
      clientIdProvider.overrideWith(() => _FakeClientId(me)),
      windowFocusedProvider.overrideWith(
        () => _FakeWindowFocused(windowFocused),
      ),
      // Профили не нужны для правил — отдаём пустые. БД по умолчанию нет
      // (фоллбек названия группы из chat_id), в тестах про название — своя.
      profilesProvider.overrideWith((ref) => Stream.value(const {})),
      databaseProvider.overrideWithValue(db),
    ],
  );
  addTearDown(c.dispose);
  return c;
}

/// Перехватывает вызовы нативного канала уведомлений `tiho/notifications`.
List<MethodCall> _mockNotificationsChannel() {
  final calls = <MethodCall>[];
  const channel = MethodChannel('tiho/notifications');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    calls.add(call);
    if (call.method == 'requestPermission') return true;
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return calls;
}

/// Делает вид, что тест запущен на Android (`SystemNotifications.isAndroid`).
void _useAndroid() {
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
}

/// Делает вид, что тест запущен на macOS.
void _useMacOS() {
  debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
}

/// Вызовы `show` из перехваченного канала.
List<MethodCall> _showCalls(List<MethodCall> calls) =>
    calls.where((call) => call.method == 'show').toList();

/// Окно после Home: lifecycle ещё `inactive` (`hidden` на медленном
/// устройстве приходит позже). После теста возвращаем `resumed`.
void _lifecycleInactive() {
  final b = TestWidgetsFlutterBinding.instance;
  b.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  addTearDown(
    () => b.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
  );
}

/// Даёт завершиться асинхронным `SystemNotifications.show` (unawaited)
/// и чтению чата из локальной БД.
Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Разрешение кэшируется статически (один запрос за запуск) — сбрасываем
  // перед каждым тестом, чтобы тесты не зависели от порядка запуска.
  setUp(SystemNotifications.debugResetPermission);

  group('Android: приложение в фоне', () {
    test('1:1 → title «Тихий», body «Имя: текст», баннера нет', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final c = _container(activeChat: 'chatA', appForeground: false);
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');
      await _settle();

      final show = _showCalls(calls);
      expect(show, hasLength(1));
      expect(show.single.arguments, {
        'title': 'Тихий',
        'body': 'bob: привет',
        'chatId': 'chatB',
      });
      // В фоне in-app баннер не ставится.
      expect(c.read(notificationProvider), isNull);
    });

    test('группа → body «Имя Группы: текст»', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final c = _container(activeChat: 'chatA', appForeground: false);
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(
        chatId: 'grp:team',
        from: 'bob',
        text: 'всем привет',
      );
      await _settle();

      final args = _showCalls(calls).single.arguments as Map;
      expect(args['title'], 'Тихий');
      expect(args['body'], 'team: всем привет');
      expect(args['chatId'], 'grp:team');
      expect(c.read(notificationProvider), isNull);
    });

    test('pending_key → body «Ожидание ключа…»', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final c = _container(activeChat: 'chatA', appForeground: false);
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(
        chatId: 'chatB',
        from: 'bob',
        pendingKey: true,
      );
      await _settle();

      final args = _showCalls(calls).single.arguments as Map;
      expect(args['body'], 'bob: Ожидание ключа…');
    });

    test('медиа → body «Имя: 📷 Фото»', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final c = _container(activeChat: 'chatA', appForeground: false);
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(
        chatId: 'chatB',
        from: 'bob',
        mediaMime: 'image/jpeg',
      );
      await _settle();

      final args = _showCalls(calls).single.arguments as Map;
      expect(args['body'], 'bob: 📷 Фото');
    });

    test('своё сообщение → уведомления нет', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final c = _container(me: 'me', appForeground: false);
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(chatId: 'chatB', from: 'me', text: 'моё');
      await _settle();

      expect(_showCalls(calls), isEmpty);
      expect(c.read(notificationProvider), isNull);
    });

    test('настройка выключена → уведомления нет', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final c = _container(
        activeChat: 'chatA',
        appForeground: false,
        backgroundEnabled: false,
      );
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');
      await _settle();

      expect(_showCalls(calls), isEmpty);
      expect(c.read(notificationProvider), isNull);
    });

    test('приложение на переднем плане → системное не показывается', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final c = _container(activeChat: 'chatA', appForeground: true);
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');
      await _settle();

      expect(_showCalls(calls), isEmpty);
      // Работает обычный in-app баннер.
      expect(c.read(notificationProvider), isNotNull);
    });
  });

  group('Android: окно после Home (lifecycle inactive)', () {
    test('inactive → уведомление, баннера нет', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final c = _container(activeChat: 'chatA', appForeground: true);
      _lifecycleInactive();
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');
      await _settle();

      final show = _showCalls(calls);
      expect(show, hasLength(1));
      expect(show.single.arguments, {
        'title': 'Тихий',
        'body': 'bob: привет',
        'chatId': 'chatB',
      });
      // Presence не тронут: для собеседников мы всё ещё «в сети».
      expect(c.read(appForegroundProvider), isTrue);
      expect(c.read(notificationProvider), isNull);
    });

    test('inactive, настройка выключена → уведомления нет', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final c = _container(
        activeChat: 'chatA',
        appForeground: true,
        backgroundEnabled: false,
      );
      _lifecycleInactive();
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');
      await _settle();

      expect(_showCalls(calls), isEmpty);
      expect(c.read(notificationProvider), isNull);
    });
  });

  group('Android: название группы из БД', () {
    test('название из БД → body «Все + deepseek: текст»', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await db.upsertChat(
        'grp:team',
        ['me', 'bob'],
        0,
        title: 'Все + deepseek',
      );
      final c = _container(activeChat: 'chatA', appForeground: false, db: db);
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(
        chatId: 'grp:team',
        from: 'bob',
        text: 'всем привет',
      );
      await _settle();

      final args = _showCalls(calls).single.arguments as Map;
      expect(args['title'], 'Тихий');
      expect(args['body'], 'Все + deepseek: всем привет');
      expect(args['chatId'], 'grp:team');
    });

    test('пустое название в БД → фоллбек из chat_id', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await db.upsertChat('grp:team', ['me', 'bob'], 0);
      final c = _container(activeChat: 'chatA', appForeground: false, db: db);
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(
        chatId: 'grp:team',
        from: 'bob',
        text: 'всем привет',
      );
      await _settle();

      final args = _showCalls(calls).single.arguments as Map;
      expect(args['body'], 'team: всем привет');
    });

    test('чата нет в БД → фоллбек из chat_id', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final c = _container(activeChat: 'chatA', appForeground: false, db: db);
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(
        chatId: 'grp:new',
        from: 'bob',
        text: 'привет',
      );
      await _settle();

      final args = _showCalls(calls).single.arguments as Map;
      expect(args['body'], 'new: привет');
    });

    test('1:1 — имя отправителя, название из БД не используется', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await db.upsertChat('chatB', ['me', 'bob'], 0, title: 'Не группа');
      final c = _container(activeChat: 'chatA', appForeground: false, db: db);
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');
      await _settle();

      final args = _showCalls(calls).single.arguments as Map;
      expect(args['body'], 'bob: привет');
    });
  });

  group('Linux: окно не в фокусе / приложение в фоне', () {
    late FakeNotificationsPlugin plugin;

    /// Делает вид, что тест запущен на Linux.
    void useLinux() {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
    }

    setUp(() {
      plugin = FakeNotificationsPlugin();
      SystemNotifications.debugPlugin = plugin;
      addTearDown(SystemNotifications.debugResetPlugin);
    });

    test(
      'окно не в фокусе, 1:1 → «Тихий» / «Имя: текст», без баннера',
      () async {
        useLinux();
        final c = _container(
          activeChat: 'chatA',
          appForeground: true,
          windowFocused: false,
        );
        final notifier = c.read(notificationProvider.notifier);

        notifier.onDecryptedMessage(
          chatId: 'chatB',
          from: 'bob',
          text: 'привет',
        );
        await _settle();

        expect(plugin.shows, hasLength(1));
        final call = plugin.shows.single;
        expect(call.title, 'Тихий');
        expect(call.body, 'bob: привет');
        expect(call.payload, 'chatB');
        // В фоне in-app баннер не ставится.
        expect(c.read(notificationProvider), isNull);
      },
    );

    test('группа → тело «Группа · Имя: текст» (название из БД)', () async {
      useLinux();
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await db.upsertChat(
        'grp:team',
        ['me', 'bob'],
        0,
        title: 'Все + deepseek',
      );
      final c = _container(
        activeChat: 'chatA',
        appForeground: true,
        windowFocused: false,
        db: db,
      );
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(
        chatId: 'grp:team',
        from: 'bob',
        text: 'всем привет',
      );
      await _settle();

      final call = plugin.shows.single;
      expect(call.title, 'Тихий');
      expect(call.body, 'Все + deepseek · bob: всем привет');
      expect(call.payload, 'grp:team');
      expect(c.read(notificationProvider), isNull);
    });

    test('группа без названия в БД → фоллбек из chat_id', () async {
      useLinux();
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final c = _container(
        activeChat: 'chatA',
        appForeground: true,
        windowFocused: false,
        db: db,
      );
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(
        chatId: 'grp:team',
        from: 'bob',
        text: 'всем привет',
      );
      await _settle();

      final call = plugin.shows.single;
      expect(call.body, 'team · bob: всем привет');
      expect(call.payload, 'grp:team');
    });

    test('приложение в фоне → уведомление, даже если окно в фокусе', () async {
      useLinux();
      final c = _container(
        activeChat: 'chatA',
        appForeground: false,
        windowFocused: true,
      );
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');
      await _settle();

      expect(plugin.shows, hasLength(1));
      expect(c.read(notificationProvider), isNull);
    });

    test(
      'окно в фокусе и передний план → системного нет, есть баннер',
      () async {
        useLinux();
        final c = _container(
          activeChat: 'chatA',
          appForeground: true,
          windowFocused: true,
        );
        final notifier = c.read(notificationProvider.notifier);

        notifier.onDecryptedMessage(
          chatId: 'chatB',
          from: 'bob',
          text: 'привет',
        );
        await _settle();

        expect(plugin.shows, isEmpty);
        expect(c.read(notificationProvider), isNotNull);
      },
    );

    test('настройка выключена → уведомления нет', () async {
      useLinux();
      final c = _container(
        activeChat: 'chatA',
        appForeground: true,
        windowFocused: false,
        backgroundEnabled: false,
      );
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');
      await _settle();

      expect(plugin.shows, isEmpty);
      expect(c.read(notificationProvider), isNull);
    });
  });

  test('macOS: настройка выключена → системного уведомления нет', () async {
    _useMacOS();
    final calls = _mockNotificationsChannel();
    final c = _container(
      activeChat: 'chatA',
      windowFocused: false,
      backgroundEnabled: false,
    );
    final notifier = c.read(notificationProvider.notifier);

    notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');
    await _settle();

    expect(_showCalls(calls), isEmpty);
  });

  test('macOS: ветка windowFocused не изменилась', () async {
    _useMacOS();
    final calls = _mockNotificationsChannel();
    final c = _container(activeChat: 'chatA', windowFocused: false);
    final notifier = c.read(notificationProvider.notifier);

    notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');
    await _settle();

    final show = _showCalls(calls);
    expect(show, hasLength(1));
    expect(show.single.arguments, {
      'title': 'bob',
      'body': 'привет',
      'chatId': 'chatB',
    });
  });

  group('настройка background_notifications', () {
    setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

    test('по умолчанию включена', () async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      c.read(backgroundNotificationsEnabledProvider);
      await Future<void>.delayed(Duration.zero);

      expect(c.read(backgroundNotificationsEnabledProvider), isTrue);
    });

    test('set(false) сохраняет значение в prefs', () async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      // Сначала даём завершиться асинхронной загрузке из prefs.
      c.read(backgroundNotificationsEnabledProvider);
      await Future<void>.delayed(Duration.zero);

      await c.read(backgroundNotificationsEnabledProvider.notifier).set(false);

      expect(c.read(backgroundNotificationsEnabledProvider), isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('background_notifications'), isFalse);
    });

    test('сохранённое значение читается из prefs', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'background_notifications': false,
      });
      final c = ProviderContainer();
      addTearDown(c.dispose);
      c.read(backgroundNotificationsEnabledProvider);
      await Future<void>.delayed(Duration.zero);

      expect(c.read(backgroundNotificationsEnabledProvider), isFalse);
    });

    test(
      'на Linux настройка сохраняется так же (общая для платформ)',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final c = ProviderContainer();
        addTearDown(c.dispose);
        c.read(backgroundNotificationsEnabledProvider);
        await Future<void>.delayed(Duration.zero);

        await c
            .read(backgroundNotificationsEnabledProvider.notifier)
            .set(false);

        expect(c.read(backgroundNotificationsEnabledProvider), isFalse);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getBool('background_notifications'), isFalse);
      },
    );
  });
}
