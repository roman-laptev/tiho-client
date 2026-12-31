/// Аватарка отправителя в ленте группового чата (как в Telegram).
///
/// Правила показа (см. [showSenderAvatarInFeed]):
/// - только в группе и только у чужих сообщений (у своих аватарки нет);
/// - только у **последнего** сообщения серии подряд идущих сообщений одного
///   автора — как в Telegram: пузыри серии стоят на одной вертикали, а
///   аватарка «закрывает» серию снизу;
/// - размер — как у аватарки в шапке чата
///   (`chatHeaderAvatarDiameter` из `chat_app_bar.dart`).
///
/// Тап по аватарке открывает её на полный экран (см. [MessageAvatarRow.onTap]):
/// обработчик передаёт лента, здесь только кликабельная обёртка.
library;

import 'package:flutter/material.dart';

/// Зазор «аватарка → пузырь» (как `_avatarGap` в шапке чата).
const double kFeedAvatarGap = 8;

/// Показывать ли аватарку отправителя слева от сообщения [from] в ленте.
///
/// [nextFrom] — отправитель следующего (нижнего) сообщения ленты или null,
/// если сообщение последнее. Аватарка ставится у последнего сообщения
/// серии: следующее сообщение — уже от другого автора (или его нет).
bool showSenderAvatarInFeed({
  required bool isGroup,
  required bool isMine,
  required String from,
  required String? nextFrom,
}) {
  if (!isGroup || isMine) return false;
  // Служебные сообщения без автора — без аватарки (не рисуем «?»-заглушку).
  if (from.isEmpty) return false;
  return nextFrom != from;
}

/// Строка сообщения в ленте: слева — слот аватарки отправителя, прижатый к
/// низу (`CrossAxisAlignment.end`), справа — пузырь сообщения.
///
/// [avatar] == null — аватарки нет (своё сообщение, 1:1 или сообщение не
/// последнее в серии). Тогда место под слот резервируется пустым
/// [placeholderWidth], чтобы пузыри одной серии стояли на одной вертикали с
/// пузырём, у которого аватарка есть.
class MessageAvatarRow extends StatelessWidget {
  const MessageAvatarRow({
    super.key,
    required this.avatar,
    this.placeholderWidth = 0,
    this.onTap,
    required this.child,
  });

  /// Готовая аватарка (`UserAvatar`) или null.
  final Widget? avatar;

  /// Ширина пустого слота под аватарку, когда её нет ([avatar] == null):
  /// аватарка + зазор (`kFeedAvatarGap`). 0 — слота нет (свои, 1:1).
  final double placeholderWidth;

  /// Тап по аватарке (открыть на полный экран); null — аватарка не кликабельна
  /// (например, у отправителя нет аватарки и показана заглушка-буква).
  final VoidCallback? onTap;

  /// Пузырь сообщения.
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Row(
      // Ширина строки — по пузырю: короткое сообщение не растягивается.
      mainAxisSize: MainAxisSize.min,
      // Аватарка прижата к низу пузыря (как в Telegram).
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (avatar != null)
          Padding(
            padding: const EdgeInsets.only(right: kFeedAvatarGap),
            // Тап по аватарке ловится здесь и не мешает долгому нажатию на
            // сообщении: внешний GestureDetector (меню) получает long-press.
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: avatar,
            ),
          )
        else if (placeholderWidth > 0)
          // Пустое место под аватарку: пузырь остаётся на той же вертикали,
          // что и пузырь с аватаркой (отступ под слот живёт только здесь).
          SizedBox(width: placeholderWidth),
        Flexible(child: child),
      ],
    );
  }
}
