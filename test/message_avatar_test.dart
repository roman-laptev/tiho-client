import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/widgets/chat_app_bar.dart';
import 'package:messenger_client/widgets/message_avatar.dart';
import 'package:messenger_client/widgets/user_avatar.dart';

/// Тесты аватарки отправителя в ленте группового чата (как в Telegram):
/// - показываем только в группе, только у чужого сообщения и только у
///   последнего в серии одного автора;
/// - диаметр — как у аватарки в шапке чата (та же метрика, тот же масштаб
///   шрифта из Настроек);
/// - аватарка прижата к низу пузыря и отделена зазором [kFeedAvatarGap];
/// - без аватарки строка — просто пузырь (короткое сообщение не растягивается).

/// Собирает `MessageAvatarRow` в `MediaQuery` с заданным масштабом шрифта.
/// Ожидаемый диаметр (`chatHeaderAvatarDiameter`) вычисляется там же, в
/// дереве, — ровно так его берёт `chat_screen.dart`.
Future<void> _pumpRow(
  WidgetTester tester, {
  required double textScale,
  bool withAvatar = true,
  bool reserveSlot = false,
  Size bubbleSize = const Size(120, 40),
  VoidCallback? onTap,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (ctx) {
              final diameter = chatHeaderAvatarDiameter(ctx);
              return Center(
                child: MessageAvatarRow(
                  avatar: withAvatar
                      ? UserAvatar(
                          key: const Key('msg-avatar'),
                          clientId: 'bob',
                          radius: diameter / 2,
                        )
                      : null,
                  // Слот аватарки: у сообщений серии без аватарки он пустой,
                  // но той же ширины (аватарка + зазор), как в ленте группы.
                  placeholderWidth: reserveSlot ? diameter + kFeedAvatarGap : 0,
                  onTap: onTap,
                  child: SizedBox(
                    key: const Key('bubble'),
                    width: bubbleSize.width,
                    height: bubbleSize.height,
                  ),
                ),
              );
            },
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('showSenderAvatarInFeed', () {
    test('группа, чужое, последнее в серии → показываем', () {
      final show = showSenderAvatarInFeed(
        isGroup: true,
        isMine: false,
        from: 'bob',
        nextFrom: null,
      );
      expect(show, isTrue);
    });

    test('группа, чужое, следующее — от другого автора → показываем', () {
      final show = showSenderAvatarInFeed(
        isGroup: true,
        isMine: false,
        from: 'bob',
        nextFrom: 'carol',
      );
      expect(show, isTrue);
    });

    test('группа, чужое, следующее — от того же автора → не показываем', () {
      final show = showSenderAvatarInFeed(
        isGroup: true,
        isMine: false,
        from: 'bob',
        nextFrom: 'bob',
      );
      expect(show, isFalse);
    });

    test('своё сообщение → аватарки нет', () {
      final show = showSenderAvatarInFeed(
        isGroup: true,
        isMine: true,
        from: 'me',
        nextFrom: null,
      );
      expect(show, isFalse);
    });

    test('личный чат (1:1) → аватарки нет', () {
      final show = showSenderAvatarInFeed(
        isGroup: false,
        isMine: false,
        from: 'bob',
        nextFrom: null,
      );
      expect(show, isFalse);
    });

    test('служебное сообщение без автора → аватарки нет', () {
      final show = showSenderAvatarInFeed(
        isGroup: true,
        isMine: false,
        from: '',
        nextFrom: null,
      );
      expect(show, isFalse);
    });
  });

  group('MessageAvatarRow', () {
    testWidgets('аватарка — диаметра шапки, прижата к низу пузыря', (
      tester,
    ) async {
      // Оба масштаба шрифта: десктопный «Мелкий» (1.0) и Android (0.65).
      for (final scale in [1.0, 0.65]) {
        await _pumpRow(tester, textScale: scale);

        final avatar = tester.getRect(find.byKey(const Key('msg-avatar')));
        final bubble = tester.getRect(find.byKey(const Key('bubble')));

        // Диаметр совпадает с аватаркой в шапке чата при том же масштабе.
        final ctx = tester.element(find.byKey(const Key('bubble')));
        final header = chatHeaderAvatarDiameter(ctx);
        expect(avatar.width, moreOrLessEquals(header, epsilon: 0.01));
        expect(avatar.height, moreOrLessEquals(header, epsilon: 0.01));

        // Прижата к низу: нижние края аватарки и пузыря совпадают.
        expect(avatar.bottom, moreOrLessEquals(bubble.bottom, epsilon: 0.01));

        // Зазор «аватарка → пузырь» — как в шапке (8 dp).
        expect(
          bubble.left - avatar.right,
          moreOrLessEquals(kFeedAvatarGap, epsilon: 0.01),
        );
      }
    });

    testWidgets('без аватарки строка — только пузырь (не растягивается)', (
      tester,
    ) async {
      await _pumpRow(tester, textScale: 1.0, withAvatar: false);

      expect(find.byType(UserAvatar), findsNothing);
      final bubble = tester.getRect(find.byKey(const Key('bubble')));
      // Ширина — по содержимому, а не на весь экран (Flexible, а не Expanded).
      expect(bubble.width, moreOrLessEquals(120, epsilon: 0.01));
      // Аватарки нет — строка начинается сразу с пузыря.
      final row = tester.getRect(find.byType(MessageAvatarRow));
      expect(row.left, moreOrLessEquals(bubble.left, epsilon: 0.01));
    });

    testWidgets(
      'пузырь с аватаркой и пузырь серии без неё — на одной вертикали',
      (tester) async {
        // Последнее сообщение серии — с аватаркой.
        await _pumpRow(
          tester,
          textScale: 1.0,
          withAvatar: true,
          reserveSlot: true,
        );
        final withAvatar = tester.getRect(find.byKey(const Key('bubble')));

        // Предыдущее сообщение той же серии — слот пустой, но той же ширины.
        await _pumpRow(
          tester,
          textScale: 1.0,
          withAvatar: false,
          reserveSlot: true,
        );
        final withoutAvatar = tester.getRect(find.byKey(const Key('bubble')));

        // Пузырь с аватаркой не съезжает вправо: левые края совпадают.
        expect(
          withAvatar.left,
          moreOrLessEquals(withoutAvatar.left, epsilon: 0.01),
        );
        expect(
          withAvatar.width,
          moreOrLessEquals(withoutAvatar.width, epsilon: 0.01),
        );
      },
    );

    testWidgets('тап по аватарке — просмотр, тап по пузырю — нет', (
      tester,
    ) async {
      var taps = 0;
      await _pumpRow(tester, textScale: 1.0, onTap: () => taps++);

      await tester.tap(find.byKey(const Key('msg-avatar')));
      await tester.pump();
      expect(taps, 1);

      // Пузырь не часть аватарки: его тап обработчик просмотра не дёргает.
      await tester.tap(find.byKey(const Key('bubble')));
      await tester.pump();
      expect(taps, 1);
    });

    testWidgets('аватарка без onTap (заглушка-буква) не кликабельна', (
      tester,
    ) async {
      await _pumpRow(tester, textScale: 1.0);

      await tester.tap(find.byKey(const Key('msg-avatar')));
      await tester.pump();

      expect(tester.takeException(), isNull);
    });
  });
}
