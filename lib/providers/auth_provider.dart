import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException, WebSocketException;

import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:libsignal/libsignal.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/avatar_versions.dart';
import '../data/database.dart';
import '../data/ws_client.dart';

import '../services/history_service.dart';
import '../services/media_service.dart';
import '../services/server_config.dart';
import '../services/signal_service.dart';
import '../services/system_notifications.dart';
import 'battery_optimization_provider.dart';
import 'call_provider.dart';
import 'client_slot.dart';
import 'data_providers.dart';
import 'full_screen_intent_provider.dart';
import 'notifications_provider.dart';
import 'outbox_provider.dart';
import 'presence_provider.dart';
import 'security_notice_provider.dart';
import 'server_config_provider.dart';

/// Слот клиента (`--dart-define CLIENT_ID`) теперь в `client_slot.dart`:
/// его читают и провайдеры конфига сервера. Реэкспорт сохранён, чтобы
/// существующие импорты `auth_provider.dart` не менялись.
export 'client_slot.dart';

String get _tokenKey => 'token_$kClientSlot';

/// Диагностический лог только в debug-сборке (в release вызовы удаляются).
/// В логи попадают ТОЛЬКО метаданные (chatId, seq, enc, ok=N/N и т.п.),
/// без расшифрованного текста сообщений и без ключей.
void _log(String message) {
  if (kDebugMode) debugPrint(message);
}

/// Бот (DeepSeek) без персистентности: при рестарте теряет ключи безвозвратно.
/// Его недорасшифрованные кадры помечаем «потеряно» даже в группах — ждать
/// SKDM от него бессмысленно. Для людей/клиентов в группе это неверно:
/// сообщение восстановимо, когда придёт SKDM (см. `_retryPendingKey`).
bool _isBotId(String id) => id.toLowerCase() == 'deepseek';

sealed class AuthState {
  const AuthState();
}

class AuthUnauthenticated extends AuthState {
  const AuthUnauthenticated();
}

class AuthAuthenticated extends AuthState {
  const AuthAuthenticated({required this.clientId});
  final String clientId;
}

/// Сессию вытеснило другое устройство (сервер закрыл соединение кодом 4409).
/// Автоматически не переподключаемся — иначе устройства будут выбивать
/// друг друга бесконечно. Пользователь решает сам: «Подключиться снова»
/// или «Выйти».
class AuthSuperseded extends AuthState {
  const AuthSuperseded();
}

/// Не удалось соединиться с сервером (сеть, неверный адрес, таймаут, нет
/// разрешения INTERNET в манифесте). Экран логина показывает `toString()`,
/// поэтому текст сразу понятен пользователю без технических подробностей.
class AuthConnectException implements Exception {
  const AuthConnectException();

  @override
  String toString() => 'Нет соединения с сервером. Проверьте адрес и сеть.';
}

/// Технические сетевые ошибки входа заменяем понятным текстом, остальные
/// (например, отказ БД) оставляем как есть.
Object _friendlyAuthError(Object e) {
  if (e is SocketException ||
      e is TimeoutException ||
      e is WebSocketException) {
    return const AuthConnectException();
  }
  return e;
}

class AuthNotifier extends AsyncNotifier<AuthState> {
  StreamSubscription<Map<String, dynamic>>? _frameSub;
  StreamSubscription<bool>? _connSub;
  AppLifecycleListener? _lifecycle;
  String? _token;
  int _reconnectAttempt = 0;
  bool _reconnectScheduled = false;

  /// Очередь последовательной обработки кадров (см. [build]).
  Future<void> _frameChain = Future<void>.value();

  /// Минимальный интервал между обычными публикациями своего pre-key bundle:
  /// сервер лимитирует POST /keys (10/мин на пользователя).
  static const Duration _kPublishMinInterval = Duration(seconds: 30);

  /// «Жёсткий» интервал для сценариев восстановления ([force]): собеседник
  /// не смог расшифровать и ждёт наш свежий bundle.
  static const Duration _kPublishForceMinInterval = Duration(seconds: 5);

  /// Когда последний раз публиковали bundle (для троттлинга).
  DateTime? _lastPublishAt;

  /// Минимальный интервал между `key_request` одному отправителю в одном
  /// чате: серия pending_key-сообщений должна давать ОДИН запрос (лимит
  /// сервера 2/сек), а не запрос на каждое сообщение.
  static const Duration _kKeyRequestMinInterval = Duration(seconds: 30);

  /// Когда последний раз просили ключи (ключ «чат|отправитель»).
  final Map<String, DateTime> _lastKeyRequestAt = <String, DateTime>{};

  @override
  Future<AuthState> build() async {
    final ws = ref.watch(wsClientProvider);
    // Кадры обрабатываем СТРОГО последовательно. Stream.listen не ждёт
    // async-колбэк, поэтому без очереди `msg` из офлайн-очереди мог
    // обработаться параллельно с `auth_ok` — до того, как там появятся
    // записи чатов (на чистой БД группа выглядела бы как 1:1). Порядок важен
    // и для пары SKDM → сообщение: ключ обязан обработаться первым.
    _frameSub = ws.frames.listen((frame) {
      _frameChain = _frameChain
          .then((_) => _onFrame(frame))
          .catchError(
            // Ошибка одного кадра не должна «заклинить» очередь: иначе все
            // последующие кадры (включая msg) молча перестанут обрабатываться.
            (Object e) => _log('frame chain error: ${e.runtimeType}'),
          );
    });
    _connSub = ws.connected.listen(_onConnectionChanged);
    // Активность приложения → presence на сервере (PROTOCOL.md §3.3).
    // Отправляем только авторизованному клиенту: до `auth_ok` сервер
    // принимает лишь кадр `auth` (на остальные отвечает ошибкой).
    ref.listen<bool>(appForegroundProvider, (_, foreground) {
      if (state.value is! AuthAuthenticated) return;
      ref.read(wsClientProvider).sendPresenceActive(foreground);
    });
    // Настройка «Уведомления в фоне»: на Android выключили — останавливаем
    // foreground service, включили — поднимаем (если уже авторизованы).
    // На десктопе FGS не нужен (WebSocket живёт, пока запущено приложение):
    // _syncBackgroundService() там — no-op, настройку читает
    // notifications_provider при показе системного уведомления.
    ref.listen<bool>(backgroundNotificationsEnabledProvider, (_, _) {
      _syncBackgroundService();
    });
    _lifecycle = AppLifecycleListener(
      onResume: _onAppResumed,
      onHide: _onAppBackgrounded,
      onPause: _onAppBackgrounded,
      onDetach: _onAppBackgrounded,
    );
    ref.onDispose(() {
      _frameSub?.cancel();
      _connSub?.cancel();
      _lifecycle?.dispose();
    });

    final storage = ref.read(secureStorageProvider);
    String? saved;
    try {
      saved = await storage
          .read(key: _tokenKey)
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      saved = null;
    }
    if (saved != null && saved.isNotEmpty) {
      _token = saved;
      ref.read(authTokenProvider.notifier).set(saved);
      _connectAndAuthInBackground(saved);
    }
    return const AuthUnauthenticated();
  }

  void _onAppResumed() {
    // Возврат на передний план: сразу сообщаем серверу (presence_set).
    // Если сокет сейчас не подключён, актуальное состояние уйдёт в
    // _handleAuthOk после переподключения.
    ref.read(appForegroundProvider.notifier).set(true);
    if (_token == null) return;
    if (ref.read(wsClientProvider).isConnected) return;
    // Вытеснены другим устройством — не переподключаемся сами.
    if (state.value is AuthSuperseded) return;
    _reconnectAttempt = 0;
    _reconnectScheduled = false;
    _connectAndAuthInBackground(_token!);
  }

  /// Приложение ушло в фон (hidden/paused/detached): для собеседников
  /// становимся «не в сети» (PROTOCOL.md §3.3). `inactive` не обрабатываем —
  /// это промежуточное состояние (шторка уведомлений, системный диалог),
  /// приложение всё ещё на экране.
  void _onAppBackgrounded() {
    ref.read(appForegroundProvider.notifier).set(false);
  }

  /// Синхронизирует foreground service Android с состоянием входа и
  /// настройкой «Уведомления в фоне»: сервис нужен только авторизованному
  /// клиенту с включённой настройкой — он держит сокет, пока приложение в
  /// фоне (собственные пуши без FCM). На других платформах — no-op.
  void _syncBackgroundService() {
    if (!SystemNotifications.isAndroid) return;
    final enabled = ref.read(backgroundNotificationsEnabledProvider);
    if (state.value is AuthAuthenticated && enabled) {
      unawaited(SystemNotifications.startBackground());
      // Android: если оптимизация батареи включена — один раз предлагаем её
      // отключить (иначе прошивка вроде HyperOS морозит FGS и сообщения в
      // фоне не приходят). Условия и флаг «уже спрашивали» — в notifier.
      unawaited(
        ref.read(batteryOptimizationPromptProvider.notifier).maybePrompt(),
      );
      // Android 14+: один раз предлагаем разрешить полноэкранные уведомления
      // — без них входящий звонок на заблокированном экране показывает только
      // обычное уведомление с кнопками (условия и флаг — в notifier).
      unawaited(
        ref.read(fullScreenIntentPromptProvider.notifier).maybePrompt(),
      );
    } else {
      unawaited(SystemNotifications.stopBackground());
    }
  }

  /// Ручное переподключение после вытеснения (кнопка «Подключиться снова»).
  /// Если другое устройство всё ещё онлайн, сервер снова закроет нас
  /// кодом 4409 — и мы опять покажем этот экран, без пинг-понга.
  Future<void> reconnect() async {
    final token = _token;
    if (token == null) return;
    state = const AsyncLoading();
    _reconnectAttempt = 0;
    _reconnectScheduled = false;
    try {
      await _connectAndAuth(token);
    } catch (e, st) {
      // Не оставляем спиннер при обрыве сети — показываем понятную ошибку.
      state = AsyncError(_friendlyAuthError(e), st);
    }
  }

  /// Вход. [config] и [mode] — выбор с экрана логина (адрес сервера и
  /// профиль локальной базы); без них используется сохранённый выбор.
  ///
  /// При смене адреса старый токен не переиспользуем: секрет принадлежит
  /// конкретному серверу, а после переезда его вводят заново.
  Future<void> login(
    String token, {
    ServerConfig? config,
    DbProfileMode? mode,
  }) async {
    state = const AsyncLoading();
    final target = config;
    final prev = ref.read(serverConfigProvider).value;
    final serverChanged = target != null && prev != null && prev != target;
    if (serverChanged) {
      // Чужой сервер: стираем токен, рвём соединение и забываем clientId,
      // чтобы БД прошлого сервера не открылась под новым адресом.
      try {
        await ref.read(secureStorageProvider).delete(key: _tokenKey);
      } catch (_) {}
      MediaService.uploadCache.clear();
      await ref.read(wsClientProvider).disconnect();
      ref.read(clientIdProvider.notifier).set(null);
      // Адреса ICE-серверов принадлежат прошлому серверу.
      ref.read(iceServersProvider.notifier).clear();
    }
    if (target != null) {
      await ref.read(serverConfigProvider.notifier).save(target);
    }
    if (mode != null) {
      final prevMode = ref.read(dbProfileModeProvider).value;
      await ref.read(dbProfileModeProvider.notifier).save(mode);
      // Смена профиля меняет файл БД — clientId прошлой базы неактуален.
      if (prevMode != null && prevMode != mode) {
        ref.read(clientIdProvider.notifier).set(null);
      }
    }

    _token = token;
    ref.read(authTokenProvider.notifier).set(token);
    _reconnectAttempt = 0;
    _reconnectScheduled = false;
    // Новый вход — публикуем bundle без оглядки на прошлый троттлинг.
    _lastPublishAt = null;
    _lastKeyRequestAt.clear();
    try {
      await ref.read(secureStorageProvider).write(key: _tokenKey, value: token);
      await _connectAndAuth(token).timeout(const Duration(seconds: 10));
    } catch (e, st) {
      // Раньше ошибка соединения глоталась в _connectAndAuth и экран логина
      // навсегда оставался со спиннером. Теперь показываем её пользователю.
      state = AsyncError(_friendlyAuthError(e), st);
    }
  }

  /// Адрес WebSocket из сохранённого конфига (ждём загрузку prefs).
  /// Ошибку конфига не превращаем в падение автовхода — идём на дефолт.
  Future<String> _wsUrl() async {
    try {
      final cfg = await ref.read(serverConfigProvider.future);
      return cfg.wsUrl;
    } catch (_) {
      return ServerConfig.fallback.wsUrl;
    }
  }

  /// Подключение и отправка `auth`. Ошибку соединения пробрасываем наверх:
  /// вызывающий код (логин, ручное переподключение) показывает её пользователю,
  /// а не оставляет вечный спиннер. Автореконнект планируется в
  /// [_onConnectionChanged].
  Future<void> _connectAndAuth(String token) async {
    final ws = ref.read(wsClientProvider);
    try {
      await ws.connect(token, url: await _wsUrl());
    } catch (_) {
      _onConnectionChanged(false);
      rethrow;
    }
  }

  /// Фоновое подключение (автовход, возврат в приложение, таймер
  /// автореконнекта): ошибку не пробрасываем, её обработает автореконнект.
  void _connectAndAuthInBackground(String token) {
    unawaited(_connectAndAuth(token).catchError((Object _) {}));
  }

  Future<void> logout() async {
    try {
      await ref.read(secureStorageProvider).delete(key: _tokenKey);
    } catch (_) {}
    // Не держим в памяти ключи/идентификаторы медиа прошлого аккаунта.
    MediaService.uploadCache.clear();
    await ref.read(wsClientProvider).disconnect();
    ref.read(clientIdProvider.notifier).set(null);
    ref.read(authTokenProvider.notifier).set(null);
    // Звонок и адреса ICE-серверов принадлежат прошлой сессии.
    ref.read(iceServersProvider.notifier).clear();
    ref.invalidate(callProvider);
    // Экран логина перечитает последний clientId и имя файла базы.
    ref.invalidate(lastClientIdProvider);
    _token = null;
    _reconnectAttempt = 0;
    _reconnectScheduled = false;
    _lastPublishAt = null;
    _lastKeyRequestAt.clear();
    state = const AsyncData(AuthUnauthenticated());
    // Вышли из аккаунта — фоновый сервис больше не нужен.
    _syncBackgroundService();
  }

  void _onConnectionChanged(bool connected) {
    if (connected) {
      _reconnectAttempt = 0;
      _reconnectScheduled = false;
      return;
    }
    if (_token == null) return;

    // Вытеснение другим устройством (4409): автореконнект запрещён,
    // иначе два клиента одного пользователя будут бесконечно выбивать
    // друг друга. Показываем экран «вы вошли на другом устройстве».
    if (ref.read(wsClientProvider).lastCloseCode == kCloseSuperseded) {
      _reconnectScheduled = false;
      _reconnectAttempt = 0;
      state = const AsyncData(AuthSuperseded());
      // Вытеснены другим устройством — фоновый сервис останавливаем.
      _syncBackgroundService();
      return;
    }

    if (_reconnectScheduled) return;

    _reconnectScheduled = true;
    _reconnectAttempt++;
    final delayMs = (1000 * (1 << (_reconnectAttempt - 1))).clamp(1000, 30000);
    Future.delayed(Duration(milliseconds: delayMs), () {
      _reconnectScheduled = false;
      if (_token != null && !ref.read(wsClientProvider).isConnected) {
        _connectAndAuthInBackground(_token!);
      }
    });
  }

  Future<void> _onFrame(Map<String, dynamic> frame) async {
    final type = frame['type'] as String?;
    // listen() не ловит исключения из async-колбэка — оборачиваем сами,
    // чтобы ошибка одного кадра не терялась молча.
    try {
      switch (type) {
        case 'auth_ok':
          await _handleAuthOk(frame);
          break;
        case 'auth_err':
          final reason = frame['reason'] as String? ?? 'unknown';
          state = AsyncError(
            Exception('auth failed: $reason'),
            StackTrace.current,
          );
          break;
        case 'msg':
          await _handleMsg(frame);
          break;
        case 'ack':
          await _handleAck(frame);
          break;
        case 'read':
          await _handleRead(frame);
          break;
        case 'read_result':
          await _handleReadResult(frame);
          break;
        case 'reaction':
          await _handleReaction(frame);
          break;
        case 'msg_result':
          await _handleMsgResult(frame);
          break;
        case 'msg_cancel_result':
          await _handleMsgCancelResult(frame);
          break;
        case 'profile':
          await _handleProfile(frame);
          break;
        case 'profile_update_result':
          await _handleProfileUpdateResult(frame);
          break;
        case 'group':
          await _handleGroup(frame);
          break;
        case 'group_update_result':
          await _handleGroupUpdateResult(frame);
          break;
        case 'key_request':
          // Собеседник просит переопубликовать наш pre-key bundle (E2E).
          // Дополнительно сбрасываем сессию с ним: запрос означает, что
          // у собеседника рассинхрон (например, он переустановил
          // приложение). Сброс гарантирует, что наше следующее сообщение
          // установит новую сессию через X3DH по свежему bundle.
          unawaited(_handleKeyRequest(frame));
          break;
        case 'error':
          _handleError(frame);
          break;
        default:
          break;
      }
    } catch (e) {
      _log('frame handling failed type=$type: ${e.runtimeType}');
    }
  }

  Future<void> _handleAuthOk(Map<String, dynamic> frame) async {
    final clientId = frame['client_id'] as String;

    ref.read(clientIdProvider.notifier).set(clientId);
    unawaited(_rememberLastClient(clientId));
    // URL STUN/TURN для звонков (PROTOCOL.md §4.2). Сервер отдаёт их без
    // credentials — клиент подставляет clientId и bearer-токен сам.
    final iceRaw = frame['ice_servers'] as List<dynamic>? ?? const <dynamic>[];
    ref
        .read(iceServersProvider.notifier)
        .set(iceRaw.whereType<String>().map((u) => u.trim()).toList());
    // Поднимаем провайдер звонков: без живого подписчика входящий
    // `call_offer` после входа никто не обработает.
    ref.read(callProvider);
    // Берём БД напрямую по clientId: databaseProvider мог закэшировать null
    // (clientId был null при старте), и ref.read вернул бы устаревшее значение.
    final db = ref.read(databaseProvider) ?? AppDatabase(_dbKeyFor(clientId));

    // Любая ошибка при разборе auth_ok не должна оставлять вечный спиннер:
    // переводим состояние в AsyncError, чтобы UI показал экран логина.
    try {
      final chats = (frame['chats'] as List<dynamic>? ?? []);
      final presence = ref.read(presenceProvider.notifier);

      for (final raw in chats) {
        final c = raw as Map<String, dynamic>;
        final chatId = c['chat_id'] as String;
        final members = (c['members'] as List<dynamic>? ?? [])
            .map((e) => e as String)
            .toList();
        final lastSeq = (c['last_seq'] as int?) ?? 0;
        // Название и аватарка группы (для 1:1 сервер их не присылает).
        final title = (c['title'] as String?) ?? '';
        final avatarVersion = (c['avatar_version'] as String?) ?? '';
        // Сначала создаём/обновляем чат (участники, last_seq, название),
        // затем версию аватарки пишем через слой (fallback на последнюю).
        await db.upsertChat(chatId, members, lastSeq, title: title);
        await setChatVersion(db, chatId: chatId, version: avatarVersion);

        final p = c['presence'] as Map<String, dynamic>? ?? {};
        for (final e in p.entries) {
          presence.set(e.key, e.value as bool);
        }
      }

      final hwm = (frame['read_hwm'] as List<dynamic>? ?? []);
      for (final raw in hwm) {
        final h = raw as Map<String, dynamic>;
        // Только вверх: серверный снимок может быть устаревшим (Redis пуст
        // после рестарта) и не должен откатывать локальный прогресс чтения.
        await db.raiseReadHwm(
          chatId: h['chat_id'] as String,
          reader: h['reader'] as String,
          upTo: h['up_to'] as int,
          readTs: (h['read_ts'] as int?) ?? 0,
        );
      }

      // Профили участников моих чатов (PROTOCOL.md §4.9).
      final profiles = (frame['profiles'] as List<dynamic>? ?? []);
      for (final raw in profiles) {
        final p = raw as Map<String, dynamic>;
        final pid = p['client_id'] as String;
        await setProfileVersion(
          db,
          clientId: pid,
          displayName: (p['display_name'] as String?) ?? '',
          version: (p['avatar_version'] as String?) ?? '',
        );
        // last_seen — время последней активности (PROTOCOL.md §3.1).
        presence.setLastSeen(pid, (p['last_seen'] as int?) ?? 0);
      }

      state = AsyncData(AuthAuthenticated(clientId: clientId));

      // Сообщаем актуальную активность (PROTOCOL.md §3.3): если вход пришёл,
      // когда приложение в фоне (например, Android Foreground Service),
      // собеседники должны видеть нас «не в сети».
      ref
          .read(wsClientProvider)
          .sendPresenceActive(ref.read(appForegroundProvider));

      // Android: поднимаем foreground service, чтобы держать сокет в фоне
      // (если настройка «Уведомления в фоне» включена).
      _syncBackgroundService();

      // Автоочистка истории по сроку хранения (настройка «История»).
      // Делаем в фоне: не задерживаем вход и не ломаем его при ошибке.
      unawaited(_purgeHistory(db));

      // Публикуем свой pre-key bundle на сервере (E2E). В фоне: собеседник
      // сможет установить сессию, как только мы онлайн.
      unawaited(_publishBundle());

      await ref.read(outboxProvider.notifier).resendAll();
    } catch (e, st) {
      // Ошибка разбора auth_ok (БД/парсинг) — не оставляем вечный спиннер.
      _log('auth_ok handling failed: ${e.runtimeType}');
      state = AsyncError(e, st);
    }
  }

  /// Публикует свой pre-key bundle на сервере (POST /keys).
  ///
  /// Bundle обязан быть свежим: одноразовый pre-key и kyber-ключ расходуются
  /// при установлении сессии, и сервер не должен продолжать отдавать старые —
  /// иначе собеседник зашифрует на «мёртвый» ключ и получит
  /// invalidKeyIdentifier. Поэтому публикуем при входе, по key_request и
  /// сразу после установления новой сессии.
  ///
  /// [force] — сценарий восстановления: обычный троттлинг игнорируем, но не
  /// чаще [_kPublishForceMinInterval] (лимит сервера 10/мин).
  ///
  /// SignalService создаём напрямую из БД и clientId (как в [_handleMsg]):
  /// после auth_ok провайдер может ещё не пересоздаться, а старый экземпляр
  /// смотрит в уже закрытую БД.
  Future<void> _publishBundle({bool force = false}) async {
    final token = _token;
    final db = ref.read(databaseProvider);
    final signal = db == null ? null : _signalFor(db);
    if (token == null || signal == null) return;

    final now = DateTime.now();
    final last = _lastPublishAt;
    final minInterval = force
        ? _kPublishForceMinInterval
        : _kPublishMinInterval;
    if (last != null && now.difference(last) < minInterval) {
      _log('publishBundle skipped (throttle force=$force)');
      return;
    }
    _lastPublishAt = now;
    try {
      final ok = await signal
          .publishBundle(token: token)
          .timeout(const Duration(seconds: 5));
      _log('publishBundle ok=$ok');
    } catch (e) {
      _log('publishBundle failed: ${e.runtimeType}');
    }
  }

  /// Просит отправителя [from] переслать ключи ещё раз (WS `key_request`).
  ///
  /// Нужно, когда мы не можем расшифровать его групповое сообщение или его
  /// SKDM: собеседник считает, что ключ уже доставлен (отметка `_skdmSent`
  /// в его памяти), и сам SKDM не повторяет. Типичный сценарий — очистка
  /// локальной БД (переустановка): без запроса сообщения навсегда остаются
  /// enc='pending_key'.
  ///
  /// Не чаще [_kKeyRequestMinInterval] на пару «чат+отправитель» (если не
  /// [force]): пачка нерасшифрованных сообщений должна давать один запрос
  /// (серверный лимит на `key_request` — 2/сек).
  ///
  /// [force] — сразу после принятия нового identity key собеседника: без
  /// немедленного ресенда SKDM вся группа оставалась бы в «Ожидании ключа»
  /// до истечения троттлинга.
  void _requestKeys(String chatId, String from, {bool force = false}) {
    // Себе ключи не запрашиваем: свой sender key уже есть, а key_request
    // самому себе породил бы встречный SKDM/сброс сессии.
    if (from == ref.read(clientIdProvider)) return;
    final key = '$chatId|$from';
    final now = DateTime.now();
    final last = _lastKeyRequestAt[key];
    if (!force &&
        last != null &&
        now.difference(last) < _kKeyRequestMinInterval) {
      _log('KEY REQUEST skipped from=$from chat=$chatId (throttle)');
      return;
    }
    if (!ref.read(wsClientProvider).sendKeyRequest(to: from)) {
      // WS недоступен — запрос не ушёл. Троттлинг не взводим, чтобы
      // повторить при следующем нерасшифрованном сообщении.
      _log('KEY REQUEST failed from=$from chat=$chatId (ws offline)');
      return;
    }
    _lastKeyRequestAt[key] = now;
    _log('KEY REQUEST sent from=$from chat=$chatId (нужен ключ отправителя)');
  }

  /// Обработка кадра `key_request` от собеседника (E2E).
  ///
  /// `key_request` — абсолютный триггер «забыть всё, что было раньше»:
  /// собеседник (в первую очередь бот без персистентности) потерял ключи и
  /// не может расшифровать ни наши 1:1 сообщения, ни SKDM. Поэтому:
  ///   1) сбрасываем 1:1-сессию с ним (SKDM уйдёт новым PreKey 0x03);
  ///   2) помечаем его нерасшифрованные входящие как окончательно
  ///      потерянные (повторные попытки бессмысленны и только шумят);
  ///   3) пересылаем закэшированные SKDM по всем группам БЕЗ ротации своих
  ///      sender keys (ротация сделала бы ещё не прочитанные сообщения
  ///      вечно нечитаемыми);
  ///   4) переотправляем зависшие сообщения и переопубликовываем bundle.
  Future<void> _handleKeyRequest(Map<String, dynamic> frame) async {
    final from = frame['from'] as String?;
    // key_request от собственного адреса (второе устройство/бот на том же
    // аккаунте): сбрасывать сессию с собой и слать себе SKDM бессмысленно —
    // это только шум, лишние PreKey-кадры и расход одноразовых ключей.
    final me = ref.read(clientIdProvider);
    if (from != null && me != null && from == me) {
      _log('key_request ignored (self)');
      return;
    }
    final db = ref.read(databaseProvider);
    // SignalService — из БД и clientId (как в _handleMsg): после auth_ok
    // провайдер может быть ещё не пересоздан (null), и тогда сброс сессии
    // с собеседником молча пропускался бы.
    final signal = db == null ? null : _signalFor(db);
    if (from != null && signal != null) {
      try {
        await signal.deleteSession(ProtocolAddress(name: from, deviceId: 1));
        _log('SESSION RESET on key_request from=$from');
      } catch (e) {
        _log(
          'deleteSession on key_request failed from=$from: ${e.runtimeType}',
        );
      }
      // Свои sender keys НЕ сбрасываем: у собеседника потеряны его копии, а
      // наши ключи целы — ему нужен наш ТЕКУЩИЙ ключ, а не новый. Пересылка
      // закэшированного SKDM (counter=0) позволяет ему прочитать и новые, и
      // уже накопленные (pending_key) сообщения; ротация убила бы вторые.
      // Сессия выше сброшена, поэтому SKDM уйдёт PreKey-сообщением (0x03).
      // Входящие от него, которые не расшифровались (pending_key), уже не
      // расшифровать никогда: его ключи потеряны. Переводим в signal_error,
      // чтобы не пытаться повторно при каждом SKDM. Историю не удаляем —
      // пользователь увидит «не удалось прочитать».
      if (db != null) {
        try {
          final marked = await db.markPendingKeyAsLost(
            from,
            includeGroups: _isBotId(from),
          );
          if (marked > 0) {
            _log('PENDING_KEY marked lost from=$from count=$marked');
          }
        } catch (e) {
          _log('markPendingKeyAsLost failed: ${e.runtimeType}');
        }
      }
      // Снимаем отметку «SKDM разослан» в outbox: иначе отправка решит
      // «уже отправлено» и не пошлёт ничего. Ключ при этом НЕ пересоздаётся:
      // createSkdm отдаст закэшированный SKDM (counter=0) текущего ключа.
      ref.read(outboxProvider.notifier).resetSkdmSent();
      // Переслать SKDM адресно запросившему (в остальных группах он тоже
      // участник), затем переотправить зависшие сообщения. Последовательно:
      // ключ обязан уйти ДО текста (сервер присвоит SKDM меньший seq), и не
      // должно быть гонки двух параллельных рассылок. Остальные участники
      // ничего не потеряли — им SKDM не пересылается.
      unawaited(() async {
        final outbox = ref.read(outboxProvider.notifier);
        await outbox.sendSkdmTo(from);
        await outbox.resendAll();
      }());
    }
    // Собеседник явно просит ключи — публикуем свой bundle принудительно:
    // обычный троттлинг мог бы оставить на сервере израсходованный pre-key.
    await _publishBundle(force: true);
  }

  /// Чистит локальную историю по сроку хранения. Ошибки не критичны.
  Future<void> _purgeHistory(AppDatabase db) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await HistoryService(db, prefs).purgeByRetention();
    } catch (e) {
      _log('history purge failed: ${e.runtimeType}');
    }
  }

  Future<void> _handleMsg(Map<String, dynamic> frame) async {
    _log(
      'MSG chat=${frame['chat_id']} seq=${frame['seq']} '
      'enc=${frame['enc']} from=${frame['from']} media=${frame['media']}',
    );
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final ws = ref.read(wsClientProvider);
    // SignalService создаём напрямую из db+clientId, а не через
    // signalServiceProvider: после auth_ok провайдер может ещё не
    // пересоздаться (гонка ref.watch), и сообщения, пришедшие сразу
    // после входа, остались бы нерасшифрованными (signal == null).
    final signal = _signalFor(db);

    final chatId = frame['chat_id'] as String;
    final seq = frame['seq'] as int;
    final clientMsgId = frame['client_msg_id'] as String;
    final from = frame['from'] as String;
    final rawPayload = frame['payload'] as String;
    final enc = (frame['enc'] as String?) ?? 'none';
    final clientTs = (frame['client_ts'] as int?) ?? 0;

    // Служебный кадр SKDM (Sender Key Distribution Message) для групп:
    // расшифровываем 1:1, сохраняем sender key отправителя и НЕ пишем
    // в историю (это не сообщение пользователя).
    if (enc == kEncSkdm) {
      // Страховка: адресный SKDM (поле `to`) должен приходить только адресату
      // — сервер фильтрует по `to`. Если всё же пришёл чужой кадр, пытаться
      // его расшифровать бессмысленно: любой сбой породил бы лишний
      // key_request. Подтверждаем и молча игнорируем.
      final to = frame['to'] as String?;
      final meId = ref.read(clientIdProvider);
      if (to != null && to.isNotEmpty && meId != null && to != meId) {
        _log('SKDM skipped: addressed to=$to me=$meId chat=$chatId');
        ws.sendAck(chatId: chatId, seq: seq);
        return;
      }
      // SKDM от собственного адреса (второе устройство/бот на том же
      // аккаунте). Свой sender key у нас уже есть; processSkdm с локальным
      // адресом падает, а следом уходил key_request самому себе — цикл
      // лишних сбросов сессии и PreKey-кадров.
      if (meId != null && from == meId) {
        _log('SKDM skipped: from self chat=$chatId');
        ws.sendAck(chatId: chatId, seq: seq);
        return;
      }
      if (signal != null) {
        final remoteAddr = ProtocolAddress(name: from, deviceId: 1);
        // Была ли 1:1-сессия до расшифровки: SKDM часто приходит новым
        // PreKey-сообщением. Считаем ДО try — значение нужно и в диагностике
        // сбоя, и для решения «публиковать ли свежий bundle».
        var hadSession = false;
        try {
          hadSession = await signal.hasSession(remoteAddr);
          final plain = await signal.decryptFromPayload(remoteAddr, rawPayload);
          final skdm = base64Decode(utf8.decode(plain));
          await signal.processSkdm(remoteAddr, chatId, skdm);
          if (!hadSession) {
            // Сессию только что установили — публикуем свежий bundle, чтобы
            // сервер не отдавал собеседникам израсходованный pre-key.
            unawaited(_publishBundle());
          }
          // Ключ отправителя сохранён — повторно расшифровываем ранее
          // нерасшифрованные сообщения этого отправителя (enc='pending_key').
          // Это закрывает сценарий «позднего участника»: сообщения пришли
          // раньше SKDM и ждали ключ. Делаем в фоне, чтобы не задерживать
          // обработку кадра.
          unawaited(_retryPendingKey(chatId, from));
        } catch (e) {
          // Код ошибки обязателен: по одному runtimeType не отличить
          // sessionNotFound (SKDM зашифрован старой сессией) от
          // invalidKeyIdentifier (израсходованный pre-key собеседника) и
          // invalidMessage (replay/испорченный кадр).
          final code = e is LibSignalException ? e.code : null;
          _log(
            'processSkdm failed from=$from chat=$chatId '
            'hasSession=$hadSession type=${e.runtimeType} code=$code',
          );
          // UntrustedIdentityError — у отправителя сменился identity key
          // (переустановка приложения, очистка БД). Без авто-принятия
          // получается мёртвая петля: просим ключ → он повторяет SKDM →
          // снова untrusted, и группа навсегда остаётся в «Ожидании ключа».
          // Принимаем новый ключ сразу (гибрид-режим TOFU, как в 1:1), но
          // обязательно оповещаем пользователя: баннер в чате.
          var acceptedIdentity = false;
          if (e is UntrustedIdentityError) {
            try {
              final token = _token;
              acceptedIdentity =
                  token != null &&
                  await signal.acceptNewIdentity(
                    token: token,
                    remoteAddress: remoteAddr,
                  );
              if (acceptedIdentity) {
                ref.read(securityNoticeProvider.notifier).mark(chatId);
                // Наш SKDM этому собеседнику раньше не ушёл (падал на его
                // старом ключе), а `_skdmSent` уже помечен — снимаем отметку,
                // чтобы ближайшая отправка разослала SKDM заново.
                ref.read(outboxProvider.notifier).resetSkdmSent();
                _log('IDENTITY ACCEPTED from=$from chat=$chatId (skdm)');
              } else {
                _log(
                  'IDENTITY ACCEPT failed from=$from chat=$chatId '
                  '(bundle unavailable)',
                );
              }
            } catch (e2) {
              _log('acceptNewIdentity failed from=$from: ${e2.runtimeType}');
            }
          }
          // Sender key не сохранён, а кадр будет ACK-нут и потерян, поэтому
          // просим ключи: собеседник сбросит сессию и перешлёт SKDM
          // PreKey-сообщением (0x03). Свой bundle публикуем ТОЛЬКО когда
          // причина — наши ключи (сменился identity собеседника или он
          // использовал израсходованный pre-key): при обычном сбое MAC/цепи
          // переопубликация лишь съедает серверный лимит keys_put (10/мин),
          // после чего bundle становится недоступен всем.
          final keyProblem =
              acceptedIdentity ||
              (e is LibSignalException &&
                  e.code == LibSignalErrorCode.invalidKeyIdentifier);
          if (keyProblem) unawaited(_publishBundle(force: true));
          // После принятия ключа запрос принудительный — троттлинг только
          // удлинил бы «Ожидание ключа» у всех участников группы.
          _requestKeys(chatId, from, force: acceptedIdentity);
        }
      }
      // Подтверждаем доставку, чтобы сервер не держал кадр в буфере.
      ws.sendAck(chatId: chatId, seq: seq);
      return;
    }

    // E2E: расшифровываем входящее (enc=signal). В БД храним открытый текст.
    // Если расшифровать не удалось — сохраняем сырой payload с пометкой,
    // чтобы не потерять сообщение (пользователь увидит «не удалось прочитать»).
    var payload = rawPayload;
    var storedEnc = enc;
    if (enc == kEncSignal) {
      if (signal != null) {
        // Группа (id с префиксом `grp:`) — расшифровываем через Sender Key,
        // остальные чаты — обычным Signal-сессионным шифром.
        final isGroup = _isGroupChat(chatId);
        // Диагностика: разбираем payload до расшифровки (маркер типа,
        // размер) и состояние сессии — чтобы понять причину сбоя.
        final remoteAddr = ProtocolAddress(name: from, deviceId: 1);
        int? marker;
        int? payloadLen;
        try {
          final raw = base64Decode(rawPayload);
          payloadLen = raw.length;
          if (raw.isNotEmpty) marker = raw[0];
        } catch (_) {}
        final hasSess = await signal.hasSession(remoteAddr);
        _log(
          'DECRYPT start from=$from chat=$chatId isGroup=$isGroup '
          'hasSession=$hasSess marker=$marker payloadLen=$payloadLen',
        );
        try {
          final plain = isGroup
              ? await signal.groupDecrypt(remoteAddr, chatId, rawPayload)
              : await signal.decryptFromPayload(remoteAddr, rawPayload);
          payload = utf8.decode(plain);
          _log('DECRYPT ok from=$from chat=$chatId');
          // Сессия только что установлена (PreKey-сообщение без прежней
          // сессии): наш одноразовый pre-key израсходован. Сразу публикуем
          // свежий bundle, иначе сервер продолжит отдавать собеседникам
          // «мёртвый» pre-key, и они получат invalidKeyIdentifier.
          if (!isGroup && !hasSess && marker == 0x03) {
            unawaited(_publishBundle());
          }
        } catch (e) {
          // В лог — только тип/код ошибки и метаданные, без текста/ключей.
          final code = e is LibSignalException ? e.code : null;
          _log(
            'DECRYPT FAILED from=$from chat=$chatId isGroup=$isGroup '
            'hasSession=$hasSess marker=$marker payloadLen=$payloadLen '
            'type=${e.runtimeType} code=$code',
          );
          // Группа: любой сбой потенциально восстановим — либо sender key
          // отправителя ещё не пришёл (SKDM не дошёл/пришёл позже), либо
          // ключ разошёлся (придёт новый SKDM после key_request). Помечаем
          // enc='pending_key' и перерасшифруем при SKDM (см.
          // _retryPendingKey). Пометив сообщение окончательно потерянным
          // (signal_error), мы бы сделали его нечитаемым навсегда — именно
          // это и случилось, когда групповой кадр приняли за 1:1.
          final noSenderKey =
              e is LibSignalException &&
              (e.code == LibSignalErrorCode.sessionNotFound ||
                  e.code == LibSignalErrorCode.invalidSenderKeySession);
          if (isGroup) {
            storedEnc = 'pending_key';
            if (noSenderKey) {
              _log(
                'DECRYPT pending_key from=$from chat=$chatId '
                '(нет sender key, ждём SKDM)',
              );
              // Собеседник считает, что SKDM уже доставлен (отметка
              // `_skdmSent` в его памяти), и сам его не повторит — без
              // запроса сообщение навсегда осталось бы pending_key (типично
              // после очистки БД). Свой bundle публикуем: собеседник
              // установит новую сессию и пришлёт SKDM PreKey-сообщением
              // (0x03), а не мёртвым 0x02.
              unawaited(_publishBundle());
              _requestKeys(chatId, from);
            }
          } else {
            storedEnc = 'signal_error';
          }
          // Гибрид-режим TOFU (1:1): собеседник переустановил приложение,
          // его identity key изменился. Автоматически принимаем новый ключ
          // (чтобы чат «сам лечился»), сбрасываем сессию и просим его
          // сбросить сессию с нами (key_request). Пользователю показываем
          // жёлтый баннер «ключ безопасности изменился» (не блокирующий
          // диалог). Следующее сообщение установит новую сессию через X3DH.
          if (!isGroup && e is UntrustedIdentityError) {
            try {
              final token = _token;
              final accepted =
                  token != null &&
                  await signal.acceptNewIdentity(
                    token: token,
                    remoteAddress: remoteAddr,
                  );
              if (accepted) {
                ws.sendKeyRequest(to: from);
                ref.read(securityNoticeProvider.notifier).mark(chatId);
                _log(
                  'IDENTITY ACCEPTED from=$from chat=$chatId '
                  '(untrustedIdentity)',
                );
              } else {
                _log(
                  'IDENTITY ACCEPT failed from=$from chat=$chatId '
                  '(bundle unavailable)',
                );
              }
            } catch (e2) {
              _log('acceptNewIdentity failed from=$from: ${e2.runtimeType}');
            }
          }
          // Авто-восстановление после рассинхрона сессии (1:1).
          // Собеседник переустановил приложение и потерял свои ключи:
          // его pre-key сообщение ссылается на signed pre-key, которого
          // у нас нет (invalidKeyIdentifier). Сбрасываем свою сессию с
          // ним и просим его сбросить сессию с нами (key_request), чтобы
          // следующее сообщение установило новую сессию через X3DH.
          if (!isGroup &&
              e is LibSignalException &&
              e.code == LibSignalErrorCode.invalidKeyIdentifier) {
            try {
              await signal.deleteSession(remoteAddr);
              // Сначала публикуем свой свежий bundle: собеседник возьмёт его
              // при переотправке, иначе снова попадёт на израсходованный
              // pre-key и получит invalidKeyIdentifier по кругу.
              await _publishBundle(force: true);
              ws.sendKeyRequest(to: from);
              _log(
                'SESSION RESET requested from=$from chat=$chatId '
                '(invalidKeyIdentifier)',
              );
            } catch (e2) {
              _log('session reset failed from=$from: ${e2.runtimeType}');
            }
          }
          // MAC fail (invalidMessage) — ключи не сходятся. Типичная причина:
          // собеседник (бот) перезапустился и потерял ключи (stateless),
          // либо у нас устаревший bundle. Сбрасываем сессию и просим
          // собеседника переопубликовать bundle (key_request), чтобы
          // следующее сообщение установило свежую сессию через X3DH.
          if (!isGroup &&
              e is LibSignalException &&
              e.code == LibSignalErrorCode.invalidMessage) {
            try {
              await signal.deleteSession(remoteAddr);
              // Свежий bundle — до key_request: собеседник расшифрует наше
              // следующее (переотправленное) сообщение по новому pre-key.
              await _publishBundle(force: true);
              ws.sendKeyRequest(to: from);
              ref.read(securityNoticeProvider.notifier).mark(chatId);
              _log(
                'SESSION RESET requested from=$from chat=$chatId '
                '(invalidMessage/MAC)',
              );
            } catch (e2) {
              _log('session reset failed from=$from: ${e2.runtimeType}');
            }
          }
          // В 1:1 нет сессии с отправителем: собеседник переустановил
          // приложение/очистил БД и пишет по старой сессии. Сбрасывать нам
          // нечего, но просим его пересоздать сессию и публикуем свой свежий
          // bundle — иначе он возьмёт наш израсходованный pre-key.
          if (!isGroup &&
              e is LibSignalException &&
              e.code == LibSignalErrorCode.sessionNotFound) {
            try {
              await _publishBundle(force: true);
              ws.sendKeyRequest(to: from);
              _log('KEY REQUEST on sessionNotFound from=$from chat=$chatId');
            } catch (e2) {
              _log(
                'sessionNotFound recovery failed from=$from: '
                '${e2.runtimeType}',
              );
            }
          }
          // Группа: MAC fail при расшифровке группового сообщения означает,
          // что sender key отправителя не сходится (например, отправитель
          // пересоздал свой ключ). Сбрасываем СВОЙ sender key (пересоздастся
          // при следующей отправке) и просим отправителя переслать SKDM
          // (key_request). Сообщение останется pending_key до прихода SKDM.
          if (isGroup &&
              e is LibSignalException &&
              e.code == LibSignalErrorCode.invalidMessage) {
            try {
              await signal.resetSenderKey(chatId);
              _requestKeys(chatId, from);
              _log(
                'GROUP SENDER KEY RESET requested from=$from chat=$chatId '
                '(invalidMessage/MAC)',
              );
            } catch (e2) {
              _log(
                'group sender key reset failed from=$from: ${e2.runtimeType}',
              );
            }
          }
        }
      }
    }
    final serverTs = (frame['server_ts'] as int?) ?? 0;
    final replyTo = frame['reply_to'];
    final replyToJson = replyTo != null ? jsonEncode(replyTo) : null;
    final forwardedFrom = frame['forwarded_from'];
    final forwardedFromJson = forwardedFrom != null
        ? jsonEncode(forwardedFrom)
        : null;
    final media = frame['media'];
    _log('MSG media=${media != null}');
    final mediaJson = media != null ? jsonEncode(media) : null;

    final inserted = await db.insertMessageIfAbsent(
      MessagesCompanion.insert(
        chatId: chatId,
        seq: seq,
        clientMsgId: clientMsgId,
        from: from,
        payload: payload,
        enc: Value(storedEnc),
        status: const Value('delivered'),
        clientTs: Value(clientTs),
        serverTs: Value(serverTs),
        replyToJson: Value(replyToJson),
        forwardedFromJson: Value(forwardedFromJson),
        mediaJson: Value(mediaJson),
        mediaStatus: Value(media != null ? 'pending' : 'none'),
      ),
    );
    ws.sendAck(chatId: chatId, seq: seq);
    if (inserted) {
      await db.updateChatLastSeq(chatId, seq);
      // In-app баннер: показываем ТОЛЬКО для нового сообщения и только с
      // расшифрованным текстом (единственная точка расшифровки — здесь).
      // pending_key → «Ожидание ключа…», signal_error → не уведомляем
      // (нечего показать), иначе — текст/тип медиа.
      if (storedEnc == 'pending_key') {
        ref
            .read(notificationProvider.notifier)
            .onDecryptedMessage(chatId: chatId, from: from, pendingKey: true);
      } else if (storedEnc != 'signal_error') {
        final mediaMime = media is Map ? (media['mime'] as String?) : null;
        ref
            .read(notificationProvider.notifier)
            .onDecryptedMessage(
              chatId: chatId,
              from: from,
              text: payload,
              mediaMime: mediaMime,
            );
      }
    }
  }

  /// Ключ локальной БД по текущему выбору на логине (адрес + профиль).
  /// Fallback нужен, если databaseProvider ещё не пересчитался после auth_ok.
  String _dbKeyFor(String clientId) {
    final cfg = ref.read(serverConfigProvider).value ?? ServerConfig.fallback;
    final mode = ref.read(dbProfileModeProvider).value ?? DbProfileMode.common;
    return dbKeyFor(clientId: clientId, mode: mode, server: cfg);
  }

  /// Запоминает clientId для экрана логина (строка «Файл: messenger_…»).
  Future<void> _rememberLastClient(String clientId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await ServerConfigStore(
        prefs,
        slot: kClientSlot,
      ).saveLastClientId(clientId);
      ref.invalidate(lastClientIdProvider);
    } catch (_) {}
  }

  /// Создаёт SignalService напрямую из БД и текущего clientId.
  ///
  /// Не используем signalServiceProvider: он зависит от databaseProvider
  /// через ref.watch и после auth_ok может ещё не пересоздаться (гонка),
  /// из-за чего сообщения, пришедшие сразу после входа, остались бы
  /// нерасшифрованными. Возвращает null, если clientId ещё неизвестен.
  SignalService? _signalFor(AppDatabase db) {
    final clientId = ref.read(clientIdProvider);
    if (clientId == null) return null;
    return SignalService(
      db: db,
      localAddress: ProtocolAddress(name: clientId, deviceId: 1),
      httpBase: ref.read(httpBaseProvider),
    );
  }

  /// true, если чат — группа. Инвариант сервера (hub.isGroup): id группы
  /// всегда начинается с `grp:`, 1:1 — это просто client_id.
  ///
  /// Раньше проверяли `members_json` из локальной записи чата, но кадры могут
  /// прийти раньше, чем `_handleAuthOk` создаст/обновит эту запись (на чистой
  /// БД — когда участник заходит последним и получает историю из офлайн-
  /// очереди). Тогда групповой SenderKey-шифротекст пытались расшифровать как
  /// 1:1, получали sessionNotFound и помечали сообщение `signal_error`, т.е.
  /// теряли его навсегда. Префикс от состояния БД не зависит.
  bool _isGroupChat(String chatId) => chatId.startsWith('grp:');

  /// Повторно расшифровывает сообщения чата, ожидавшие ключ (enc='pending_key').
  ///
  /// Вызывается после обработки SKDM от [from]: sender key отправителя
  /// теперь сохранён, и ранее нерасшифрованные его сообщения можно
  /// прочитать. В группах дополнительно пробуем `signal_error` (например,
  /// кадр был ошибочно принят за 1:1 и помечен как окончательно потерянный
  /// — SKDM даёт второй шанс). Успешно расшифрованные обновляем в БД
  /// (payload + enc='signal'), что автоматически перерисует UI
  /// (watchMessages). Неудачные оставляем как есть — попробуем при следующем
  /// SKDM.
  Future<void> _retryPendingKey(String chatId, String from) async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final signal = _signalFor(db);
    if (signal == null) return;

    final pending = await db.pendingKeyMessages(
      chatId,
      from: from,
      // 1:1-сообщения с signal_error не восстановить (ключи потеряны), а в
      // группе причина могла быть иной — пробуем.
      includeSignalError: _isGroupChat(chatId),
    );
    if (pending.isEmpty) return;
    _log('RETRY pending_key chat=$chatId from=$from count=${pending.length}');

    final remoteAddr = ProtocolAddress(name: from, deviceId: 1);
    var ok = 0;
    for (final m in pending) {
      try {
        final plain = await signal.groupDecrypt(remoteAddr, chatId, m.payload);
        final text = utf8.decode(plain);
        await db.updateMessageDecrypted(chatId, m.seq, text);
        ok++;
        _log('RETRY ok chat=$chatId seq=${m.seq}');
        // Сообщение «ожило» — показываем баннер с расшифрованным текстом.
        ref
            .read(notificationProvider.notifier)
            .onDecryptedMessage(chatId: chatId, from: from, text: text);
      } catch (e) {
        // Всё ещё не расшифровывается — оставляем как есть (pending_key
        // или signal_error): попробуем при следующем SKDM.
        _log('RETRY failed chat=$chatId seq=${m.seq}: ${e.runtimeType}');
      }
    }
    _log('RETRY done chat=$chatId from=$from ok=$ok/${pending.length}');
  }

  Future<void> _handleAck(Map<String, dynamic> frame) async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final chatId = frame['chat_id'] as String;
    final seq = frame['seq'] as int;
    await db.updateMessageStatus(chatId, seq, 'delivered');
  }

  Future<void> _handleRead(Map<String, dynamic> frame) async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final chatId = frame['chat_id'] as String;
    final reader = frame['from'] as String;
    final upTo = frame['up_to'] as int;
    final readTs = (frame['read_ts'] as int?) ?? 0;

    await db.upsertReadHwm(
      ReadHwmCompanion.insert(
        chatId: chatId,
        reader: reader,
        upTo: upTo,
        readTs: Value(readTs),
      ),
    );
    // ✓✓ ставим только на СВОИ сообщения (PROTOCOL.md §6.3).
    final me = ref.read(clientIdProvider);
    if (me != null) {
      await db.markOwnMessagesRead(chatId, me, upTo);
    }
  }

  /// Ответ сервера на наш кадр `read` (PROTOCOL.md §6.2).
  /// `stored`/`delivered` — hwm сохранён, применяем ✓✓.
  /// `degraded` — сервер не сохранил hwm (Redis недоступен): ✓✓ не ставим,
  /// иначе после реконнекта hwm откатится и ✓✓ «пропадут».
  Future<void> _handleReadResult(Map<String, dynamic> frame) async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final chatId = frame['chat_id'] as String;
    final upTo = (frame['up_to'] as int?) ?? 0;
    final status = (frame['status'] as String?) ?? 'degraded';

    if (status == 'degraded') {
      _log('read_result degraded chat=$chatId up_to=$upTo');
      return;
    }

    final me = ref.read(clientIdProvider);
    if (me == null) return;
    await db.markOwnMessagesRead(chatId, me, upTo);
  }

  Future<void> _handleReaction(Map<String, dynamic> frame) async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final chatId = frame['chat_id'] as String;
    final seq = frame['seq'] as int;
    final from = frame['from'] as String;
    final emojiRaw = frame['emoji'];
    final emoji = emojiRaw is String ? emojiRaw : '';

    await db.upsertReaction(
      chatId: chatId,
      seq: seq,
      userId: from,
      emoji: emoji,
    );
  }

  Future<void> _handleMsgResult(Map<String, dynamic> frame) async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final clientMsgId = frame['client_msg_id'] as String;
    final seq = frame['seq'] as int;
    final recipients = frame['recipients'] as List<dynamic>? ?? [];

    String status = 'queued';
    for (final r in recipients) {
      final m = r as Map<String, dynamic>;
      if (m['status'] == 'delivered') {
        status = 'delivered';
        break;
      }
    }

    await db.updateMessageAfterResult(
      clientMsgId: clientMsgId,
      seq: seq,
      status: status,
    );
    await db.removeOutbox(clientMsgId);
  }

  /// Результат отмены недоставленного сообщения (PROTOCOL.md §4.5).
  /// cancelled / not_found — сообщение удаляем локально и из outbox.
  /// already_delivered — сообщение уже ушло получателю, оставляем.
  Future<void> _handleMsgCancelResult(Map<String, dynamic> frame) async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final clientMsgId = frame['client_msg_id'] as String?;
    final status = frame['status'] as String? ?? 'not_found';
    if (clientMsgId == null) return;

    if (status == 'cancelled' || status == 'not_found') {
      await db.deleteMessageByClientMsgId(clientMsgId);
      await db.removeOutbox(clientMsgId);
    }
  }

  /// Кадр `profile` — изменился профиль участника (имя/аватарка).
  Future<void> _handleProfile(Map<String, dynamic> frame) async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final clientId = frame['client_id'] as String?;
    if (clientId == null) return;
    await setProfileVersion(
      db,
      clientId: clientId,
      displayName: (frame['display_name'] as String?) ?? '',
      version: (frame['avatar_version'] as String?) ?? '',
    );
  }

  /// Результат смены своего имени. При успехе сразу обновляем локальный
  /// профиль, чтобы UI показал новое имя, не дожидаясь кадра `profile`.
  Future<void> _handleProfileUpdateResult(Map<String, dynamic> frame) async {
    if ((frame['status'] as String?) != 'ok') return;
    final db = ref.read(databaseProvider);
    final me = ref.read(clientIdProvider);
    if (db == null || me == null) return;
    final name = (frame['display_name'] as String?) ?? '';
    // Версию аватарки не трогаем: кадр несёт только имя.
    final existing = await (db.select(
      db.profiles,
    )..where((t) => t.clientId.equals(me))).getSingleOrNull();
    await db.upsertProfile(
      clientId: me,
      displayName: name,
      avatarVersion: existing?.avatarVersion ?? '',
      lastKnownAvatarVersion: existing?.lastKnownAvatarVersion ?? '',
    );
  }

  /// Кадр `group` — изменилось название/аватарка группы (PROTOCOL.md §4.10).
  /// Пустые поля означают «не менять» — не затираем локальные данные.
  Future<void> _handleGroup(Map<String, dynamic> frame) async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final chatId = frame['chat_id'] as String?;
    if (chatId == null) return;
    final title = frame['title'] as String?;
    final avatarVersion = frame['avatar_version'] as String?;
    await setChatVersion(
      db,
      chatId: chatId,
      title: (title != null && title.isNotEmpty) ? title : null,
      version: avatarVersion,
    );
  }

  /// Результат смены названия/аватарки группы. При успехе сразу обновляем
  /// локальный чат, чтобы UI показал новое название, не дожидаясь кадра
  /// `group` (он тоже придёт — обновление идемпотентно).
  Future<void> _handleGroupUpdateResult(Map<String, dynamic> frame) async {
    if ((frame['status'] as String?) != 'ok') return;
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final chatId = frame['chat_id'] as String?;
    if (chatId == null) return;
    final title = frame['title'] as String?;
    final avatarVersion = frame['avatar_version'] as String?;
    await setChatVersion(
      db,
      chatId: chatId,
      title: (title != null && title.isNotEmpty) ? title : null,
      version: avatarVersion,
    );
  }

  /// Кадр `error` от сервера (PROTOCOL.md §8).
  /// rate_limited — ждём retry_after_ms и повторяем отправку из outbox
  /// (сообщение осталось в outbox, т.к. msg_result не пришёл).
  /// Остальные коды — только логируем: сообщение остаётся в outbox
  /// и уйдёт при следующем resendAll (at-least-once, дедуп по client_msg_id).
  void _handleError(Map<String, dynamic> frame) {
    final code = (frame['code'] as String?) ?? 'unknown';
    final ref_ = frame['ref'] as Map<String, dynamic>?;
    final retryAfterMs = (frame['retry_after_ms'] as int?) ?? 0;
    _log('error code=$code ref=$ref_ retry_after_ms=$retryAfterMs');

    if (code == 'rate_limited') {
      // Небольшой запас сверху, чтобы не попасть в тот же бакет.
      final delay = Duration(milliseconds: retryAfterMs + 100);
      Future.delayed(delay, () {
        if (ref.read(wsClientProvider).isConnected) {
          ref.read(outboxProvider.notifier).resendAll();
        }
      });
    }
  }
}

final authProvider = AsyncNotifierProvider<AuthNotifier, AuthState>(
  AuthNotifier.new,
);

/// Текущий токен авторизации (для HTTP-запросов, например /keys).
/// null — не авторизован.
class AuthTokenNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  void set(String? token) => state = token;
}

final authTokenProvider = NotifierProvider<AuthTokenNotifier, String?>(
  AuthTokenNotifier.new,
);
