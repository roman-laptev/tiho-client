import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../providers/notifications_provider.dart';
import 'avatar_metrics.dart';
import 'group_avatar.dart';
import 'user_avatar.dart';

/// Всплывающий баннер о новом сообщении в другом чате.
///
/// Показывается только внутри чата (см. `NotificationNotifier`).
/// Тап по баннеру открывает чат, из которого пришло сообщение.
class InAppBanner extends StatelessWidget {
  const InAppBanner({super.key, required this.data, required this.onTap});

  final BannerData data;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF2F2F2F) : Colors.white;
    final fg = isDark ? const Color(0xFFF5F5F5) : const Color(0xFF1F2328);

    // Аватарка баннера масштабируется только вверх: минимум 36 px (как
    // раньше), на десктопе «Средний/Крупный» — 40/45 px.
    final avatarDiameter = math.max(
      36.0,
      avatarDiameterFor(context, const [15, 14]),
    );

    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
        child: Material(
          color: bg,
          elevation: 6,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                children: [
                  // Группа — аватарка группы, личный чат — аватарка отправителя.
                  // Виджеты сами берут версию из БД (с fallback на lastKnown)
                  // и рисуют заглушку, если картинки нет.
                  data.groupName != null
                      ? GroupAvatar(
                          chatId: data.chatId,
                          radius: avatarDiameter / 2,
                        )
                      : UserAvatar(
                          clientId: data.from,
                          radius: avatarDiameter / 2,
                        ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          // Для группы — «название: имя», для личного — имя.
                          // Имя — display_name отправителя (фоллбек client_id).
                          data.groupName != null
                              ? '${data.groupName}: ${data.fromName ?? data.from}'
                              : (data.fromName ?? data.from),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: fg,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          data.text,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: fg.withValues(alpha: 0.75),
                            fontSize: 14,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
