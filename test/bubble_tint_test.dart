import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/widgets/bubble_tint.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

/// Тесты динамического оттенка пузыря при прокрутке (перемотке) ленты:
/// оттенок считается по положению пузыря в видимой области — внизу ленты
/// пузырь свежий, у верхнего края выцветает; при прокрутке цвет плавно
/// перетекает, одно и то же сообщение внизу и вверху выглядит по-разному.
void main() {
  ItemPosition pos(int index, double leading, double trailing) => ItemPosition(
    index: index,
    itemLeadingEdge: leading,
    itemTrailingEdge: trailing,
  );

  /// Монтирует [BubbleTint] и возвращает список глубин, с которыми его
  /// перестраивали (последний элемент — текущий оттенок).
  Future<List<double>> mount(
    WidgetTester tester,
    ValueNotifier<Iterable<ItemPosition>> positions, {
    int index = 0,
  }) async {
    final depths = <double>[];
    await tester.pumpWidget(
      MaterialApp(
        home: BubbleTint(
          index: index,
          positions: positions,
          builder: (context, depth) {
            depths.add(depth);
            return Text('depth=$depth');
          },
        ),
      ),
    );
    return depths;
  }

  testWidgets('пузырь внизу ленты — свежий, при прокрутке вверх выцветает', (
    tester,
  ) async {
    final positions = ValueNotifier<Iterable<ItemPosition>>([
      // Пузырь целиком у нижнего края видимой области (центр = 1.0).
      pos(0, 0.9, 1.1),
    ]);
    final depths = await mount(tester, positions);
    expect(depths.last, 0.0, reason: 'внизу ленты — свежий');

    // То же сообщение перемотали к верхнему краю (центр = 0.0).
    positions.value = [pos(0, -0.1, 0.1)];
    await tester.pump();
    expect(depths.last, 1.0, reason: 'вверху ленты — выцветший');

    // Середина экрана — середина шкалы (центр = 0.5).
    positions.value = [pos(0, 0.4, 0.6)];
    await tester.pump();
    expect(depths.last, closeTo(0.5, 1e-9));
  });

  testWidgets('оттенок берётся по своему индексу, а не по чужому', (
    tester,
  ) async {
    final positions = ValueNotifier<Iterable<ItemPosition>>([
      pos(0, 0.0, 0.2), // верх ленты
      pos(1, 0.8, 1.0), // низ ленты
    ]);
    final depths = await mount(tester, positions, index: 1);
    expect(depths.last, closeTo(0.1, 1e-9), reason: 'низ ленты (центр 0.9)');
  });

  testWidgets('нет позиции (пузырь вне экрана) — оттенок не меняется', (
    tester,
  ) async {
    final positions = ValueNotifier<Iterable<ItemPosition>>([pos(0, 0.9, 1.1)]);
    final depths = await mount(tester, positions);
    expect(depths.last, 0.0);

    // Пузырь ушёл в кэш — позиции для него больше нет.
    positions.value = [pos(5, 0.2, 0.4)];
    await tester.pump();
    expect(depths.last, 0.0, reason: 'последний оттенок сохраняется');

    // Вернулся в видимую область (центр 0.1) — оттенок снова считается.
    positions.value = [pos(0, 0.0, 0.2)];
    await tester.pump();
    expect(depths.last, closeTo(0.9, 1e-9));
  });

  testWidgets('мелкий сдвиг (меньше порога) не перестраивает пузырь', (
    tester,
  ) async {
    final positions = ValueNotifier<Iterable<ItemPosition>>([
      pos(0, 0.4, 0.6), // центр 0.5
    ]);
    final depths = await mount(tester, positions);
    final before = depths.length;

    // Сдвиг на 0.001 глубины — меньше порога 0.004.
    positions.value = [pos(0, 0.401, 0.601)];
    await tester.pump();
    expect(depths.length, before, reason: 'лишней сборки нет');

    // Заметный сдвиг — перестройка.
    positions.value = [pos(0, 0.45, 0.65)];
    await tester.pump();
    expect(depths.length, greaterThan(before));
    expect(depths.last, closeTo(0.45, 1e-9));
  });
}
