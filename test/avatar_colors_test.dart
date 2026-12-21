import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/widgets/avatar_colors.dart';

/// Контраст двух цветов по WCAG 2.1 (relative luminance).
double _contrast(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final hi = math.max(la, lb);
  final lo = math.min(la, lb);
  return (hi + 0.05) / (lo + 0.05);
}

/// Тесты цветов заглушек аватарок: djb2-хэш и выбор цвета из палитры.
void main() {
  group('djb2Hash', () {
    test('фиксированные значения (32-битный беззнаковый)', () {
      expect(djb2Hash('alice'), 253185475);
      expect(djb2Hash('bob'), 193487480);
      expect(djb2Hash('carol'), 255172214);
      expect(djb2Hash(''), 5381);
    });

    test('детерминизм, диапазон 32 бита', () {
      for (final id in [
        'a',
        'user-123',
        '550e8400-e29b-41d4-a716-446655440000',
        'Иван',
      ]) {
        final h = djb2Hash(id);
        expect(h, djb2Hash(id));
        expect(h, greaterThanOrEqualTo(0));
        expect(h, lessThanOrEqualTo(0xFFFFFFFF));
      }
    });
  });

  group('avatarColorFor', () {
    test('индекс = hash % длины палитры; маппинг закреплён', () {
      final n = kAvatarColors.length;
      for (final id in ['alice', 'bob', 'carol']) {
        expect(avatarColorFor(id), kAvatarColors[djb2Hash(id) % n]);
      }
      // При изменении состава/порядка палитры эти ожидания надо обновить
      // осознанно: иначе у всех пользователей «переедут» цвета.
      expect(avatarColorFor('alice'), const Color(0xFFAB47BC)); // purple 400
      expect(avatarColorFor('bob'), const Color(0xFF43A047)); // green 600
      expect(
        avatarColorFor('carol'),
        const Color(0xFF7E57C2),
      ); // deepPurple 400
    });

    test('одинаковый id — одинаковый цвет', () {
      expect(avatarColorFor('alice'), avatarColorFor('alice'));
      expect(avatarColorFor(''), isA<Color>());
    });

    test('в палитре нет дублей, все цвета непрозрачные', () {
      expect(kAvatarColors.toSet().length, kAvatarColors.length);
      for (final c in kAvatarColors) {
        expect(c.a, 1.0);
      }
    });

    test('распределение по 1000 id: каждый цвет ≥ 5%', () {
      final counts = <Color, int>{};
      for (var i = 1; i <= 1000; i++) {
        final c = avatarColorFor('user$i');
        counts[c] = (counts[c] ?? 0) + 1;
      }
      expect(counts.length, kAvatarColors.length);
      for (final n in counts.values) {
        expect(n, greaterThanOrEqualTo(50));
      }
    });
  });

  group('контраст палитры', () {
    // Белая буква/иконка на цвете; сам цвет — на фонах светлой и тёмной тем
    // (surface M3 с seed blue и scaffoldBackgroundColor из main.dart).
    const white = Colors.white;
    const lightBg = Color(0xFFFDF8FF);
    const darkBg = Color(0xFF212121);

    test('белая буква/иконка читается на каждом цвете (≥ 3:1)', () {
      for (final c in kAvatarColors) {
        expect(
          _contrast(c, white),
          greaterThanOrEqualTo(3.0),
          reason: 'цвет $c — низкий контраст с белым текстом',
        );
      }
    });

    test('цвет не тонет на тёмном фоне #212121 (≥ 3:1)', () {
      for (final c in kAvatarColors) {
        expect(
          _contrast(c, darkBg),
          greaterThanOrEqualTo(3.0),
          reason: 'цвет $c — тонет на тёмной теме',
        );
      }
    });

    test('цвет не тонет на светлом фоне #FDF8FF (≥ 3:1)', () {
      for (final c in kAvatarColors) {
        expect(
          _contrast(c, lightBg),
          greaterThanOrEqualTo(3.0),
          reason: 'цвет $c — тонет на светлой теме',
        );
      }
    });
  });
}
