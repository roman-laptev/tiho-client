import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _kFontScaleKey = 'font_scale';

enum FontScale { small, medium, large }

/// Телефон (Android/iOS): экран в 2.5–3 раза уже десктопного окна, и те же
/// логические пиксели выглядят крупнее. Для таких платформ шкала сдвинута
/// вниз, чтобы даже «Крупный» не был избыточным. Публичный, потому что
/// платформа нужна и в `widgets/avatar_metrics.dart` (база роста аватарок).
bool get isMobilePlatform =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

extension FontScaleX on FontScale {
  /// Коэффициент масштаба текста.
  ///
  /// Десктоп: 1.00 / 1.15 / 1.30 — «Средний» (1.15) совпадает с привычным
  /// размером Telegram Desktop.
  /// Телефон: 0.65 / 0.75 / 0.85 — прежний «Мелкий» (0.85) стал «Крупным».
  double get factor {
    if (isMobilePlatform) {
      switch (this) {
        case FontScale.small:
          return 0.65;
        case FontScale.medium:
          return 0.75;
        case FontScale.large:
          return 0.85;
      }
    }
    switch (this) {
      case FontScale.small:
        return 1.00;
      case FontScale.medium:
        return 1.15;
      case FontScale.large:
        return 1.30;
    }
  }

  String get label {
    switch (this) {
      case FontScale.small:
        return 'Мелкий';
      case FontScale.medium:
        return 'Средний';
      case FontScale.large:
        return 'Крупный';
    }
  }
}

class FontScaleNotifier extends Notifier<FontScale> {
  @override
  FontScale build() {
    _load();
    return FontScale.medium;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final name = prefs.getString(_kFontScaleKey);
      if (name != null) {
        state = FontScale.values.firstWhere(
          (e) => e.name == name,
          orElse: () => FontScale.medium,
        );
      }
    } catch (_) {}
  }

  Future<void> set(FontScale scale) async {
    state = scale;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kFontScaleKey, scale.name);
    } catch (_) {}
  }
}

final fontScaleProvider = NotifierProvider<FontScaleNotifier, FontScale>(
  FontScaleNotifier.new,
);
