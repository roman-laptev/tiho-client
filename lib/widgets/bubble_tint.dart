import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import '../theme/bubble_colors.dart';

/// Динамический оттенок своего пузыря по мере прокрутки (перемотки) ленты.
///
/// Слушает позиции элементов `ScrollablePositionedList` и пересчитывает оттенок
/// пузыря по его положению в видимой области: у нижнего края ленты (свежая
/// часть переписки) пузырь свежий, у верхнего края — «выцветает»
/// (см. [ownBubbleDepth]). Поэтому одно и то же сообщение, прокрученное вниз
/// или вверх, выглядит по-разному.
class BubbleTint extends StatefulWidget {
  const BubbleTint({
    super.key,
    required this.index,
    required this.positions,
    required this.builder,
  });

  /// Индекс сообщения в ленте (совпадает с `ItemPosition.index`).
  final int index;

  /// Текущие позиции элементов ленты (`itemPositionsListener.itemPositions`).
  final ValueListenable<Iterable<ItemPosition>> positions;

  /// Строит содержимое пузыря для глубины [depth]: 0 — свежий (низ ленты),
  /// 1 — выцветший (верх ленты).
  final Widget Function(BuildContext context, double depth) builder;

  @override
  State<BubbleTint> createState() => _BubbleTintState();
}

class _BubbleTintState extends State<BubbleTint> {
  /// Глубина «выцветания»: 0 — свежий (низ ленты), 1 — выцветший (верх).
  double _depth = 0;

  /// Порог пересчёта ≈3 px при высоте ленты 800 px: мельче — не перестраиваем
  /// пузырь, иначе на каждый пиксель прокрутки шла бы лишняя сборка.
  static const double _step = 0.004;

  @override
  void initState() {
    super.initState();
    widget.positions.addListener(_onPositions);
    // Позиции на момент монтирования уже известны — берём оттенок сразу же,
    // иначе первый кадр пузырь провисел бы «свежим».
    final depth = _depthFrom(widget.positions.value);
    if (depth != null) _depth = depth;
  }

  @override
  void didUpdateWidget(covariant BubbleTint oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.positions != widget.positions) {
      oldWidget.positions.removeListener(_onPositions);
      widget.positions.addListener(_onPositions);
    }
  }

  @override
  void dispose() {
    widget.positions.removeListener(_onPositions);
    super.dispose();
  }

  /// Пересчитывает глубину по центру пузыря как доле видимой области ленты.
  void _onPositions() {
    final depth = _depthFrom(widget.positions.value);
    if (depth == null || (depth - _depth).abs() < _step) return;
    setState(() => _depth = depth);
  }

  /// Глубина «выцветания» пузыря по текущим позициям ленты.
  ///
  /// `null` — элемента нет среди позиций (ушёл в кэш/за экран): оттенок не
  /// меняем, пузырь сохраняет последний, пока снова не появится в видимой
  /// области.
  double? _depthFrom(Iterable<ItemPosition> positions) {
    for (final p in positions) {
      if (p.index != widget.index) continue;
      final center = (p.itemLeadingEdge + p.itemTrailingEdge) / 2;
      return ownBubbleDepth(centerFraction: center);
    }
    return null;
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _depth);
}
