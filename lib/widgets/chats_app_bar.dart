import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/app_version_provider.dart';

// Палитра списка чатов (см. chat_list_screen.dart): в тёмной теме шапка
// сливается с фоном списка.
const _darkBg = Color(0xFF212121);
const _darkPreview = Color(0xFF8A8A8E);

/// Пункты меню «три точки» в шапке списка чатов.
enum _ChatsMenuAction { profile, settings, logout }

/// Шапка экрана списка чатов: имя с адресом сервера и меню «три точки».
///
/// Раньше справа были две иконки (профиль и выход), а в конце списка —
/// строка «Настройки» с версией клиента под ней. Теперь все глобальные
/// действия собраны в меню:
/// - «Профиль» — редактирование профиля;
/// - «Настройки» — экран настроек;
/// - разделитель и «Выход» — цветом ошибки (действие необратимое);
/// - в самом низу, после отступа, — неактивная серая подпись версии клиента.
///
/// Заголовок (имя и адрес сервера) не менялся.
class ChatsAppBar extends ConsumerWidget implements PreferredSizeWidget {
  const ChatsAppBar({
    super.key,
    required this.title,
    required this.server,
    required this.onProfile,
    required this.onSettings,
    required this.onLogout,
  });

  /// Первая строка шапки: «display_name (client_id):».
  final String title;

  /// Вторая строка шапки: адрес сервера (host:port).
  final String server;

  /// Пункт меню «Профиль».
  final VoidCallback onProfile;

  /// Пункт меню «Настройки».
  final VoidCallback onSettings;

  /// Подтверждённый выход из аккаунта.
  final VoidCallback onLogout;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    // Версия клиента: пока провайдер грузится — пустая строка, высота пункта
    // от этого не прыгает (текст той же высоты).
    final versionLabel = ref.watch(appVersionProvider).value ?? '';
    final error = Theme.of(context).colorScheme.error;
    // Серая подпись версии: в тёмной теме — как превью в списке чатов.
    final muted = isDark ? _darkPreview : Colors.black54;

    return AppBar(
      backgroundColor: isDark ? _darkBg : null,
      // Заголовок: «display_name (client_id):» с фоллбеком на «client_id:».
      // Длинное имя обрезаем многоточием — меню справа должно оставаться
      // видимым при любой длине. Вторая строка — адрес сервера (мелким
      // шрифтом).
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            title,
            style: const TextStyle(fontSize: 28),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          Text(
            server,
            style: TextStyle(fontSize: 14, color: isDark ? _darkPreview : null),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
      actions: [
        PopupMenuButton<_ChatsMenuAction>(
          key: const Key('chats-menu'),
          tooltip: 'Меню',
          icon: const Icon(Icons.more_vert),
          onSelected: _onSelected,
          itemBuilder: (ctx) => _menuItems(
            versionLabel: versionLabel,
            error: error,
            muted: muted,
          ),
        ),
      ],
    );
  }

  /// Действие выбранного пункта меню.
  void _onSelected(_ChatsMenuAction action) {
    switch (action) {
      case _ChatsMenuAction.profile:
        onProfile();
      case _ChatsMenuAction.settings:
        onSettings();
      case _ChatsMenuAction.logout:
        onLogout();
    }
  }

  /// Пункты меню: «Профиль», «Настройки», разделитель, «Выход» (цветом
  /// ошибки) и неактивная подпись версии клиента под отступом.
  List<PopupMenuEntry<_ChatsMenuAction>> _menuItems({
    required String versionLabel,
    required Color error,
    required Color muted,
  }) {
    return <PopupMenuEntry<_ChatsMenuAction>>[
      PopupMenuItem<_ChatsMenuAction>(
        value: _ChatsMenuAction.profile,
        child: _menuRow(Icons.person_outline, 'Профиль'),
      ),
      PopupMenuItem<_ChatsMenuAction>(
        value: _ChatsMenuAction.settings,
        child: _menuRow(Icons.settings_outlined, 'Настройки'),
      ),
      const PopupMenuDivider(),
      PopupMenuItem<_ChatsMenuAction>(
        key: const Key('chats-menu-logout'),
        value: _ChatsMenuAction.logout,
        child: _menuRow(Icons.logout, 'Выход', color: error),
      ),
      // Отступ перед версией: именно воздух, а не разделитель — подпись не
      // должна отделяться линией и попадать в «опасную» зону красного
      // «Выхода». Пункт неактивен: тап ничего не делает.
      const PopupMenuItem<_ChatsMenuAction>(
        enabled: false,
        height: 0,
        padding: EdgeInsets.zero,
        child: SizedBox(height: 12),
      ),
      PopupMenuItem<_ChatsMenuAction>(
        key: const Key('chats-menu-version'),
        enabled: false,
        height: 0,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Место иконки + зазор, как в остальных пунктах: подпись версии
            // выровнена по тексту пунктов меню.
            const SizedBox(width: 32),
            Flexible(
              child: Text(
                versionLabel,
                style: TextStyle(fontSize: 12, color: muted),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    ];
  }

  /// Строка пункта меню: иконка + подпись (как в шапке чата).
  ///
  /// Подпись в [Flexible] с многоточием: при крупном шрифте из Настроек
  /// пункт не должен переполнять меню.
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
