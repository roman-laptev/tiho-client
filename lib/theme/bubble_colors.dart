import 'package:flutter/material.dart';

/// Палитра одного пузыря сообщения (свой/чужой × тёмная/светлая тема).
///
/// Тёмная тема:
///  * чужой пузырь — нейтральный серый (#2C2C2C), как было;
///  * свой пузырь — тёмный тил (#1E454B): тот же тон, что кнопка отправки
///    (#3D8E9A), но уведённый в тень. Внутри своего пузыря пересчитаны ВСЕ
///    цвета (текст, мета, ссылки, галочки статусов, реакции, карточка превью
///    ссылки, блоки ошибок и ожидания ключа): прежний акцент #3D8E9A на тиле
///    даёт всего 2.57:1 и просто не читается;
///  * оттенок своего пузыря зависит от положения на экране: у нижнего края
///    ленты (свежая часть) он свежий — тёмный тил, у верхнего края —
///    «выцветает» в графит (#26333A). Глубина `p` считается по центру пузыря
///    в видимой области ([ownBubbleDepth]) и пересчитывается при прокрутке
///    (перемотке): 0 — у нижнего края, 1 — у верхнего. Градация сделана
///    интерполяцией всей палитры ([resolveOwnDark]), поэтому вместе с фоном
///    выцветают мета, ссылки и реакции — контраст держится на всём пути
///    (минимум 5.77:1).
///
/// Светлая тема осталась прежней: пузырь без заливки, рамка `black12`,
/// цвета берутся из темы M3 (`null` в полях ниже).
@immutable
class BubbleColors {
  const BubbleColors({
    required this.isDark,
    this.background,
    this.border,
    this.text,
    this.meta,
    this.quote,
    this.quoteStrip,
    this.link,
    this.status,
    required this.reactionOwnBg,
    required this.reactionOwnBorder,
    required this.reactionOtherBg,
    required this.reactionOtherBorder,
    required this.reactionText,
    required this.previewBg,
    required this.previewTitle,
    required this.previewSub,
    required this.previewSite,
    required this.errorBg,
    required this.errorBorder,
    required this.errorIcon,
    required this.errorText,
    required this.pendingBg,
    required this.pendingBorder,
    required this.pendingIcon,
    required this.pendingText,
  });

  /// Тёмная тема? Нужна для элементов, цвет которых не переопределяется
  /// (например, кнопка «Запросить ключи» в светлой теме красится из primary).
  final bool isDark;

  /// Фон пузыря. `null` — без заливки (светлая тема: только рамка).
  final Color? background;

  /// Рамка пузыря. `null` — без рамки (тёмная тема).
  final Color? border;

  /// Основной текст сообщения. `null` — цвет текста из темы.
  final Color? text;

  /// Время, имя отправителя, «мусор» (отмена отправки).
  /// `null` — цвет из темы (светлая тема).
  final Color? meta;

  /// Текст цитаты (reply) и «Переслано из».
  final Color? quote;

  /// Полоса слева у цитаты (reply).
  final Color? quoteStrip;

  /// Ссылки в тексте сообщения и имя сайта в превью. `null` — цвет из темы.
  final Color? link;

  /// Галочки статусов исходящего сообщения. `null` — цвет из темы.
  final Color? status;

  // Реакции: «моя» (я поставил) и «чужая».
  final Color reactionOwnBg;
  final Color reactionOwnBorder;
  final Color reactionOtherBg;
  final Color reactionOtherBorder;
  final Color? reactionText;

  // Карточка превью ссылки.
  final Color previewBg;
  final Color previewTitle;
  final Color previewSub;
  final Color previewSite;

  // Блок «не удалось расшифровать» (enc=signal_error).
  final Color errorBg;
  final Color errorBorder;
  final Color errorIcon;
  final Color errorText;

  // Блок «ожидание ключа» (enc=pending_key).
  final Color pendingBg;
  final Color pendingBorder;
  final Color pendingIcon;
  final Color pendingText;

  /// Палитра пузыря для темы и признака «своё сообщение» (без градации по
  /// истории). Для своего пузыря в тёмной теме см. [resolveOwnDark].
  static BubbleColors resolve({required bool isDark, required bool isOwn}) {
    if (!isDark) return _light;
    return isOwn ? _ownFreshDark : _otherDark;
  }

  /// Палитра своего пузыря в тёмной теме с градацией по положению на экране:
  /// [depth] = 0 — у нижнего края ленты (свежий тил),
  /// 1 — у верхнего края (выцветший графит); см. [ownBubbleDepth].
  static BubbleColors resolveOwnDark(double depth) {
    final t = depth.clamp(0.0, 1.0);
    if (t <= 0) return _ownFreshDark;
    if (t >= 1) return _ownFadedDark;
    return lerp(_ownFreshDark, _ownFadedDark, t);
  }

  /// Линейная интерполяция палитр: «выцветание» фона обязано тянуть за собой
  /// мету, ссылки, реакции и карточки — иначе на промежуточных глубинах
  /// контраст проваливается.
  static BubbleColors lerp(BubbleColors a, BubbleColors b, double t) {
    return BubbleColors(
      isDark: t < 0.5 ? a.isDark : b.isDark,
      background: _lerpColor(a.background, b.background, t),
      border: _lerpColor(a.border, b.border, t),
      text: _lerpColor(a.text, b.text, t),
      meta: _lerpColor(a.meta, b.meta, t),
      quote: _lerpColor(a.quote, b.quote, t),
      quoteStrip: _lerpColor(a.quoteStrip, b.quoteStrip, t),
      link: _lerpColor(a.link, b.link, t),
      status: _lerpColor(a.status, b.status, t),
      reactionOwnBg: _lerpColor(a.reactionOwnBg, b.reactionOwnBg, t)!,
      reactionOwnBorder: _lerpColor(
        a.reactionOwnBorder,
        b.reactionOwnBorder,
        t,
      )!,
      reactionOtherBg: _lerpColor(a.reactionOtherBg, b.reactionOtherBg, t)!,
      reactionOtherBorder: _lerpColor(
        a.reactionOtherBorder,
        b.reactionOtherBorder,
        t,
      )!,
      reactionText: _lerpColor(a.reactionText, b.reactionText, t),
      previewBg: _lerpColor(a.previewBg, b.previewBg, t)!,
      previewTitle: _lerpColor(a.previewTitle, b.previewTitle, t)!,
      previewSub: _lerpColor(a.previewSub, b.previewSub, t)!,
      previewSite: _lerpColor(a.previewSite, b.previewSite, t)!,
      errorBg: _lerpColor(a.errorBg, b.errorBg, t)!,
      errorBorder: _lerpColor(a.errorBorder, b.errorBorder, t)!,
      errorIcon: _lerpColor(a.errorIcon, b.errorIcon, t)!,
      errorText: _lerpColor(a.errorText, b.errorText, t)!,
      pendingBg: _lerpColor(a.pendingBg, b.pendingBg, t)!,
      pendingBorder: _lerpColor(a.pendingBorder, b.pendingBorder, t)!,
      pendingIcon: _lerpColor(a.pendingIcon, b.pendingIcon, t)!,
      pendingText: _lerpColor(a.pendingText, b.pendingText, t)!,
    );
  }

  static Color? _lerpColor(Color? a, Color? b, double t) {
    if (a == null) return b;
    if (b == null) return a;
    return Color.lerp(a, b, t);
  }

  // ---------- Тёмная тема: чужой пузырь (как было) ----------

  /// Акцент тёмной темы — как `colorScheme.primary` в main.dart.
  static const _accent = Color(0xFF3D8E9A);

  static final _otherDark = BubbleColors(
    isDark: true,
    background: const Color(0xFF2C2C2C),
    text: const Color(0xFFF5F5F5),
    meta: const Color(0xFF8A8A8E),
    quote: const Color(0xFF8A8A8E),
    quoteStrip: const Color(0xFF8A8A8E),
    link: _accent,
    status: _accent,
    reactionOwnBg: const Color(0xFF50D4C3),
    reactionOwnBorder: Colors.blue,
    reactionOtherBg: const Color(0xFF254949),
    reactionOtherBorder: Colors.grey.withValues(alpha: 0.3),
    reactionText: const Color(0xFFF5F5F5),
    previewBg: const Color(0xFF202020),
    previewTitle: Colors.white,
    previewSub: Colors.white70,
    previewSite: _accent,
    errorBg: Colors.red.withValues(alpha: 0.15),
    errorBorder: Colors.red.withValues(alpha: 0.4),
    errorIcon: Colors.red,
    errorText: const Color(0xFFF5F5F5),
    pendingBg: Colors.amber.withValues(alpha: 0.15),
    pendingBorder: Colors.amber.withValues(alpha: 0.5),
    pendingIcon: Colors.orange,
    pendingText: const Color(0xFFF5F5F5),
  );

  // ---------- Тёмная тема: свой пузырь, свежее сообщение (низ ленты) ----------

  static final _ownFreshDark = BubbleColors(
    isDark: true,
    // Тёмный тил — тот же тон, что кнопка отправки, уведённый в тень.
    background: const Color(0xFF1E454B),
    text: const Color(0xFFF5F5F5),
    // Приглушённый тил-серый: 5.77:1 на фоне пузыря.
    meta: const Color(0xFFA8C6CA),
    quote: const Color(0xFFA8C6CA),
    // Светлый циан: 6.84:1 на фоне пузыря (ссылки и галочки статусов).
    quoteStrip: const Color(0xFF7FE0E8),
    link: const Color(0xFF7FE0E8),
    status: const Color(0xFF7FE0E8),
    reactionOwnBg: const Color(0xFF2E6A72),
    reactionOwnBorder: const Color(0xFF7FE0E8),
    reactionOtherBg: const Color(0xFF173A3F),
    reactionOtherBorder: Colors.white.withValues(alpha: 0.2),
    reactionText: const Color(0xFFF5F5F5),
    // Карточки-подложки (превью ссылки) — темнее пузыря.
    previewBg: const Color(0xFF173A3F),
    previewTitle: const Color(0xFFF5F5F5),
    previewSub: const Color(0xFFA8C6CA),
    previewSite: const Color(0xFF7FE0E8),
    errorBg: const Color(0xFF4A1F22),
    errorBorder: const Color(0x99E5484D),
    errorIcon: const Color(0xFFE5484D),
    errorText: const Color(0xFFFFD9D9),
    pendingBg: const Color(0xFF45360F),
    pendingBorder: const Color(0x99C79A2A),
    pendingIcon: const Color(0xFFC79A2A),
    pendingText: const Color(0xFFFFE9B8),
  );

  // ---------- Тёмная тема: свой пузырь, старое сообщение (верх ленты) ----------

  /// «Выцветание»: тил уходит в графит, акцент — в приглушённый серо-тил.
  /// Контрасты: текст 11.91:1, мета 6.10:1, акцент 5.81:1.
  static final _ownFadedDark = BubbleColors(
    isDark: true,
    background: const Color(0xFF26333A),
    text: const Color(0xFFF5F5F5),
    meta: const Color(0xFFA6B4BA),
    quote: const Color(0xFFA6B4BA),
    quoteStrip: const Color(0xFF8FB4B8),
    link: const Color(0xFF8FB4B8),
    status: const Color(0xFF8FB4B8),
    reactionOwnBg: const Color(0xFF33454A),
    reactionOwnBorder: const Color(0xFF8FB4B8),
    reactionOtherBg: const Color(0xFF1D282D),
    reactionOtherBorder: Colors.white.withValues(alpha: 0.2),
    reactionText: const Color(0xFFF5F5F5),
    previewBg: const Color(0xFF1D282D),
    previewTitle: const Color(0xFFF5F5F5),
    previewSub: const Color(0xFFA6B4BA),
    previewSite: const Color(0xFF8FB4B8),
    // Ошибка и ожидание ключа — семантические цвета, от глубины истории
    // не зависят (одинаковые в обеих палитрах → интерполяция их не меняет).
    errorBg: const Color(0xFF4A1F22),
    errorBorder: const Color(0x99E5484D),
    errorIcon: const Color(0xFFE5484D),
    errorText: const Color(0xFFFFD9D9),
    pendingBg: const Color(0xFF45360F),
    pendingBorder: const Color(0x99C79A2A),
    pendingIcon: const Color(0xFFC79A2A),
    pendingText: const Color(0xFFFFE9B8),
  );

  // ---------- Светлая тема (как было) ----------

  static final _light = BubbleColors(
    isDark: false,
    border: Colors.black12,
    quote: Colors.black54,
    quoteStrip: Colors.black54,
    link: Colors.blue,
    reactionOwnBg: Colors.blue.withValues(alpha: 0.2),
    reactionOwnBorder: Colors.blue,
    reactionOtherBg: Colors.black12,
    reactionOtherBorder: Colors.grey.withValues(alpha: 0.3),
    reactionText: null,
    previewBg: const Color(0xFFF0F2F5),
    previewTitle: Colors.black87,
    previewSub: Colors.black54,
    previewSite: Colors.blue,
    errorBg: Colors.red.withValues(alpha: 0.08),
    errorBorder: Colors.red.withValues(alpha: 0.4),
    errorIcon: Colors.red,
    errorText: Colors.black87,
    pendingBg: Colors.amber.withValues(alpha: 0.12),
    pendingBorder: Colors.amber.withValues(alpha: 0.5),
    pendingIcon: Colors.orange,
    pendingText: Colors.black87,
  );
}

/// Глубина «выцветания» своего пузыря по его положению в видимой части ленты.
///
/// [centerFraction] — положение центра пузыря как доля высоты видимой области
/// ленты: 0 — верхний край, 1 — нижний. У нижнего края (свежая часть
/// переписки) пузырь свежий — 0, у верхнего края — выцветший — 1, в центре —
/// 0.5. Значение зажимается в [0, 1]: пузыри, частично ушедшие за край
/// экрана, не выходят из диапазона.
///
/// Пересчитывается на каждой прокрутке (перемотке) ленты — поэтому одно и то
/// же сообщение внизу и вверху экрана выглядит по-разному.
double ownBubbleDepth({required double centerFraction}) =>
    (1 - centerFraction).clamp(0.0, 1.0);
