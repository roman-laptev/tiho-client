import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _kPhotoQualityKey = 'photo_quality';
const String _kStripExifKey = 'strip_exif';

/// Качество отправляемых фото (Настройки → «Качество отправляемых фото»).
///
/// - [none] — оригинал без изменений (пиксели не трогаем);
/// - [sd] — 1280 px по длинной стороне, JPEG q78, не больше 400 КБ;
/// - [hd] — 3072 px по длинной стороне, JPEG q88, не больше 3 МБ.
///
/// Сжатие выполняется на клиенте ДО шифрования и загрузки: экономим трафик,
/// место на сервере и на устройстве получателя.
enum PhotoQuality { none, sd, hd }

extension PhotoQualityX on PhotoQuality {
  /// Подпись в настройках.
  String get label {
    switch (this) {
      case PhotoQuality.none:
        return 'Без сжатия';
      case PhotoQuality.sd:
        return 'SD';
      case PhotoQuality.hd:
        return 'HD';
    }
  }

  /// Ограничение по длинной стороне в пикселях (0 — не уменьшаем).
  int get longSide {
    switch (this) {
      case PhotoQuality.none:
        return 0;
      case PhotoQuality.sd:
        return 1280;
      case PhotoQuality.hd:
        return 3072;
    }
  }

  /// Стартовое качество JPEG (0 — перекодирования нет).
  int get jpegQuality {
    switch (this) {
      case PhotoQuality.none:
        return 0;
      case PhotoQuality.sd:
        return 78;
      case PhotoQuality.hd:
        return 88;
    }
  }

  /// Жёсткий лимит веса файла в байтах (0 — без лимита).
  int get maxBytes {
    switch (this) {
      case PhotoQuality.none:
        return 0;
      case PhotoQuality.sd:
        return 400 * 1024;
      case PhotoQuality.hd:
        return 3 * 1024 * 1024;
    }
  }

  /// Пояснение под выбором режима: что реально произойдёт с фото.
  String get description {
    switch (this) {
      case PhotoQuality.none:
        return 'Оригинал без изменений: файл может весить десятки мегабайт.';
      case PhotoQuality.sd:
        return 'До 1280 px по длинной стороне, ≈100–300 КБ.';
      case PhotoQuality.hd:
        return 'До 3072 px по длинной стороне, ≈1–3 МБ.';
    }
  }
}

/// Выбранный режим сжатия фото. По умолчанию — SD (самый лёгкий режим:
/// экономим трафик и место, пока пользователь не выбрал другое).
class PhotoQualityNotifier extends Notifier<PhotoQuality> {
  @override
  PhotoQuality build() {
    // Асинхронная загрузка из prefs — обновит state после.
    _load();
    return PhotoQuality.sd;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final name = prefs.getString(_kPhotoQualityKey);
      if (name != null) {
        state = PhotoQuality.values.firstWhere(
          (e) => e.name == name,
          orElse: () => PhotoQuality.sd,
        );
      }
    } catch (_) {}
  }

  Future<void> set(PhotoQuality quality) async {
    state = quality;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kPhotoQualityKey, quality.name);
    } catch (_) {}
  }
}

final photoQualityProvider =
    NotifierProvider<PhotoQualityNotifier, PhotoQuality>(
      PhotoQualityNotifier.new,
    );

/// Снимать ли EXIF (геометку, дату, модель камеры) перед отправкой.
///
/// По умолчанию включено. При сжатии SD/HD метаданные удаляются всегда
/// (перекодирование их не переносит); рубильник влияет на режим «Без сжатия»
/// и на фото, которые уже укладываются в лимиты и не перекодируются.
class StripExifNotifier extends Notifier<bool> {
  @override
  bool build() {
    // Асинхронная загрузка из prefs — обновит state после.
    _load();
    return true;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      state = prefs.getBool(_kStripExifKey) ?? true;
    } catch (_) {}
  }

  Future<void> set(bool enabled) async {
    state = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kStripExifKey, enabled);
    } catch (_) {}
  }
}

final stripExifProvider = NotifierProvider<StripExifNotifier, bool>(
  StripExifNotifier.new,
);
