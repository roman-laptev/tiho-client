import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/call_provider.dart';
import '../providers/last_call_provider.dart';
import '../providers/presence_provider.dart';
import 'avatar_metrics.dart';
import 'group_avatar.dart';
import 'typing_text.dart';
import 'user_avatar.dart';

// Палитра шапки — те же цвета, что у переписки (см. chat_screen.dart):
// в тёмной теме AppBar сливается с фоном ленты.
const _darkBg = Color(0xFF181818);
const _darkPreview = Color(0xFF8A8A8E);

/// Ширина зоны кнопки «Назад»: 40 dp вместо стандартных 56 dp.
///
/// Кнопка «Назад» — иконка 24 dp по центру 40-dp бокса (8…32), а заголовок
/// начинается сразу за боксом (`titleSpacing: 0`) → дистанция «Назад» →
/// аватарка = 8 dp, как и «аватарка → имя» ([_avatarGap]).
const double kChatAppBarLeadingWidth = 40;

/// Зазор между аватаркой и именем в шапке.
const double _avatarGap = 8;

/// Пункты меню «три точки» в шапке чата.
enum _ChatMenuAction { videoCall, audioCall, security, editGroup, clear }

/// Диаметр аватарки в шапке чата: чуть больше текстовой ячейки
/// «имя 24 + статус 14» (как в Телеграме) — 1.2 от её высоты.
double chatHeaderAvatarDiameter(BuildContext context) =>
    avatarDiameterFor(context, const [24, 14]) * 1.2;

/// Высота шапки чата: под аватарку в шапке, минимум — стандартные 56 dp.
///
/// Считается снаружи (а не в `preferredSize`), потому что для расчёта нужен
/// масштаб шрифта из `context`, а `preferredSize` его не получает.
double chatAppBarHeight(BuildContext context) =>
    math.max(56.0, chatHeaderAvatarDiameter(context) + 12);

/// Шапка экрана чата: «Назад», аватарка, имя со статусом, быстрая кнопка
/// звонка (только 1:1) и меню «три точки».
///
/// Раньше справа был ряд из четырёх иконок (аудио, видео, E2E, очистка) —
/// на узких экранах под имя не оставалось места. Теперь действия в меню, а
/// снаружи — только быстрая кнопка последнего типа звонка:
/// - 1:1, меню: «Видеозвонок», «Звонок», «Безопасность», «Очистка чата»;
/// - группа, меню: «Редактировать группу», «Очистка чата» (звонков и
///   отпечатка ключа собеседника — E2E — в группах нет);
/// - «Очистка чата» отделена разделителем и выделена цветом ошибки.
class ChatAppBar extends ConsumerWidget implements PreferredSizeWidget {
  const ChatAppBar({
    super.key,
    required this.chatId,
    required this.title,
    required this.isGroup,
    required this.opponentId,
    required this.online,
    required this.lastSeen,
    required this.typingText,
    required this.groupSubtitle,
    required this.groupOnline,
    required this.toolbarHeight,
    required this.onMembersTap,
    required this.onGroupEdit,
    required this.onClearChat,
    this.onHeaderAvatarTap,
    this.onSecurity,
  });

  /// id чата: по нему [GroupAvatar] находит аватарку группы.
  final String chatId;

  /// Имя в шапке: display_name собеседника или название группы.
  final String title;

  final bool isGroup;

  /// Собеседник для 1:1 (null — группа): от него зависят звонки и
  /// «Безопасность».
  final String? opponentId;

  final bool online;
  final int lastSeen;

  /// Подпись «печатает…» (пусто — показываем статус).
  final String typingText;

  /// Подпись группы «N участников» (null — не показывать).
  final String? groupSubtitle;

  final bool groupOnline;

  /// Высота панели (см. [chatAppBarHeight]).
  final double toolbarHeight;

  /// Тап по подписи группы («N участников» или «печатает…») — список
  /// участников.
  final VoidCallback onMembersTap;

  /// Пункт меню «Редактировать группу» (название и аватарка).
  final VoidCallback onGroupEdit;

  /// Пункт меню «Очистка чата» (подтверждение — на стороне экрана).
  final VoidCallback onClearChat;

  /// Тап по аватарке в шапке (собеседника 1:1 или группы) — открыть её на
  /// полный экран; null — аватарки нет (тап ничего не делает). Смена аватарки
  /// группы осталась в меню «Редактировать группу».
  final VoidCallback? onHeaderAvatarTap;

  /// Пункт меню «Безопасность» (отпечаток ключа собеседника, TOFU);
  /// null — не показываем.
  final VoidCallback? onSecurity;

  @override
  Size get preferredSize => Size.fromHeight(toolbarHeight);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    // Кнопка «Назад» появляется, только если маршрут можно закрыть; без неё
    // заголовок не должен липнуть к левому краю экрана.
    final hasBack = ModalRoute.of(context)?.impliesAppBarDismissal ?? false;
    final callActive = ref.watch(callProvider).isActive;
    final kind = ref.watch(lastCallKindProvider);
    final headerAvatar = chatHeaderAvatarDiameter(context);

    return AppBar(
      backgroundColor: isDark ? _darkBg : null,
      toolbarHeight: toolbarHeight,
      // Дистанция «Назад» → аватарка ≈ «аватарка → имя»: стандартные
      // 56 + 16 dp сжимаем до 40 + 0 dp (иконка 24 dp по центру бокса 40).
      leadingWidth: kChatAppBarLeadingWidth,
      titleSpacing: hasBack ? 0 : _avatarGap,
      title: Padding(
        // Воздух до кнопок справа: длинное имя не липнет к иконкам.
        padding: const EdgeInsets.only(right: _avatarGap),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Аватарка в шапке чата: у 1:1 — собеседника, у группы — группы.
            // Тап открывает её на полный экран (смена аватарки группы — в
            // меню «Редактировать группу»).
            if (opponentId != null)
              GestureDetector(
                key: const Key('chat-header-avatar'),
                onTap: onHeaderAvatarTap,
                child: UserAvatar(
                  clientId: opponentId!,
                  radius: headerAvatar / 2,
                ),
              )
            else if (isGroup)
              GestureDetector(
                key: const Key('chat-header-avatar'),
                onTap: onHeaderAvatarTap,
                child: GroupAvatar(chatId: chatId, radius: headerAvatar / 2),
              ),
            const SizedBox(width: _avatarGap),
            // Имя (жирным) и под ним статус: «в сети» / «был(а) X назад».
            // Длинное имя обрезаем: справа в шапке ещё кнопки, они должны
            // оставаться видимыми при любой длине имени.
            Flexible(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.bold,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (opponentId != null)
                    _userStatus(isDark)
                  else if (typingText.isNotEmpty || groupSubtitle != null)
                    _groupStatus(isDark),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        // Быстрая кнопка звонка (только 1:1): повторяет последний тип звонка
        // (видео/аудио), по умолчанию — видеозвонок. Пока звонок уже идёт —
        // кнопка неактивна (второй звонок не нужен).
        if (opponentId != null)
          IconButton(
            key: const Key('chat-quick-call'),
            icon: Icon(kind.isVideo ? Icons.videocam : Icons.call),
            tooltip: kind.label,
            onPressed: callActive ? null : () => _startCall(ref, kind),
          ),
        // Меню «три точки» вместо ряда иконок: на узких экранах остаётся
        // место под имя.
        PopupMenuButton<_ChatMenuAction>(
          key: const Key('chat-menu'),
          tooltip: 'Меню',
          icon: const Icon(Icons.more_vert),
          onSelected: (action) => _onMenuSelected(ref, action),
          itemBuilder: (ctx) => _menuItems(ctx, callActive: callActive),
        ),
      ],
    );
  }

  /// Статус 1:1: «печатает…» (зелёным), иначе «в сети» / «был(а) X назад».
  Widget _userStatus(bool isDark) {
    if (typingText.isNotEmpty) {
      return TypingText(
        text: typingText,
        style: const TextStyle(fontSize: 14, color: Colors.green),
      );
    }
    return Text(
      presenceStatusText(online: online, lastSeen: lastSeen),
      style: TextStyle(
        fontSize: 14,
        color: online ? Colors.green : (isDark ? _darkPreview : Colors.black54),
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }

  /// Статус группы: «печатает…» или «N участников». Тап открывает список
  /// участников в обоих случаях: индикатор набора показывается вместо числа
  /// участников, и тап по нему тоже должен открывать список.
  Widget _groupStatus(bool isDark) {
    return GestureDetector(
      onTap: onMembersTap,
      child: typingText.isNotEmpty
          ? TypingText(
              text: typingText,
              style: const TextStyle(fontSize: 14, color: Colors.green),
            )
          : Text(
              groupSubtitle ?? '',
              style: TextStyle(
                fontSize: 14,
                color: groupOnline
                    ? Colors.green
                    : (isDark ? _darkPreview : Colors.black54),
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
    );
  }

  /// Запускает звонок 1:1 выбранного типа (если есть собеседник).
  void _startCall(WidgetRef ref, CallKind kind) {
    final peerId = opponentId;
    if (peerId == null) return;
    ref.read(callProvider.notifier).startCall(peerId, video: kind.isVideo);
  }

  /// Действие выбранного пункта меню.
  void _onMenuSelected(WidgetRef ref, _ChatMenuAction action) {
    switch (action) {
      case _ChatMenuAction.videoCall:
        _startCall(ref, CallKind.video);
      case _ChatMenuAction.audioCall:
        _startCall(ref, CallKind.audio);
      case _ChatMenuAction.security:
        onSecurity?.call();
      case _ChatMenuAction.editGroup:
        onGroupEdit();
      case _ChatMenuAction.clear:
        onClearChat();
    }
  }

  /// Пункты меню: иконка + подпись. «Очистка чата» отделена разделителем
  /// и выделена предупреждающим цветом (действие необратимое).
  List<PopupMenuEntry<_ChatMenuAction>> _menuItems(
    BuildContext context, {
    required bool callActive,
  }) {
    final error = Theme.of(context).colorScheme.error;
    return <PopupMenuEntry<_ChatMenuAction>>[
      if (opponentId != null) ...[
        PopupMenuItem<_ChatMenuAction>(
          value: _ChatMenuAction.videoCall,
          // Второй звонок поверх активного не нужен.
          enabled: !callActive,
          child: _menuRow(Icons.videocam_outlined, 'Видеозвонок'),
        ),
        PopupMenuItem<_ChatMenuAction>(
          value: _ChatMenuAction.audioCall,
          enabled: !callActive,
          child: _menuRow(Icons.call_outlined, 'Звонок'),
        ),
        PopupMenuItem<_ChatMenuAction>(
          value: _ChatMenuAction.security,
          child: _menuRow(Icons.verified_user_outlined, 'Безопасность'),
        ),
      ],
      // Группа: редактирование (название и аватарка). Звонков и отпечатка
      // ключа собеседника (E2E) в группах нет.
      if (isGroup)
        PopupMenuItem<_ChatMenuAction>(
          value: _ChatMenuAction.editGroup,
          child: _menuRow(Icons.edit_outlined, 'Редактировать группу'),
        ),
      const PopupMenuDivider(),
      PopupMenuItem<_ChatMenuAction>(
        key: const Key('chat-menu-clear'),
        value: _ChatMenuAction.clear,
        child: _menuRow(Icons.delete_outline, 'Очистка чата', color: error),
      ),
    ];
  }

  /// Строка пункта меню: иконка + подпись (как в меню сообщения).
  ///
  /// Подпись в [Flexible] с многоточием: при крупном шрифте из Настроек
  /// длинный пункт («Редактировать группу») не должен переполнять меню.
  Widget _menuRow(IconData icon, String label, {Color? color}) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: color),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            label,
            style: TextStyle(fontSize: 20, color: color),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}
