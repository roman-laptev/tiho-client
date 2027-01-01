import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/data/database.dart';
import 'package:messenger_client/providers/app_version_provider.dart';
import 'package:messenger_client/providers/auth_provider.dart';
import 'package:messenger_client/providers/presence_provider.dart';
import 'package:messenger_client/providers/profiles_provider.dart';
import 'package:messenger_client/providers/typing_provider.dart';
import 'package:messenger_client/providers/unread_provider.dart';
import 'package:messenger_client/screens/chat_list_screen.dart';
import 'package:messenger_client/widgets/chats_app_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Версия клиента, которую отдаёт подменённый `appVersionProvider`.
const _version = 'ver. 1.5.2 (10) release';

/// Фейковый auth: помнит подтверждённые выходы (без сети и хранилища).
class _FakeAuth extends AuthNotifier {
  _FakeAuth(this.events);

  final List<String> events;

  @override
  Future<AuthState> build() async => const AuthAuthenticated(clientId: 'alice');

  @override
  Future<void> logout() async => events.add('logout');
}

/// Фейк статусов присутствия: без WebSocket.
class _FakePresence extends PresenceNotifier {
  @override
  Map<String, PresenceInfo> build() => const {};
}

/// Фейк счётчиков непрочитанных: без WebSocket и без БД.
class _FakeUnread extends UnreadNotifier {
  @override
  Map<String, int> build() => const {};
}

/// Фейк индикатора «печатает…»: без WebSocket и периодического таймера.
class _FakeTyping extends TypingNotifier {
  @override
  TypingState build() => const {};
}

/// Открывает шапку списка чатов в изоляции (без экрана и навигации).
/// Возвращает журнал колбэков: `profile`, `settings`, `logout`.
Future<List<String>> _pumpBar(WidgetTester tester) async {
  final events = <String>[];
  await tester.pumpWidget(
    ProviderScope(
      overrides: [appVersionProvider.overrideWith((ref) async => _version)],
      child: MaterialApp(
        home: Scaffold(
          appBar: ChatsAppBar(
            title: 'Алиса (alice):',
            server: '192.168.1.10:8080',
            onProfile: () => events.add('profile'),
            onSettings: () => events.add('settings'),
            onLogout: () => events.add('logout'),
          ),
          body: const SizedBox.shrink(),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return events;
}

/// Открывает меню «три точки».
Future<void> _openMenu(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('chats-menu')));
  await tester.pumpAndSettle();
}

/// Открывает экран списка чатов с пустым списком (БД не нужна: провайдеры
/// подменены фейками). Возвращает журнал событий авторизации.
Future<List<String>> _pumpScreen(WidgetTester tester) async {
  final events = <String>[];
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        appVersionProvider.overrideWith((ref) async => _version),
        authProvider.overrideWith(() => _FakeAuth(events)),
        presenceProvider.overrideWith(_FakePresence.new),
        unreadProvider.overrideWith(_FakeUnread.new),
        typingProvider.overrideWith(_FakeTyping.new),
        chatsProvider.overrideWith((ref) => Stream.value(const <Chat>[])),
        lastMessagesProvider.overrideWith(
          (ref) => Stream.value(const <String, Message>{}),
        ),
        profilesProvider.overrideWith(
          (ref) => Stream.value(const <String, Profile>{}),
        ),
      ],
      child: const MaterialApp(home: ChatListScreen()),
    ),
  );
  await tester.pumpAndSettle();
  return events;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('шапка списка чатов', () {
    testWidgets('вместо иконок профиля и выхода — меню «три точки»', (
      tester,
    ) async {
      await _pumpBar(tester);

      expect(find.byKey(const Key('chats-menu')), findsOneWidget);
      expect(find.byIcon(Icons.more_vert), findsOneWidget);
      // Иконки, которые раньше стояли в шапке, ушли в меню.
      expect(find.byIcon(Icons.edit), findsNothing);
      expect(find.byIcon(Icons.logout), findsNothing);
    });

    testWidgets('меню: «Профиль», «Настройки», «Выход», версия — последней', (
      tester,
    ) async {
      await _pumpBar(tester);
      await _openMenu(tester);

      expect(find.text('Профиль'), findsOneWidget);
      expect(find.text('Настройки'), findsOneWidget);
      expect(find.text('Выход'), findsOneWidget);
      expect(find.text(_version), findsOneWidget);

      // Порядок сверху вниз: Профиль → Настройки → Выход → версия.
      double top(String label) => tester.getRect(find.text(label)).top;
      expect(top('Профиль'), lessThan(top('Настройки')));
      expect(top('Настройки'), lessThan(top('Выход')));
      expect(top('Выход'), lessThan(top(_version)));
    });

    testWidgets('строка версии: неактивная, мелкая, серая, без иконки', (
      tester,
    ) async {
      await _pumpBar(tester);
      await _openMenu(tester);

      final item = tester.widget<PopupMenuItem<dynamic>>(
        find.byKey(const Key('chats-menu-version')),
      );
      // Неактивный пункт: тап по версии ничего не делает.
      expect(item.enabled, isFalse);

      final text = tester.widget<Text>(find.text(_version));
      expect(text.style?.fontSize, 12);
      // Серая подпись (в светлой теме — black54, как превью в списке чатов).
      expect(text.style?.color, Colors.black54);

      // Иконки у подписи версии нет.
      expect(
        find.descendant(
          of: find.byKey(const Key('chats-menu-version')),
          matching: find.byType(Icon),
        ),
        findsNothing,
      );
    });

    testWidgets('«Выход» — цветом ошибки и под разделителем', (tester) async {
      await _pumpBar(tester);
      await _openMenu(tester);

      final logout = find.byKey(const Key('chats-menu-logout'));
      final error = Theme.of(tester.element(logout)).colorScheme.error;
      expect(tester.widget<Text>(find.text('Выход')).style?.color, error);

      // Разделитель один: между «Настройками» и «Выходом».
      final divider = find.byType(PopupMenuDivider);
      expect(divider, findsOneWidget);
      expect(
        tester.getRect(find.text('Настройки')).bottom,
        lessThanOrEqualTo(tester.getRect(divider).top),
      );
      expect(
        tester.getRect(divider).bottom,
        lessThanOrEqualTo(tester.getRect(logout).top),
      );
    });

    testWidgets('между «Выходом» и версией — отступ, а не разделитель', (
      tester,
    ) async {
      await _pumpBar(tester);
      await _openMenu(tester);

      final logoutRect = tester.getRect(
        find.byKey(const Key('chats-menu-logout')),
      );
      final versionRect = tester.getRect(find.text(_version));
      // Воздух перед подписью: она не должна липнуть к красному пункту.
      expect(versionRect.top - logoutRect.bottom, greaterThanOrEqualTo(8));
      // Второго разделителя под «Выходом» нет (он только один, выше).
      expect(find.byType(PopupMenuDivider), findsOneWidget);
    });

    testWidgets('тапы по «Профилю» и «Настройкам» дёргают свои колбэки', (
      tester,
    ) async {
      final events = await _pumpBar(tester);

      await _openMenu(tester);
      await tester.tap(find.text('Профиль'));
      await tester.pumpAndSettle();
      expect(events, ['profile']);

      await _openMenu(tester);
      await tester.tap(find.text('Настройки'));
      await tester.pumpAndSettle();
      expect(events, ['profile', 'settings']);
    });

    testWidgets('«Выход» в изолированной шапке дёргает колбэк выхода', (
      tester,
    ) async {
      final events = await _pumpBar(tester);

      await _openMenu(tester);
      await tester.tap(find.text('Выход'));
      await tester.pumpAndSettle();
      expect(events, ['logout']);
    });
  });

  group('экран списка чатов', () {
    testWidgets('внизу списка нет «Настройки» и версии клиента', (
      tester,
    ) async {
      await _pumpScreen(tester);

      // Заголовок шапки не менялся: имя с фоллбеком на client_id.
      expect(find.text('alice:'), findsOneWidget);
      expect(find.byKey(const Key('chats-menu')), findsOneWidget);
      // Строка «Настройки» с версией из низа списка убрана целиком —
      // вместе с разделителем и иконкой-шестерёнкой.
      expect(find.text('Настройки'), findsNothing);
      expect(find.text(_version), findsNothing);
      expect(find.byType(Divider), findsNothing);
      expect(find.byIcon(Icons.settings), findsNothing);
    });

    testWidgets('«Выход»: диалог подтверждения, «Отмена» — без логаута', (
      tester,
    ) async {
      final events = await _pumpScreen(tester);

      await _openMenu(tester);
      await tester.tap(find.text('Выход'));
      await tester.pumpAndSettle();
      expect(find.text('Выйти из аккаунта?'), findsOneWidget);
      // До подтверждения из аккаунта не выходим.
      expect(events, isEmpty);

      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(find.text('Выйти из аккаунта?'), findsNothing);
      expect(events, isEmpty);
    });

    testWidgets('«Выход» → «Выйти»: только после подтверждения — логаут', (
      tester,
    ) async {
      final events = await _pumpScreen(tester);

      await _openMenu(tester);
      await tester.tap(find.text('Выход'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Выйти'));
      await tester.pumpAndSettle();
      expect(events, ['logout']);
    });
  });
}
