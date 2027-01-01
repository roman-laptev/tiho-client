import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/theme/bubble_colors.dart';

/// Тесты палитры пузыря сообщений (тёмная тема):
///  * свой пузырь отличается фоном от чужого (тил против серого);
///  * внутри своего пузыря пересчитаны мета, ссылки, галочки, реакции и
///    карточки — иначе они теряют контраст на тиле;
///  * по мере ухода в глубину истории свой пузырь «выцветает» (тил → графит);
///  * на всём диапазоне глубины текст, мета и ссылки держат контраст WCAG AA
///    (4.5:1), иконки и полосы — 3:1;
///  * светлая тема и чужой пузырь в тёмной теме не изменились.

/// Относительная яркость цвета по WCAG 2.1.
double _luminance(Color c) {
  double lin(double v) =>
      v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
}

/// Контраст двух цветов по WCAG 2.1 (от 1 до 21).
double _contrast(Color a, Color b) {
  final la = _luminance(a);
  final lb = _luminance(b);
  final hi = math.max(la, lb);
  final lo = math.min(la, lb);
  return (hi + 0.05) / (lo + 0.05);
}

void main() {
  const ownFreshBg = Color(0xFF1E454B);
  const ownFadedBg = Color(0xFF26333A);
  const otherBg = Color(0xFF2C2C2C);

  group('тёмная тема', () {
    test('свой пузырь отличается от чужого фоном, метой и ссылками', () {
      final own = BubbleColors.resolve(isDark: true, isOwn: true);
      final other = BubbleColors.resolve(isDark: true, isOwn: false);

      expect(own.background, ownFreshBg);
      expect(other.background, otherBg);
      expect(own.background, isNot(other.background));
      expect(own.meta, isNot(other.meta));
      expect(own.link, isNot(other.link));
      expect(own.status, isNot(other.status));
    });

    test('чужой пузырь в тёмной теме не изменился', () {
      final other = BubbleColors.resolve(isDark: true, isOwn: false);

      expect(other.background, const Color(0xFF2C2C2C));
      expect(other.text, const Color(0xFFF5F5F5));
      expect(other.meta, const Color(0xFF8A8A8E));
      expect(other.quote, const Color(0xFF8A8A8E));
      expect(other.quoteStrip, const Color(0xFF8A8A8E));
      expect(other.link, const Color(0xFF3D8E9A));
      expect(other.status, const Color(0xFF3D8E9A));
      expect(other.reactionOwnBg, const Color(0xFF50D4C3));
      expect(other.reactionOtherBg, const Color(0xFF254949));
      expect(other.previewBg, const Color(0xFF202020));
      expect(other.previewTitle, Colors.white);
      expect(other.previewSite, const Color(0xFF3D8E9A));
      expect(other.border, isNull);
    });

    test('свой пузырь: свежий — тил, выцветший — графит', () {
      expect(BubbleColors.resolveOwnDark(0).background, ownFreshBg);
      expect(BubbleColors.resolveOwnDark(1).background, ownFadedBg);

      // Глубина зажимается в [0, 1].
      expect(BubbleColors.resolveOwnDark(-5).background, ownFreshBg);
      expect(BubbleColors.resolveOwnDark(5).background, ownFadedBg);

      // Середина истории — между тилом и графитом.
      final mid = BubbleColors.resolveOwnDark(0.5).background!;
      expect(mid, isNot(ownFreshBg));
      expect(mid, isNot(ownFadedBg));
      expect(
        _luminance(mid),
        inExclusiveRange(
          math.min(_luminance(ownFreshBg), _luminance(ownFadedBg)),
          math.max(_luminance(ownFreshBg), _luminance(ownFadedBg)),
        ),
      );
    });

    test('контраст держится на всей шкале глубины', () {
      for (var i = 0; i <= 20; i++) {
        final depth = i / 20;
        final c = BubbleColors.resolveOwnDark(depth);
        final bg = c.background!;

        expect(
          _contrast(c.text!, bg),
          greaterThanOrEqualTo(4.5),
          reason: 'текст на глубине $depth',
        );
        expect(
          _contrast(c.meta!, bg),
          greaterThanOrEqualTo(4.5),
          reason: 'мета (время/имя) на глубине $depth',
        );
        expect(
          _contrast(c.quote!, bg),
          greaterThanOrEqualTo(4.5),
          reason: 'цитата ответа на глубине $depth',
        );
        expect(
          _contrast(c.link!, bg),
          greaterThanOrEqualTo(4.5),
          reason: 'ссылки на глубине $depth',
        );
        expect(
          _contrast(c.status!, bg),
          greaterThanOrEqualTo(3.0),
          reason: 'галочки статусов на глубине $depth',
        );
        expect(
          _contrast(c.quoteStrip!, bg),
          greaterThanOrEqualTo(3.0),
          reason: 'полоса цитаты на глубине $depth',
        );
        expect(
          _contrast(c.reactionText!, c.reactionOwnBg),
          greaterThanOrEqualTo(4.5),
          reason: 'счётчик своей реакции на глубине $depth',
        );
        expect(
          _contrast(c.reactionText!, c.reactionOtherBg),
          greaterThanOrEqualTo(4.5),
          reason: 'счётчик чужой реакции на глубине $depth',
        );
        expect(
          _contrast(c.previewTitle, c.previewBg),
          greaterThanOrEqualTo(4.5),
          reason: 'заголовок превью ссылки на глубине $depth',
        );
        expect(
          _contrast(c.previewSub, c.previewBg),
          greaterThanOrEqualTo(4.5),
          reason: 'описание превью ссылки на глубине $depth',
        );
        expect(
          _contrast(c.previewSite, c.previewBg),
          greaterThanOrEqualTo(3.0),
          reason: 'имя сайта в превью на глубине $depth',
        );
        expect(
          _contrast(c.errorText, c.errorBg),
          greaterThanOrEqualTo(4.5),
          reason: 'текст блока ошибки на глубине $depth',
        );
        expect(
          _contrast(c.pendingText, c.pendingBg),
          greaterThanOrEqualTo(4.5),
          reason: 'текст блока ожидания ключа на глубине $depth',
        );
      }
    });

    test('реакции и карточки своего пузыря не совпадают с фоном', () {
      final c = BubbleColors.resolveOwnDark(0);
      final bg = c.background!;

      expect(c.reactionOwnBg, isNot(bg));
      expect(c.reactionOtherBg, isNot(bg));
      expect(c.previewBg, isNot(bg));
      expect(c.reactionOwnBg, isNot(c.reactionOtherBg));
      // «Моя» реакция выделена акцентом, «чужая» — нейтральной обводкой.
      expect(c.reactionOwnBorder, c.link);
      expect(c.reactionOtherBorder, isNot(c.reactionOwnBorder));
    });
  });

  group('глубина по положению на экране', () {
    test('низ ленты — свежий (0), верх — выцветший (1), центр — 0.5', () {
      // Центр пузыря у нижнего края видимой области — свежий тил.
      expect(ownBubbleDepth(centerFraction: 1.0), 0.0);
      // Центр у верхнего края — графит.
      expect(ownBubbleDepth(centerFraction: 0.0), 1.0);
      // Середина экрана — середина шкалы.
      expect(ownBubbleDepth(centerFraction: 0.5), 0.5);
      expect(ownBubbleDepth(centerFraction: 0.25), 0.75);
      expect(ownBubbleDepth(centerFraction: 0.75), 0.25);
    });

    test('глубина зажимается в [0, 1]', () {
      // Пузырь частично/полностью за краем экрана.
      expect(ownBubbleDepth(centerFraction: 1.4), 0.0);
      expect(ownBubbleDepth(centerFraction: -0.3), 1.0);
    });

    test('одно и то же сообщение внизу и вверху — разные цвета', () {
      // Внизу ленты (centerFraction 0.9) — ближе к свежему тилу.
      final bottom = BubbleColors.resolveOwnDark(
        ownBubbleDepth(centerFraction: 0.9),
      );
      // Вверху (centerFraction 0.1) — ближе к графиту.
      final top = BubbleColors.resolveOwnDark(
        ownBubbleDepth(centerFraction: 0.1),
      );

      expect(bottom.background, isNot(top.background));
      expect(bottom.meta, isNot(top.meta));
      expect(bottom.link, isNot(top.link));
      // При этом оба варианта читаемы.
      for (final c in [bottom, top]) {
        expect(_contrast(c.text!, c.background!), greaterThanOrEqualTo(4.5));
        expect(_contrast(c.meta!, c.background!), greaterThanOrEqualTo(4.5));
        expect(_contrast(c.link!, c.background!), greaterThanOrEqualTo(4.5));
      }
    });
  });

  group('светлая тема', () {
    test('не изменилась: пузырь без заливки, цвета из темы', () {
      for (final isOwn in [true, false]) {
        final c = BubbleColors.resolve(isDark: false, isOwn: isOwn);

        expect(c.background, isNull, reason: 'заливки нет');
        expect(c.border, Colors.black12);
        expect(c.text, isNull);
        expect(c.meta, isNull);
        expect(c.status, isNull);
        expect(c.quote, Colors.black54);
        expect(c.link, Colors.blue);
        expect(c.previewBg, const Color(0xFFF0F2F5));
        expect(c.previewSite, Colors.blue);
        expect(c.previewTitle, Colors.black87);
      }
    });
  });
}
