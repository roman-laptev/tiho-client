import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'data_providers.dart';

/// Статус присутствия пользователя.
///
/// [online] — есть ли активное соединение.
/// [lastSeen] — время последней активности (мс, Unix epoch), 0 — неизвестно.
class PresenceInfo {
  const PresenceInfo({required this.online, this.lastSeen = 0});

  final bool online;
  final int lastSeen;

  PresenceInfo copyWith({bool? online, int? lastSeen}) => PresenceInfo(
    online: online ?? this.online,
    lastSeen: lastSeen ?? this.lastSeen,
  );

  @override
  bool operator ==(Object other) =>
      other is PresenceInfo &&
      other.online == online &&
      other.lastSeen == lastSeen;

  @override
  int get hashCode => Object.hash(online, lastSeen);
}

/// Карта clientId -> PresenceInfo. Обновляется кадрами `presence` и
/// снимком из auth_ok (chats[].presence + profiles[].last_seen).
class PresenceNotifier extends Notifier<Map<String, PresenceInfo>> {
  StreamSubscription<Map<String, dynamic>>? _sub;

  @override
  Map<String, PresenceInfo> build() {
    final ws = ref.read(wsClientProvider);
    _sub = ws.frames.listen((frame) {
      if (frame['type'] != 'presence') return;
      final id = frame['client_id'] as String?;
      final online = frame['online'] as bool?;
      if (id == null || online == null) return;
      final lastSeen = (frame['last_seen'] as int?) ?? 0;
      state = {...state, id: PresenceInfo(online: online, lastSeen: lastSeen)};
    });
    ref.onDispose(() => _sub?.cancel());
    return const {};
  }

  /// Устанавливает статус online (из auth_ok.chats[].presence).
  /// last_seen не трогаем — он приходит отдельно из profiles.
  void set(String id, bool online) {
    final cur = state[id];
    if (cur != null && cur.online == online) return;
    state = {
      ...state,
      id: PresenceInfo(online: online, lastSeen: cur?.lastSeen ?? 0),
    };
  }

  /// Устанавливает last_seen (из auth_ok.profiles[].last_seen).
  void setLastSeen(String id, int lastSeen) {
    final cur = state[id];
    if (cur != null && cur.lastSeen == lastSeen) return;
    state = {
      ...state,
      id: PresenceInfo(online: cur?.online ?? false, lastSeen: lastSeen),
    };
  }

  bool isOnline(String clientId) => state[clientId]?.online ?? false;

  int lastSeen(String clientId) => state[clientId]?.lastSeen ?? 0;

  /// Запрашивает актуальный статус участника у сервера (PROTOCOL.md §3.2).
  /// Ответ придёт обычным кадром `presence` и обновит state.
  /// Нужно при открытии чата: push-события могли быть пропущены,
  /// пока чат был закрыт.
  void refresh(String clientId) {
    ref.read(wsClientProvider).sendPresenceQuery(clientId: clientId);
  }
}

final presenceProvider =
    NotifierProvider<PresenceNotifier, Map<String, PresenceInfo>>(
      PresenceNotifier.new,
    );

/// Активность приложения: true — передний план, false — фон/скрыто.
///
/// Обновляется из `AppLifecycleListener` в `auth_provider`; при изменении
/// отправляется кадр `presence_set` (PROTOCOL.md §3.3). В фоне WebSocket
/// может продолжать работать (Android Foreground Service): сообщения
/// доставляются, но для собеседников мы «не в сети».
class AppForegroundNotifier extends Notifier<bool> {
  @override
  bool build() => true;

  /// true — передний план (`resumed`), false — фон (`hidden/paused/detached`).
  /// Повторное значение игнорируем, чтобы не слать лишний `presence_set`.
  void set(bool foreground) {
    if (state == foreground) return;
    state = foreground;
  }
}

final appForegroundProvider = NotifierProvider<AppForegroundNotifier, bool>(
  AppForegroundNotifier.new,
);

/// Текст статуса для шапки чата: «в сети» или «был(а) X назад».
/// [lastSeen] — мс Unix epoch, 0 — неизвестно.
String presenceStatusText({required bool online, required int lastSeen}) {
  if (online) return 'в сети';
  if (lastSeen <= 0) return 'не в сети';

  final diff = DateTime.now().difference(
    DateTime.fromMillisecondsSinceEpoch(lastSeen),
  );
  if (diff.isNegative || diff.inMinutes < 1) return 'был(а) только что';
  if (diff.inMinutes < 60) return 'был(а) ${diff.inMinutes} мин назад';
  if (diff.inHours < 24) return 'был(а) ${diff.inHours} ч назад';
  if (diff.inDays == 1) return 'был(а) вчера';
  if (diff.inDays < 7) return 'был(а) ${diff.inDays} дн назад';
  return 'был(а) давно';
}
