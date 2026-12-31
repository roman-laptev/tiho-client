import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/providers/call_provider.dart';
import 'package:messenger_client/providers/last_call_provider.dart';
import 'package:messenger_client/services/call_service.dart';
import 'package:messenger_client/widgets/chat_app_bar.dart';
import 'package:messenger_client/widgets/typing_text.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Тесты шапки чата: быстрая кнопка звонка (последний тип звонка), меню
/// «три точки» (1:1 и группа), отступ «Назад» → аватарка.
///
/// `callProvider` подменяется фейком (без WebSocket и WebRTC): он записывает
/// запуски звонков и, как настоящий `CallNotifier.startCall`, запоминает тип
/// последнего звонка в `lastCallKindProvider`.
class _FakeCallNotifier extends CallNotifier {
  _FakeCallNotifier(this.snapshot);

  final CallSnapshot snapshot;

  /// Запуски звонков: `peer:video` или `peer:audio`.
  final List<String> started = <String>[];

  @override
  CallSnapshot build() => snapshot;

  @override
  Future<void> startCall(String peerId, {bool video = false}) async {
    started.add('$peerId:${video ? 'video' : 'audio'}');
    ref
        .read(lastCallKindProvider.notifier)
        .set(video ? CallKind.video : CallKind.audio);
  }
}

/// Активный звонок: кнопки звонка в шапке должны быть неактивны.
const _activeCall = CallSnapshot(
  state: CallState.connected,
  callId: 'c-1',
  peerId: 'bob',
);

/// События шапки: какие колбэки она дёрнула (`members`, `edit`, `clear`, ...).
class _HeaderLog {
  final List<String> events = <String>[];
}

/// Открывает экран с шапкой вторым маршрутом: тогда у `AppBar` есть настоящий
/// `BackButton` и можно измерить отступ до аватарки.
Future<_HeaderLog> _pumpHeader(
  WidgetTester tester, {
  _FakeCallNotifier? call,
  String title = 'Алиса',
  String? opponentId = 'bob',
  bool isGroup = false,
  double width = 360,
  String typingText = '',
}) async {
  tester.view.physicalSize = Size(width, 720);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final log = _HeaderLog();
  final notifier = call ?? _FakeCallNotifier(CallSnapshot.idle);
  final bar = ChatAppBar(
    chatId: isGroup ? 'grp:team' : 'dm:bob',
    title: title,
    isGroup: isGroup,
    opponentId: opponentId,
    online: true,
    lastSeen: 0,
    typingText: typingText,
    groupSubtitle: isGroup ? '3 участника' : null,
    groupOnline: false,
    toolbarHeight: 56,
    onMembersTap: () => log.events.add('members'),
    onGroupEdit: () => log.events.add('edit'),
    onClearChat: () => log.events.add('clear'),
    onHeaderAvatarTap: () => log.events.add('avatar'),
    onSecurity: opponentId == null ? null : () => log.events.add('security'),
  );

  await tester.pumpWidget(
    ProviderScope(
      overrides: [callProvider.overrideWith(() => notifier)],
      child: MaterialApp(
        home: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => Navigator.of(ctx).push(
                  MaterialPageRoute<void>(
                    builder: (_) =>
                        Scaffold(appBar: bar, body: const SizedBox.shrink()),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  if (typingText.isEmpty) {
    await tester.pumpAndSettle();
  } else {
    // Индикатор набора анимируется по кругу (Timer.periodic) — pumpAndSettle
    // не дождётся «тишины»; продвигаем время вручную на длительность перехода.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }
  return log;
}

/// Открывает меню «три точки».
Future<void> _openMenu(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('chat-menu')));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('шапка 1-на-1', () {
    testWidgets('быстрая кнопка слева от меню: по умолчанию видеозвонок', (
      tester,
    ) async {
      final call = _FakeCallNotifier(CallSnapshot.idle);
      await _pumpHeader(tester, call: call);

      final quick = find.byKey(const Key('chat-quick-call'));
      expect(quick, findsOneWidget);
      expect(
        find.descendant(of: quick, matching: find.byIcon(Icons.videocam)),
        findsOneWidget,
      );
      // Быстрая кнопка левее меню «три точки».
      expect(
        tester.getRect(quick).right,
        lessThanOrEqualTo(
          tester.getRect(find.byKey(const Key('chat-menu'))).left,
        ),
      );

      // По умолчанию быстрая кнопка звонит видео.
      await tester.tap(quick);
      await tester.pumpAndSettle();
      expect(call.started, ['bob:video']);
    });

    testWidgets('меню содержит 4 пункта (иконка + текст), без групп и звонков '
        'лишнего', (tester) async {
      await _pumpHeader(tester);
      await _openMenu(tester);

      expect(find.text('Видеозвонок'), findsOneWidget);
      expect(find.text('Звонок'), findsOneWidget);
      expect(find.text('Безопасность'), findsOneWidget);
      expect(find.text('Очистка чата'), findsOneWidget);
      expect(find.text('Редактировать группу'), findsNothing);

      // У каждого пункта — своя иконка.
      expect(find.byIcon(Icons.videocam_outlined), findsOneWidget);
      expect(find.byIcon(Icons.call_outlined), findsOneWidget);
      expect(find.byIcon(Icons.verified_user_outlined), findsOneWidget);
      expect(find.byIcon(Icons.delete_outline), findsOneWidget);
    });

    testWidgets('после аудиозвонка быстрая кнопка — аудио и звонит аудио', (
      tester,
    ) async {
      final call = _FakeCallNotifier(CallSnapshot.idle);
      await _pumpHeader(tester, call: call);

      await _openMenu(tester);
      await tester.tap(find.text('Звонок'));
      await tester.pumpAndSettle();
      expect(call.started, ['bob:audio']);

      // Тип звонка запомнился: быстрая кнопка стала «Звонок».
      final quick = find.byKey(const Key('chat-quick-call'));
      expect(
        find.descendant(of: quick, matching: find.byIcon(Icons.call)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: quick, matching: find.byIcon(Icons.videocam)),
        findsNothing,
      );

      // Повторный тап по быстрой кнопке — снова аудиозвонок.
      await tester.tap(quick);
      await tester.pumpAndSettle();
      expect(call.started, ['bob:audio', 'bob:audio']);
    });

    testWidgets('«Очистка чата» — последняя, за разделителем, красная; '
        '«Безопасность» открывает отпечаток', (tester) async {
      final log = await _pumpHeader(tester);
      await _openMenu(tester);

      // Разделитель стоит между «Безопасностью» и «Очисткой чата».
      final divider = tester.getRect(find.byType(PopupMenuDivider));
      final security = tester.getRect(find.text('Безопасность'));
      final clear = tester.getRect(find.byKey(const Key('chat-menu-clear')));
      expect(divider.top, greaterThanOrEqualTo(security.bottom));
      expect(divider.bottom, lessThanOrEqualTo(clear.top + 1));

      // «Очистка чата» выделена цветом ошибки (предупреждение).
      final error = Theme.of(
        tester.element(find.byKey(const Key('chat-menu-clear'))),
      ).colorScheme.error;
      expect(
        tester.widget<Text>(find.text('Очистка чата')).style?.color,
        error,
      );

      await tester.tap(find.text('Безопасность'));
      await tester.pumpAndSettle();
      expect(log.events, ['security']);

      // Очистка вызывает свой колбэк (диалог подтверждения — на экране чата).
      await _openMenu(tester);
      await tester.tap(find.byKey(const Key('chat-menu-clear')));
      await tester.pumpAndSettle();
      expect(log.events, ['security', 'clear']);
    });

    testWidgets(
      'при активном звонке быстрая кнопка и пункты звонка неактивны',
      (tester) async {
        final call = _FakeCallNotifier(_activeCall);
        await _pumpHeader(tester, call: call);

        final quick = tester.widget<IconButton>(
          find.byKey(const Key('chat-quick-call')),
        );
        expect(quick.onPressed, isNull);

        await _openMenu(tester);
        // «Звонок» выключен — тап ничего не запускает.
        await tester.tap(find.text('Звонок'));
        await tester.pumpAndSettle();
        expect(call.started, isEmpty);
        // «Безопасность» при этом остаётся доступной.
        await tester.tap(find.text('Безопасность'));
        await tester.pumpAndSettle();
      },
    );
  });

  group('шапка группы', () {
    testWidgets('нет быстрой кнопки, в меню — редактирование и очистка', (
      tester,
    ) async {
      final log = await _pumpHeader(
        tester,
        title: 'Команда',
        opponentId: null,
        isGroup: true,
      );

      // Звонков в группах нет — быстрой кнопки тоже нет.
      expect(find.byKey(const Key('chat-quick-call')), findsNothing);

      await _openMenu(tester);
      expect(find.text('Редактировать группу'), findsOneWidget);
      expect(find.text('Очистка чата'), findsOneWidget);
      expect(find.text('Видеозвонок'), findsNothing);
      expect(find.text('Звонок'), findsNothing);
      expect(find.text('Безопасность'), findsNothing);

      await tester.tap(find.text('Редактировать группу'));
      await tester.pumpAndSettle();
      expect(log.events, ['edit']);
    });

    testWidgets('тап по аватарке группы — просмотр (не смена аватарки)', (
      tester,
    ) async {
      final log = await _pumpHeader(
        tester,
        title: 'Команда',
        opponentId: null,
        isGroup: true,
      );

      await tester.tap(find.byKey(const Key('chat-header-avatar')));
      await tester.pumpAndSettle();
      // Колбэк просмотра; смена аватарки группы осталась в меню.
      expect(log.events, ['avatar']);
    });

    testWidgets('тап по «N участников» открывает список участников', (
      tester,
    ) async {
      final log = await _pumpHeader(
        tester,
        title: 'Команда',
        opponentId: null,
        isGroup: true,
      );

      await tester.tap(find.text('3 участника'));
      await tester.pumpAndSettle();
      expect(log.events, ['members']);
    });

    testWidgets('пока печатают — тап по «печатает…» тоже открывает список '
        'участников', (tester) async {
      final log = await _pumpHeader(
        tester,
        title: 'Команда',
        opponentId: null,
        isGroup: true,
        // Индикатор набора показывается вместо числа участников.
        typingText: 'Боб печатает…',
      );

      expect(find.text('3 участника'), findsNothing);
      expect(find.byType(TypingText), findsOneWidget);

      await tester.tap(find.byType(TypingText));
      await tester.pump();
      expect(log.events, ['members']);
    });
  });

  group('отступы шапки', () {
    testWidgets('«Назад» → аватарка = аватарка → имя (8 dp)', (tester) async {
      await _pumpHeader(tester);

      final back = tester.getRect(find.byIcon(Icons.arrow_back));
      final avatar = tester.getRect(
        find.byKey(const Key('chat-header-avatar')),
      );
      final name = tester.getRect(find.text('Алиса'));

      final backGap = avatar.left - back.right;
      final nameGap = name.left - avatar.right;
      // Дистанция «Назад» → аватарка сокращена до дистанции «аватарка → имя»
      // (стандартные 56 dp зоны «Назад» + 16 dp отступа больше не нужны).
      expect(nameGap, moreOrLessEquals(8, epsilon: 0.5));
      expect(backGap, moreOrLessEquals(nameGap, epsilon: 0.5));
      expect(backGap, lessThan(12));
    });

    testWidgets('на узком экране (320 dp) имя помещается, кнопки видны', (
      tester,
    ) async {
      await _pumpHeader(
        tester,
        width: 320,
        title: 'Очень длинное имя собеседника',
      );

      // Ничего не переполнилось.
      expect(tester.takeException(), isNull);

      // Имя занимает заметную часть шапки (а не сжато до пары букв).
      final name = tester.getRect(find.text('Очень длинное имя собеседника'));
      expect(name.width, greaterThan(80));

      // Быстрая кнопка и меню на месте.
      expect(find.byKey(const Key('chat-quick-call')), findsOneWidget);
      expect(find.byKey(const Key('chat-menu')), findsOneWidget);
    });
  });

  group('последний тип звонка (prefs)', () {
    test('по умолчанию — видео; set() пишет в prefs', () async {
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer();
      addTearDown(container.dispose);

      expect(container.read(lastCallKindProvider), CallKind.video);

      await container.read(lastCallKindProvider.notifier).set(CallKind.audio);
      expect(container.read(lastCallKindProvider), CallKind.audio);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('last_call_kind'), 'audio');
    });

    test('значение из prefs подхватывается при загрузке', () async {
      SharedPreferences.setMockInitialValues({'last_call_kind': 'audio'});
      final container = ProviderContainer();
      addTearDown(container.dispose);

      // Первое чтение запускает build() → _load() (асинхронный).
      container.listen(lastCallKindProvider, (_, __) {});
      await container.pump();
      await Future<void>.delayed(Duration.zero);

      expect(container.read(lastCallKindProvider), CallKind.audio);
    });
  });
}
