import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/data/database.dart';
import 'package:messenger_client/providers/data_providers.dart';
import 'package:messenger_client/providers/notifications_provider.dart';
import 'package:messenger_client/providers/presence_provider.dart';
import 'package:messenger_client/providers/profiles_provider.dart';
import 'package:path/path.dart' as p;

/// Тесты правил показа in-app баннера (`NotificationNotifier`).
///
/// Баннер теперь получает УЖЕ расшифрованный текст из `auth_provider`
/// через `onDecryptedMessage` (раньше парсил сырые WS-кадры и показывал
/// base64-шифротекст — это был баг). Здесь проверяем правила показа:
/// - не свои сообщения;
/// - не из открытого чата;
/// - только когда открыт какой-то чат;
/// - уважаем выключенные уведомления;
/// - pending_key → «Ожидание ключа…»;
/// - медиа → тип (📷/🎬/📎);
/// - таймер не перезапускается при новом сообщении;
/// - системное уведомление macOS (`tiho/notifications`) — только когда окно
///   не в фокусе/свёрнуто (в том числе для сообщения из открытого чата).

/// Управляемый notifier для переопределения в тестах.
class _FakeEnabled extends NotificationsEnabledNotifier {
  _FakeEnabled(this._value);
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
  String? activeChat,
  String? me = 'me',
  bool windowFocused = true,
  bool appForeground = true,
  Map<String, Profile> profiles = const {},
}) {
  final c = ProviderContainer(
    overrides: [
      notificationsEnabledProvider.overrideWith(() => _FakeEnabled(enabled)),
      activeChatIdProvider.overrideWith(() => _FakeActiveChat(activeChat)),
      clientIdProvider.overrideWith(() => _FakeClientId(me)),
      windowFocusedProvider.overrideWith(
        () => _FakeWindowFocused(windowFocused),
      ),
      appForegroundProvider.overrideWith(
        () => _FakeAppForeground(appForeground),
      ),
      // Профили и БД не нужны для правил — отдаём пустые/пусто.
      profilesProvider.overrideWith((ref) => Stream.value(profiles)),
      databaseProvider.overrideWithValue(null),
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

/// Делает вид, что тест запущен на macOS (`SystemNotifications.isSupported`).
void _useMacOS() {
  debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
}

/// Делает вид, что тест запущен на Android (фоновые системные уведомления).
void _useAndroid() {
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
}

/// Вызовы `show` из перехваченного канала.
List<MethodCall> _showCalls(List<MethodCall> calls) =>
    calls.where((call) => call.method == 'show').toList();

/// Даёт завершиться асинхронным `SystemNotifications.show` (unawaited).
Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('показывает баннер для чужого сообщения в другом чате', () {
    final c = _container(activeChat: 'chatA');
    final notifier = c.read(notificationProvider.notifier);

    notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');

    final data = c.read(notificationProvider);
    expect(data, isNotNull);
    expect(data!.chatId, 'chatB');
    expect(data.from, 'bob');
    expect(data.text, 'привет');
  });

  test('не показывает свои сообщения', () {
    final c = _container(activeChat: 'chatA', me: 'me');
    final notifier = c.read(notificationProvider.notifier);

    notifier.onDecryptedMessage(chatId: 'chatB', from: 'me', text: 'моё');

    expect(c.read(notificationProvider), isNull);
  });

  test('не показывает сообщения из открытого чата', () {
    final c = _container(activeChat: 'chatA');
    final notifier = c.read(notificationProvider.notifier);

    notifier.onDecryptedMessage(chatId: 'chatA', from: 'bob', text: 'тут');

    expect(c.read(notificationProvider), isNull);
  });

  test('не показывает, если ни один чат не открыт', () {
    final c = _container(activeChat: null);
    final notifier = c.read(notificationProvider.notifier);

    notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'x');

    expect(c.read(notificationProvider), isNull);
  });

  test('не показывает при выключенных уведомлениях', () {
    final c = _container(activeChat: 'chatA', enabled: false);
    final notifier = c.read(notificationProvider.notifier);

    notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'x');

    expect(c.read(notificationProvider), isNull);
  });

  test('pending_key → «Ожидание ключа…»', () {
    final c = _container(activeChat: 'chatA');
    final notifier = c.read(notificationProvider.notifier);

    notifier.onDecryptedMessage(
      chatId: 'grp:team',
      from: 'bob',
      pendingKey: true,
    );

    final data = c.read(notificationProvider);
    expect(data, isNotNull);
    expect(data!.text, 'Ожидание ключа…');
    // Группа определяется по префиксу chat_id.
    expect(data.groupName, 'team');
  });

  test('медиа → тип вложения', () {
    final c = _container(activeChat: 'chatA');
    final notifier = c.read(notificationProvider.notifier);

    notifier.onDecryptedMessage(
      chatId: 'chatB',
      from: 'bob',
      mediaMime: 'image/jpeg',
    );
    expect(c.read(notificationProvider)!.text, '📷 Фото');

    notifier.onDecryptedMessage(
      chatId: 'chatB',
      from: 'bob',
      mediaMime: 'video/mp4',
    );
    expect(c.read(notificationProvider)!.text, '🎬 Видео');

    notifier.onDecryptedMessage(
      chatId: 'chatB',
      from: 'bob',
      mediaMime: 'application/pdf',
    );
    expect(c.read(notificationProvider)!.text, '📎 Файл');
  });

  test('пустой текст не показывает баннер', () {
    final c = _container(activeChat: 'chatA');
    final notifier = c.read(notificationProvider.notifier);

    notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: '   ');

    expect(c.read(notificationProvider), isNull);
  });

  test('длинный текст обрезается до 60 символов + «...»', () {
    final c = _container(activeChat: 'chatA');
    final notifier = c.read(notificationProvider.notifier);

    final long = 'a' * 100;
    notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: long);

    final text = c.read(notificationProvider)!.text;
    expect(text.length, 63); // 60 + '...'
    expect(text.endsWith('...'), isTrue);
  });

  test('dismiss скрывает баннер', () {
    final c = _container(activeChat: 'chatA');
    final notifier = c.read(notificationProvider.notifier);

    notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'x');
    expect(c.read(notificationProvider), isNotNull);

    notifier.dismiss();
    expect(c.read(notificationProvider), isNull);
  });

  group('системные уведомления macOS', () {
    test('окно не в фокусе → show для сообщения в другом чате', () async {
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
      // Старое правило баннера не изменилось: чат открыт → баннер есть.
      expect(c.read(notificationProvider), isNotNull);
    });

    test(
      'окно не в фокусе, сообщение из открытого чата → только системное',
      () async {
        _useMacOS();
        final calls = _mockNotificationsChannel();
        final c = _container(activeChat: 'chatA', windowFocused: false);
        final notifier = c.read(notificationProvider.notifier);

        notifier.onDecryptedMessage(chatId: 'chatA', from: 'bob', text: 'тут');
        await _settle();

        expect(_showCalls(calls), hasLength(1));
        expect(c.read(notificationProvider), isNull);
      },
    );

    test(
      'окно не в фокусе, список чатов → есть системное, нет баннера',
      () async {
        _useMacOS();
        final calls = _mockNotificationsChannel();
        final c = _container(activeChat: null, windowFocused: false);
        final notifier = c.read(notificationProvider.notifier);

        notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'x');
        await _settle();

        expect(_showCalls(calls), hasLength(1));
        expect(c.read(notificationProvider), isNull);
      },
    );

    test('для группы заголовок «название: имя»', () async {
      _useMacOS();
      final calls = _mockNotificationsChannel();
      final c = _container(activeChat: 'chatA', windowFocused: false);
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(
        chatId: 'grp:team',
        from: 'bob',
        text: 'всем привет',
      );
      await _settle();

      final args = _showCalls(calls).single.arguments as Map;
      expect(args['title'], 'team: bob');
      expect(args['body'], 'всем привет');
      expect(args['chatId'], 'grp:team');
    });

    test('окно в фокусе → системное уведомление не показывается', () async {
      _useMacOS();
      final calls = _mockNotificationsChannel();
      final c = _container(activeChat: 'chatA');
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');
      await _settle();

      expect(_showCalls(calls), isEmpty);
      // In-app баннер работает как раньше.
      expect(c.read(notificationProvider), isNotNull);
    });

    test('своё сообщение → ни баннера, ни системного уведомления', () async {
      _useMacOS();
      final calls = _mockNotificationsChannel();
      final c = _container(activeChat: 'chatA', me: 'me', windowFocused: false);
      final notifier = c.read(notificationProvider.notifier);

      notifier.onDecryptedMessage(chatId: 'chatB', from: 'me', text: 'моё');
      await _settle();

      expect(_showCalls(calls), isEmpty);
      expect(c.read(notificationProvider), isNull);
    });
  });

  group('системные уведомления Android (фон)', () {
    /// Ждёт завершения асинхронного показа (чтение кэша аватарки — файловые
    /// операции, одного микротаска мало).
    Future<void> settleLong() async {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    test('фон → show с заголовком «Тихий», без avatarPath (фоллбек)', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();
      final c = _container(appForeground: false);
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
      // In-app баннер в фоне не нужен.
      expect(c.read(notificationProvider), isNull);
    });

    test('фон, аватарка в кэше → avatarPath в аргументах show', () async {
      _useAndroid();
      final calls = _mockNotificationsChannel();

      // Мок path_provider: каталог поддержки приложения — временный.
      final tmp = Directory.systemTemp.createTempSync('tiho_avatars');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final avatars = Directory(p.join(tmp.path, 'avatars'))
        ..createSync(recursive: true);
      final file = File(p.join(avatars.path, 'v1.jpg'))
        ..writeAsBytesSync(const [1, 2, 3]);
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(pathChannel, (call) async {
        if (call.method == 'getApplicationSupportDirectory') return tmp.path;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(pathChannel, null));

      final c = _container(
        appForeground: false,
        profiles: const {
          'bob': Profile(
            clientId: 'bob',
            displayName: 'Bobbi',
            avatarVersion: 'v1',
            lastKnownAvatarVersion: 'v1',
          ),
        },
      );
      // Stream.value асинхронен — подписываемся и ждём, чтобы профиль
      // отправителя был доступен к моменту уведомления.
      c.listen(profilesProvider, (_, __) {});
      await settleLong();

      final notifier = c.read(notificationProvider.notifier);
      notifier.onDecryptedMessage(chatId: 'chatB', from: 'bob', text: 'привет');
      await settleLong();

      final show = _showCalls(calls);
      expect(show, hasLength(1));
      final args = show.single.arguments as Map;
      expect(args['title'], 'Тихий');
      expect(args['body'], 'Bobbi: привет');
      expect(args['chatId'], 'chatB');
      expect(args['avatarPath'], file.path);
    });
  });
}
