import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/database.dart';
import '../providers/app_version_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/data_providers.dart';
import '../providers/notifications_provider.dart';
import '../providers/presence_provider.dart';
import '../providers/profiles_provider.dart';
import '../providers/server_config_provider.dart';
import '../providers/typing_provider.dart';
import '../providers/unread_provider.dart';
import '../services/server_config.dart';
import '../services/video_thumb.dart';
import '../widgets/avatar_metrics.dart';
import '../widgets/group_avatar.dart';
import '../widgets/typing_text.dart';
import '../widgets/user_avatar.dart';
import 'chat_screen.dart';
import 'profile_screen.dart';
import 'settings_screen.dart';

final chatsProvider = StreamProvider<List<Chat>>((ref) {
  final db = ref.watch(databaseProvider);
  if (db == null) return const Stream.empty();
  return db.watchChats();
});

final lastMessagesProvider = StreamProvider<Map<String, Message>>((ref) {
  final db = ref.watch(databaseProvider);
  if (db == null) return const Stream.empty();
  return db.watchLastMessages();
});

final readHwmProvider = StreamProvider.family<List<ReadHwmData>, String>((
  ref,
  chatId,
) {
  final db = ref.watch(databaseProvider);
  if (db == null) return const Stream.empty();
  return db.watchReadHwm(chatId);
});

// Тёмная палитра «как в Telegram Night»: фон списка #212121.
const _darkBg = Color(0xFF212121);
const _darkName = Color(0xFFF5F5F5);
const _darkPreview = Color(0xFF8A8A8E);
const _darkTyping = Color(0xFF40E6C5);

class ChatListScreen extends ConsumerStatefulWidget {
  const ChatListScreen({super.key});

  @override
  ConsumerState<ChatListScreen> createState() => _ChatListScreenState();
}

class _ChatListScreenState extends ConsumerState<ChatListScreen>
    with RouteAware {
  ModalRoute<void>? _route;
  bool _routeSubscribed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Подписываемся на наблюдатель роутов: при возврате из чата нужно
    // пересчитать счётчики непрочитанных по БД.
    final route = ModalRoute.of(context);
    if (route is ModalRoute<void> && route != _route) {
      if (_routeSubscribed) routeObserver.unsubscribe(this);
      _route = route;
      routeObserver.subscribe(this, route);
      _routeSubscribed = true;
    }
  }

  @override
  void didPopNext() {
    // Вернулись из чата — пересчитываем счётчики одним SQL.
    Future.microtask(() {
      if (!mounted) return;
      ref.read(unreadProvider.notifier).recount();
    });
  }

  @override
  void dispose() {
    if (_routeSubscribed) {
      routeObserver.unsubscribe(this);
      _routeSubscribed = false;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final chats = ref.watch(chatsProvider);
    final lastMessages = ref.watch(lastMessagesProvider).value ?? const {};
    final presence = ref.watch(presenceProvider);
    final unreadCounts = ref.watch(unreadProvider);
    final profiles = ref.watch(profilesProvider).value ?? const {};
    final myId = switch (ref.watch(authProvider).value) {
      AuthAuthenticated(:final clientId) => clientId,
      _ => '?',
    };
    // Индикатор набора (PROTOCOL.md §4.12): watch — чтобы строки чатов
    // обновлялись и на новом кадре, и когда TTL погасит индикатор.
    ref.watch(typingProvider);

    final nameStyle = TextStyle(
      color: isDark ? _darkName : null,
      fontWeight: FontWeight.w500,
      fontSize: 28,
    );
    final previewStyle = TextStyle(
      color: isDark ? _darkPreview : null,
      fontSize: 20,
    );

    // Подпись в шапке: к какому серверу мы подключены (адрес меняется
    // пользователем, поэтому его всегда видно).
    final server =
        (ref.watch(serverConfigProvider).value ?? ServerConfig.fallback)
            .authority;

    return Scaffold(
      backgroundColor: isDark ? _darkBg : null,
      appBar: AppBar(
        // Заголовок: «display_name (client_id):» с фоллбеком на «client_id:».
        // Длинное имя обрезаем многоточием — кнопки профиля и логаута
        // в actions должны оставаться видимыми при любой длине.
        // Вторая строка — адрес сервера (мелким шрифтом).
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _titleText(profiles, myId),
              style: const TextStyle(fontSize: 28),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              server,
              style: TextStyle(
                fontSize: 14,
                color: isDark ? _darkPreview : null,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
        backgroundColor: isDark ? _darkBg : null,
        actions: [
          IconButton(
            icon: const Icon(Icons.edit, size: 28),
            tooltip: 'Профиль',
            onPressed: () {
              Navigator.of(
                context,
              ).push(MaterialPageRoute(builder: (_) => const ProfileScreen()));
            },
          ),
          IconButton(
            icon: const Icon(Icons.logout, size: 28),
            onPressed: () => ref.read(authProvider.notifier).logout(),
          ),
        ],
      ),
      body: chats.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('Ошибка: $e')),
        data: (list) {
          return ListView.builder(
            itemCount: list.length + 1,
            itemBuilder: (context, i) {
              if (i == list.length) {
                // Строка «Настройки» повторяет геометрию строк чатов: слева
                // круглая иконка диаметром с аватарку, справа имя 28 и
                // подпись версии 20 (стиль превью сообщения). ListTile не
                // подходит: он режет leading по высоте (48 px на Linux /
                // 56 px на Android), и шестерёнка не растёт со шрифтом
                // (см. avatar_metrics).
                final settingsDiameter = avatarDiameterFor(context, const [
                  28,
                  20,
                ]);
                // Версия клиента: пока провайдер грузится — пустая строка,
                // высота строки от этого не прыгает (текст той же высоты).
                final versionLabel = ref.watch(appVersionProvider).value ?? '';
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Divider(height: 1),
                    InkWell(
                      onTap: () {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => const SettingsScreen(),
                          ),
                        );
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 8,
                        ),
                        child: Row(
                          children: [
                            _SettingsIcon(
                              diameter: settingsDiameter,
                              isDark: isDark,
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    'Настройки',
                                    style: nameStyle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    versionLabel,
                                    style: previewStyle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              }

              final chat = list[i];
              final group = isGroupChat(chat);
              final opponent = opponentId(chat, myId);
              // Для группы «онлайн» — если в сети хотя бы один участник.
              final online = group
                  ? otherMembers(
                      chat,
                      myId,
                    ).any((m) => presence[m]?.online ?? false)
                  : (presence[opponent]?.online ?? false);
              // Название: «Группа (N)» или display_name собеседника.
              final chatTitle = chatTitleOf(chat, myId, profiles);
              // «печатает…» вместо превью последнего сообщения.
              final typingText = typingLabel(
                ref.read(typingProvider.notifier).typers(chat.chatId),
                profiles,
                isGroup: group,
              );
              // В группе показываем автора последнего сообщения.
              final lastFrom = lastMessages[chat.chatId]?.from;
              final showAuthor = group && lastFrom != null && lastFrom != myId;

              final lastMsg = lastMessages[chat.chatId];
              final hwm =
                  ref.watch(readHwmProvider(chat.chatId)).value ??
                  const <ReadHwmData>[];
              var myUpTo = 0;
              for (final h in hwm) {
                if (h.reader == myId && h.upTo > myUpTo) myUpTo = h.upTo;
              }
              final unread =
                  lastMsg != null &&
                  lastMsg.from != myId &&
                  lastMsg.seq > myUpTo;

              // Своя строка вместо ListTile: ListTile жёстко ограничивает
              // leading по высоте (48 px на Linux / 56 px на Android), а
              // аватарка должна расти вместе с текстом (см. avatar_metrics).
              // Диаметр = высота текстовой ячейки «имя 28 + превью 20».
              final avatarDiameter = avatarDiameterFor(context, const [28, 20]);
              return InkWell(
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => ChatScreen(
                        chatId: chat.chatId,
                        title: chatTitle,
                        // В группе нет одного «оппонента» — шапка покажет
                        // название группы и число участников.
                        opponentId: group ? null : opponent,
                        membersJson: chat.membersJson,
                      ),
                    ),
                  );
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      // Аватарка: у группы — аватарка группы (или иконка),
                      // у личного чата — собеседник.
                      group
                          ? GroupAvatar(
                              chatId: chat.chatId,
                              radius: avatarDiameter / 2,
                            )
                          : UserAvatar(
                              clientId: opponent,
                              radius: avatarDiameter / 2,
                            ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                // Длинное имя обрезаем многоточием: место
                                // справа занято временем и бейджем
                                // непрочитанных (trailing), они должны
                                // помещаться на экран при любой длине имени.
                                Flexible(
                                  child: Text(
                                    chatTitle,
                                    style: nameStyle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                if (online) const OnlineDot(),
                              ],
                            ),
                            const SizedBox(height: 2),
                            _buildPreview(
                              lastMsg,
                              previewStyle.copyWith(
                                fontWeight: unread
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                                color: typingText.isEmpty
                                    ? null
                                    : (isDark ? _darkTyping : Colors.blue),
                              ),
                              isDark,
                              author: showAuthor
                                  ? displayNameOf(profiles, lastFrom)
                                  : null,
                              typingText: typingText,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      _buildTrailing(
                        lastMsg,
                        unreadCounts[chat.chatId] ?? 0,
                        isDark,
                      ),
                    ],
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }

  /// Заголовок списка чатов: «display_name (client_id):», а если имени нет —
  /// «client_id:». Имя берём из профиля, fallback — сам client_id.
  String _titleText(Map<String, Profile> profiles, String myId) {
    final name = profiles[myId]?.displayName.trim() ?? '';
    if (name.isEmpty) return '$myId:';
    return '$name ($myId):';
  }

  /// Правая колонка: время последнего сообщения сверху,
  /// кружок с числом непрочитанных снизу (как в Телеграме).
  Widget _buildTrailing(Message? m, int unread, bool isDark) {
    final timeText = m == null ? '' : formatChatTime(m.clientTs);
    final timeStyle = TextStyle(
      fontSize: 14,
      color: isDark ? _darkPreview : Colors.black54,
    );

    // Колонку сжимаем по содержимому (mainAxisSize.min): высоту строки
    // задаёт аватарка/текст, а не trailing. FittedBox страхует от
    // переполнения, если колонка окажется выше строки.
    // Место под кружок резервируем ВСЕГДА (даже когда непрочитанных нет),
    // иначе при появлении бейджа время прыгает вверх.
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerRight,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (timeText.isNotEmpty)
            Text(
              timeText,
              style: timeStyle,
              maxLines: 1,
              overflow: TextOverflow.clip,
            ),
          const SizedBox(height: 2),
          // Кружок с числом непрочитанных. Размер фиксирован, чтобы
          // при однозначном числе форма оставалась круглой.
          SizedBox(
            width: 22,
            height: 22,
            child: unread > 0
                ? Container(
                    decoration: BoxDecoration(
                      color: isDark ? const Color(0xFF40E6C5) : Colors.blue,
                      shape: BoxShape.circle,
                    ),
                    alignment: Alignment.center,
                    child: Text(
                      unread > 99 ? '99+' : '$unread',
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: unread > 99 ? 10 : 13,
                        height: 1.0,
                        fontWeight: FontWeight.w600,
                        color: isDark ? Colors.black : Colors.white,
                      ),
                    ),
                  )
                : null,
          ),
        ],
      ),
    );
  }

  /// Превью последнего сообщения. [author] — имя автора для групповых
  /// чатов (показывается префиксом «Имя: текст»). [typingText] — строка
  /// индикатора набора: если непустая, она заменяет превью целиком.
  Widget _buildPreview(
    Message? m,
    TextStyle style,
    bool isDark, {
    String? author,
    String? typingText,
  }) {
    if (typingText != null && typingText.isNotEmpty) {
      // Анимированное троеточие: «печатает.» → «печатает..» → «печатает...».
      return TypingText(text: typingText, style: style);
    }
    if (m == null) {
      return Text('Нет сообщений', style: style, maxLines: 1);
    }
    // Префикс автора для групп: «Имя: ».
    final prefix = author == null ? '' : '$author: ';
    final media = _parseMedia(m);
    if (media == null) {
      return Text(
        '$prefix${previewText(m.payload)}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    }
    final mime = (media['mime'] as String?) ?? '';
    final name = _mediaDisplayName(media);
    final localPath = m.mediaLocalPath;

    // Картинка — мини-превью 20×20 + текст
    if (mime.startsWith('image/') &&
        localPath != null &&
        File(localPath).existsSync()) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: SizedBox(
              width: 20,
              height: 20,
              child: Image.file(
                File(localPath),
                fit: BoxFit.cover,
                errorBuilder: (context, error, stack) =>
                    const Icon(Icons.image, size: 20),
              ),
            ),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              '$prefixФото',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
        ],
      );
    }

    // Видео — мини-превью 20×20 (если кадр уже сгенерирован) + текст
    if (mime.startsWith('video/')) {
      final thumb = localPath != null ? thumbPathFor(localPath) : null;
      final hasThumb = thumb != null && File(thumb).existsSync();
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (hasThumb)
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: SizedBox(
                width: 20,
                height: 20,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Image.file(
                      File(thumb),
                      fit: BoxFit.cover,
                      errorBuilder: (context, error, stack) =>
                          Icon(Icons.videocam, size: 20, color: style.color),
                    ),
                    const Center(
                      child: Icon(
                        Icons.play_circle_fill,
                        size: 12,
                        color: Colors.white70,
                      ),
                    ),
                  ],
                ),
              ),
            )
          else
            Icon(Icons.videocam, size: 20, color: style.color),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              '$prefix${hasThumb ? 'Видео' : name}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
        ],
      );
    }

    // Документ — иконка + имя файла
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.insert_drive_file, size: 20, color: style.color),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            '$prefix$name',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style,
          ),
        ),
      ],
    );
  }
}

Map<String, dynamic>? _parseMedia(Message m) {
  if (m.mediaJson == null) return null;
  try {
    return jsonDecode(m.mediaJson!) as Map<String, dynamic>;
  } catch (_) {
    return null;
  }
}

String _mediaDisplayName(Map<String, dynamic> media) {
  final name = media['filename'];
  if (name is String && name.isNotEmpty) return name;
  final mime = media['mime'];
  if (mime is String && mime.isNotEmpty) return mime;
  return 'файл';
}

/// Время последнего сообщения: `hh:mm`, если сегодня,
/// «вчера», если вчера, иначе `YYYY-MM-DD`.
String formatChatTime(int clientTs) {
  if (clientTs <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch(clientTs).toLocal();
  final now = DateTime.now();
  final sameDay =
      dt.year == now.year && dt.month == now.month && dt.day == now.day;
  if (sameDay) {
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }
  // Вчерашний день: сравниваем календарные даты (без учёта времени),
  // чтобы переход через полночь и переходы на летнее время не мешали.
  final today = DateTime(now.year, now.month, now.day);
  final thatDay = DateTime(dt.year, dt.month, dt.day);
  if (today.difference(thatDay).inDays == 1) {
    return 'вчера';
  }
  final y = dt.year.toString().padLeft(4, '0');
  final mo = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  return '$y-$mo-$d';
}

String opponentId(Chat chat, String myId) {
  final parts = chat.membersJson.split(',');
  for (final p in parts) {
    if (p.isNotEmpty && p != myId) return p;
  }
  return '';
}

/// Участники чата без меня (для групповых чатов).
List<String> otherMembers(Chat chat, String myId) {
  return chat.membersJson
      .split(',')
      .where((p) => p.isNotEmpty && p != myId)
      .toList();
}

/// Групповой чат: больше двух участников.
bool isGroupChat(Chat chat) {
  return chat.membersJson.split(',').where((p) => p.isNotEmpty).length > 2;
}

/// Название чата для списка и шапки: для группы — chat_id без префикса
/// (`grp:team` → «team»), для личного чата — display_name собеседника
/// с fallback на client_id.
String chatTitleOf(Chat chat, String myId, Map<String, Profile> profiles) {
  if (isGroupChat(chat)) {
    // Название группы, заданное участниками (кадр group/group_update_result),
    // хранится в chats.title. Если ещё не задано — берём из chat_id.
    if (chat.title.isNotEmpty) return chat.title;
    return groupNameOf(chat.chatId);
  }
  return displayNameOf(profiles, opponentId(chat, myId));
}

/// Название группы из chat_id: отрезаем префикс до первого двоеточия
/// (`grp:team` → «team»). Если префикса нет — возвращаем как есть.
String groupNameOf(String chatId) {
  final i = chatId.indexOf(':');
  return i >= 0 ? chatId.substring(i + 1) : chatId;
}

String previewText(String payload, {int maxChars = 60}) {
  var s = payload.trim();
  s = s.replaceAll(RegExp(r'[\r\n]+'), ' ');
  s = s.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '');
  s = s.trim();
  if (s.length > maxChars) {
    s = '${s.substring(0, maxChars)}...';
  }
  return s;
}

class OnlineDot extends StatelessWidget {
  const OnlineDot({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 5,
      height: 5,
      decoration: const BoxDecoration(
        color: Colors.green,
        shape: BoxShape.circle,
      ),
    );
  }
}

/// Круглая «аватарка» строки «Настройки»: нейтральный серый круг с белой
/// шестерёнкой. Диаметр совпадает с аватарками чатов и повторяет масштаб
/// шрифта из Настроек (см. avatar_metrics).
class _SettingsIcon extends StatelessWidget {
  const _SettingsIcon({required this.diameter, required this.isDark});

  final double diameter;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: diameter,
      height: diameter,
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF616161) : const Color(0xFF757575),
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: Icon(Icons.settings, size: diameter * 0.55, color: Colors.white),
    );
  }
}
