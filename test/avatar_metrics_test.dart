import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/widgets/avatar_metrics.dart';

/// Тесты метрик аватарок: диаметр = высота текстовой ячейки.
void main() {
  group('avatarDiameterForLines', () {
    test('список чатов, Android «Мелкий» (0.65) ≈ 37 px', () {
      final d = avatarDiameterForLines(const TextScaler.linear(0.65), const [
        28,
        20,
      ]);
      expect(d, closeTo(37.44, 0.01));
    });

    test('список чатов, десктоп «Мелкий» (1.0) ≈ 58 px', () {
      final d = avatarDiameterForLines(const TextScaler.linear(1.0), const [
        28,
        20,
      ]);
      expect(d, closeTo(57.6, 0.01));
    });

    test('список чатов, десктоп «Крупный» (1.3) ≈ 75 px', () {
      final d = avatarDiameterForLines(const TextScaler.linear(1.3), const [
        28,
        20,
      ]);
      expect(d, closeTo(74.88, 0.01));
    });

    test('одна строка и пустой список', () {
      expect(
        avatarDiameterForLines(TextScaler.noScaling, const [20]),
        closeTo(24, 0.01),
      );
      expect(avatarDiameterForLines(TextScaler.noScaling, const []), 0);
    });
  });

  group('fontGrowthFor', () {
    test('Android: база — «Мелкий» (1.0)', () {
      expect(fontGrowthFor(0.65, mobile: true), closeTo(1.0, 0.0001));
    });

    test('Android «Крупный» (0.85) ≈ 1.31', () {
      expect(fontGrowthFor(0.85, mobile: true), closeTo(1.3077, 0.0001));
    });

    test('десктоп: «Мелкий» уже 1.45', () {
      expect(fontGrowthFor(1.0, mobile: false), closeTo(1.45, 0.0001));
    });
  });
}
