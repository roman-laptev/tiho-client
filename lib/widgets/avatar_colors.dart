import 'package:flutter/material.dart';

/// Палитра заглушек аватарок (когда картинки нет).
///
/// Цвет выбирается детерминированно по идентификатору (`client_id` для
/// пользователя, `chat_id` для группы), поэтому у одного и того же
/// собеседника цвет всегда одинаковый на всех экранах и устройствах.
///
/// Палитра подобрана с запасом по контрасту (см. `test/avatar_colors_test.dart`):
/// - белая буква/иконка читается на каждом цвете (≥ 3:1);
/// - цвет не теряется на фоне светлой темы (`#FDF8FF`) и тёмной (`#212121`)
///   (≥ 3:1 к обоим фонам).
/// Поэтому здесь нельзя использовать «светлые» тона (amber 400, cyan 400,
/// blueGrey и т.п.) — они либо не читаются с белой буквой, либо тонут на
/// тёмном фоне. Порядок — по кругу цветов (красный → … → фиолетовый).
const List<Color> kAvatarColors = [
  Color(0xFFE53935), // red 600
  Color(0xFFF4511E), // deep orange 600
  Color(0xFFB26A00), // amber 900 (тёмно-золотой)
  Color(0xFF827717), // lime 900 (оливковый)
  Color(0xFF43A047), // green 600
  Color(0xFF558B2F), // light green 800
  Color(0xFF00897B), // teal 600
  Color(0xFF00838F), // cyan 800
  Color(0xFF1E88E5), // blue 600
  Color(0xFF5C6BC0), // indigo 400
  Color(0xFF7E57C2), // deep purple 400
  Color(0xFFAB47BC), // purple 400
  Color(0xFFD81B60), // pink 600
  Color(0xFF8D6E63), // brown 400
];

/// djb2-хэш строки (32-битный беззнаковый).
///
/// Маска `& 0xFFFFFFFF` обязательна: без неё сдвиг `<< 5` уходит в знак
/// 64-битного int, и результат становится платформозависимым.
int djb2Hash(String input) {
  var hash = 5381;
  for (final codeUnit in input.codeUnits) {
    // Эквивалент: hash * 33 + codeUnit
    hash = ((hash << 5) + hash + codeUnit) & 0xFFFFFFFF;
  }
  return hash;
}

/// Цвет заглушки аватарки для [id] (`client_id` пользователя или `chat_id`
/// группы): `djb2Hash(id) % kAvatarColors.length`.
Color avatarColorFor(String id) {
  final hash = djb2Hash(id);
  return kAvatarColors[hash % kAvatarColors.length];
}
