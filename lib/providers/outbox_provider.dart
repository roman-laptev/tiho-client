import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:libsignal/libsignal.dart';
import 'package:uuid/uuid.dart';

import '../data/database.dart';
import '../services/signal_service.dart';
import 'auth_provider.dart';
import 'data_providers.dart';
import 'security_notice_provider.dart';
import 'untrusted_provider.dart';

/// Результат подготовки исходящего сообщения к отправке.
/// [payload] — то, что уходит в кадр `msg` (для E2E — шифротекст).
/// [enc] — тип шифрования в кадре (`none` / `signal`).
/// [waitingKeys] — true, если нет сессии и bundle собеседника недоступен:
/// сообщение остаётся в outbox и уйдёт после получения ключей.
class _Prepared {
  _Prepared(
    this.payload,
    this.enc, {
    this.waitingKeys = false,
    this.untrusted = false,
  });
  final String payload;
  final String enc;
  final bool waitingKeys;

  /// true — identity key собеседника изменился (TOFU). Сообщение не
  /// отправляется, пока пользователь не подтвердит новый ключ.
  final bool untrusted;
}

/// Диагностический лог только в debug-сборке (как в auth_provider):
/// в лог попадают ТОЛЬКО метаданные (участник, маркер payload), без
/// текста сообщений и без ключей.
void _log(String message) {
  if (kDebugMode) debugPrint(message);
}

/// Бот (DeepSeek) работает без персистентности: при каждом перезапуске
/// генерирует новые ключи. Спрашивать пользователя про смену его identity
/// key бессмысленно (это не человек и не компрометация), а молчаливый сбой
/// SKDM/1:1 навсегда ломает переписку с ботом. Поэтому для бота новый ключ
/// принимаем автоматически; для людей TOFU-диалог остаётся.
bool _isBotId(String id) => id.toLowerCase() == 'deepseek';

/// Hex-маркер типа сообщения из payload (`0x03` PreKey / `0x02` Signal).
/// Нужен для диагностики: после сброса сессии SKDM обязан уходить как
/// PreKey (0x03), иначе бот с потерянными ключами его не расшифрует.
String _markerOf(String payload) {
  try {
    final raw = base64Decode(payload);
    if (raw.isEmpty) return '??';
    return raw[0].toRadixString(16).padLeft(2, '0');
  } catch (_) {
    return '??';
  }
}

class OutboxNotifier extends Notifier<void> {
  /// Ключи вида `<chatId>|<member>`: свой sender key уже создан и SKDM
  /// доставлен (или поставлен в персональную очередь сервера) ЭТОМУ участнику.
  ///
  /// Отметка именно по участнику, а не по чату: SKDM шифруется 1:1 под
  /// конкретного получателя, поэтому новому участнику группы ключ нужно
  /// дослать, не пересылая его остальным. Ключ в памяти: после рестарта
  /// приложения разошлём SKDM заново — это безопасно (получатели применяют
  /// закэшированный SKDM counter=0 идемпотентно).
  final Set<String> _skdmSent = <String>{};

  /// Время последней неудачной попытки отдать SKDM участнику (нет сессии и
  /// bundle): троттлинг `key_request`, чтобы не дёргать сеть на каждое
  /// сообщение в группу, где кто-то ещё не опубликовал ключи.
  final Map<String, DateTime> _skdmRetryAt = <String, DateTime>{};

  /// Минимальный интервал повторного `key_request` для SKDM.
  static const Duration _skdmRetryInterval = Duration(seconds: 30);

  @override
  void build() {}

  /// Сбрасывает отметки «SKDM разослан» для всех чатов и участников.
  ///
  /// Нужен при получении `key_request` от собеседника, потерявшего ключи
  /// (например, рестарт бота), и при смене identity: мы снимаем отметки и
  /// пересылаем закэшированный SKDM (counter=0) тем, кому он нужен.
  void resetSkdmSent() {
    _skdmSent.clear();
    _skdmRetryAt.clear();
  }

  Future<void> send({
    required String chatId,
    required String payload,
    Map<String, dynamic>? replyTo,
    Map<String, dynamic>? forwardedFrom,
    Map<String, dynamic>? media,
    String? mediaLocalPath,
  }) async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final ws = ref.read(wsClientProvider);
    final clientMsgId = const Uuid().v4();
    final clientTs = DateTime.now().millisecondsSinceEpoch;
    final myId = _myClientId();
    if (myId.isEmpty) {
      // client_id ещё не известен (auth_ok не обработан): не создаём запись
      // с from=''. Такую запись нечем исправить (эхо отправителю сервер не
      // шлёт, msg_result меняет только seq/status), и она навсегда осталась
      // бы в чате «входящей» без имени.
      _log('send skipped: myId is empty chat=$chatId');
      return;
    }
    final replyToJson = replyTo != null ? jsonEncode(replyTo) : null;
    final forwardedJson = forwardedFrom != null
        ? jsonEncode(forwardedFrom)
        : null;
    final mediaJson = media != null ? jsonEncode(media) : null;

    final tempSeq = -DateTime.now().microsecondsSinceEpoch;

    // В БД храним открытый текст (для поиска/превью). Тип шифрования
    // фиксируем в поле enc: signal — 1:1 с E2E, none — группы/служебные.
    final isE2E = await _isE2EChat(chatId);

    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            chatId: chatId,
            seq: tempSeq,
            clientMsgId: clientMsgId,
            from: myId,
            payload: payload,
            enc: Value(isE2E ? kEncSignal : kEncNone),
            status: const Value('pending'),
            clientTs: Value(clientTs),
            replyToJson: Value(replyToJson),
            forwardedFromJson: Value(forwardedJson),
            mediaJson: Value(mediaJson),
            mediaLocalPath: Value(mediaLocalPath),
            mediaStatus: Value(media != null ? 'downloaded' : 'none'),
          ),
        );

    // В outbox храним открытый текст: шифруем в момент отправки
    // (сессия может появиться позже, если сейчас ждём ключи).
    await db.enqueueOutbox(
      OutboxCompanion.insert(
        clientMsgId: clientMsgId,
        chatId: chatId,
        payload: payload,
        clientTs: clientTs,
        replyToJson: Value(replyToJson),
        forwardedFromJson: Value(forwardedJson),
        mediaJson: Value(mediaJson),
        mediaLocalPath: Value(mediaLocalPath),
      ),
    );

    final prepared = await _prepare(chatId, payload);
    if (prepared.waitingKeys) {
      // Нет ключей собеседника — оставляем в outbox, помечаем статус.
      await db.updateMessageStatusByClientMsgId(clientMsgId, 'waiting_keys');
      return;
    }
    if (prepared.untrusted) {
      // Ключ собеседника изменился — ждём подтверждения пользователя.
      await db.updateMessageStatusByClientMsgId(
        clientMsgId,
        'untrusted_identity',
      );
      // Помечаем собеседника: UI покажет диалог TOFU (fingerprint
      // подтянется в диалоге заново).
      final opp = await _opponentId(chatId);
      if (opp != null) {
        ref.read(pendingUntrustedProvider.notifier).mark(opp, '');
      }
      return;
    }

    final ok = ws.sendMsg(
      chatId: chatId,
      clientMsgId: clientMsgId,
      payload: prepared.payload,
      enc: prepared.enc,
      replyTo: replyTo,
      forwardedFrom: forwardedFrom,
      media: media,
    );
    if (!ok) {
      await db.updateMessageStatusByClientMsgId(clientMsgId, 'queued');
    }
  }

  /// Отмена недоставленного сообщения (PROTOCOL.md §4.5).
  ///
  /// Если сообщение ещё не ушло на сервер (WS недоступен) — удаляем
  /// локально без запроса. Иначе шлём msg_cancel; удаление произойдёт
  /// по кадру msg_cancel_result (cancelled / not_found).
  Future<void> cancel({
    required String chatId,
    required String clientMsgId,
  }) async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final ws = ref.read(wsClientProvider);

    final ok = ws.sendMsgCancel(chatId: chatId, clientMsgId: clientMsgId);
    if (!ok) {
      // На сервер сообщение не попадало — чистим локально.
      await db.deleteMessageByClientMsgId(clientMsgId);
      await db.removeOutbox(clientMsgId);
    }
  }

  Future<void> resendAll() async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final ws = ref.read(wsClientProvider);
    if (!ws.isConnected) return;

    final pending = await db.pendingOutbox();
    for (final row in pending) {
      Map<String, dynamic>? replyTo;
      if (row.replyToJson != null) {
        try {
          replyTo = jsonDecode(row.replyToJson!) as Map<String, dynamic>;
        } catch (_) {}
      }
      Map<String, dynamic>? forwardedFrom;
      if (row.forwardedFromJson != null) {
        try {
          forwardedFrom =
              jsonDecode(row.forwardedFromJson!) as Map<String, dynamic>;
        } catch (_) {}
      }
      Map<String, dynamic>? media;
      if (row.mediaJson != null) {
        try {
          media = jsonDecode(row.mediaJson!) as Map<String, dynamic>;
        } catch (_) {}
      }

      // Шифруем в момент отправки (в outbox лежит открытый текст).
      final prepared = await _prepare(row.chatId, row.payload);
      if (prepared.waitingKeys) {
        // Ключей всё ещё нет — оставляем в outbox, попробуем позже.
        await db.updateMessageStatusByClientMsgId(
          row.clientMsgId,
          'waiting_keys',
        );
        continue;
      }
      if (prepared.untrusted) {
        // Ключ изменился — ждём подтверждения, не отправляем.
        await db.updateMessageStatusByClientMsgId(
          row.clientMsgId,
          'untrusted_identity',
        );
        final opp = await _opponentId(row.chatId);
        if (opp != null) {
          ref.read(pendingUntrustedProvider.notifier).mark(opp, '');
        }
        continue;
      }

      final ok = ws.sendMsg(
        chatId: row.chatId,
        clientMsgId: row.clientMsgId,
        payload: prepared.payload,
        enc: prepared.enc,
        replyTo: replyTo,
        forwardedFrom: forwardedFrom,
        media: media,
      );
      if (!ok) break;
      await db.incrementAttempts(row.clientMsgId);
    }
  }

  /// Готовит payload к отправке: для 1:1 — шифрует (E2E), для групп —
  /// шифрует через GroupCipher (Sender Key). Если сессии нет и bundle
  /// недоступен — просит ключи у собеседника и возвращает waitingKeys=true.
  Future<_Prepared> _prepare(String chatId, String plaintext) async {
    final signal = ref.read(signalServiceProvider);
    if (signal == null) return _Prepared(plaintext, kEncNone);

    final opponent = await _opponentId(chatId);
    if (opponent == null) {
      // Группа — шифруем через Sender Key (per-sender).
      return _prepareGroup(chatId, plaintext);
    }

    final remote = ProtocolAddress(name: opponent, deviceId: 1);
    final hasSession = await signal.hasSession(remote);

    PreKeyBundle? bundle;
    if (!hasSession) {
      final token = _token();
      if (token != null) {
        bundle = await signal.fetchBundle(token: token, userId: opponent);
      }
      if (bundle == null) {
        // Ключей нет — просим собеседника опубликовать bundle.
        ref.read(wsClientProvider).sendKeyRequest(to: opponent);
        return _Prepared(plaintext, kEncSignal, waitingKeys: true);
      }
    }

    try {
      final cipher = await signal.encryptToPayload(
        remote,
        Uint8List.fromList(utf8.encode(plaintext)),
        remoteBundle: bundle,
      );
      _log('1:1 to=$opponent marker=0x${_markerOf(cipher)}');
      return _Prepared(cipher, kEncSignal);
    } on UntrustedIdentityError {
      // Ключ собеседника изменился (переустановка приложения, очистка БД;
      // у бота — рестарт без персистентности). Гибрид-TOFU: принимаем новый
      // ключ автоматически и сразу повторяем — иначе 1:1 навсегда зависает
      // в untrusted_identity. Раньше так делали только для бота, поэтому
      // после переустановки человека отправка не работала НИКОГДА.
      // Пользователь увидит жёлтый баннер в чате.
      final token = _token();
      if (token != null) {
        try {
          final accepted = await signal.acceptNewIdentity(
            token: token,
            remoteAddress: remote,
          );
          if (accepted) {
            final fresh = await signal.fetchBundle(
              token: token,
              userId: opponent,
            );
            final cipher = await signal.encryptToPayload(
              remote,
              Uint8List.fromList(utf8.encode(plaintext)),
              remoteBundle: fresh,
            );
            ref.read(securityNoticeProvider.notifier).mark(chatId);
            final reason = _isBotId(opponent) ? 'bot restart' : 'переустановка';
            _log(
              '1:1 identity accepted to=$opponent ($reason) '
              'marker=0x${_markerOf(cipher)}',
            );
            return _Prepared(cipher, kEncSignal);
          }
        } catch (_) {
          // Не получилось — сообщение останется в outbox до следующей попытки.
        }
      }
      // Ключ собеседника изменился — блокируем отправку до подтверждения.
      return _Prepared(plaintext, kEncSignal, untrusted: true);
    } catch (_) {
      // Шифрование не удалось — не отправляем открытым текстом в 1:1,
      // оставляем в outbox до следующей попытки.
      return _Prepared(plaintext, kEncSignal, waitingKeys: true);
    }
  }

  /// Готовит групповое сообщение: шифрует через Sender Key.
  ///
  /// SKDM (Sender Key Distribution Message) — это данные, а не эфемерный
  /// сигнал: он уходит адресно каждому участнику, которому ещё не отправлен,
  /// и сервер ставит его в персональную очередь офлайн-получателя. Поэтому
  /// участник, зашедший позже (или очистивший БД), получает ключ при
  /// подключении и читает историю. `createDistributionMessage` в libsignal не
  /// ротирует существующий ключ, а `createSkdm` отдаёт закэшированный
  /// counter=0, поэтому повторная рассылка безопасна и идемпотентна.
  ///
  /// SKDM уходит синхронно ДО текста, чтобы сервер присвоил ему меньший seq
  /// и получатель обработал ключ раньше сообщения. Если ключей участника ещё
  /// нет (он не публиковал bundle) — отправка не блокируется: он получит
  /// сообщение как enc='pending_key' и расшифрует его, когда дойдёт SKDM.
  Future<_Prepared> _prepareGroup(String chatId, String plaintext) async {
    final signal = ref.read(signalServiceProvider);
    if (signal == null) return _Prepared(plaintext, kEncNone);

    // distributionId группы = chat_id (детерминированно у всех участников).
    final distributionId = chatId;

    // ⚠️ ПОРЯДОК КРИТИЧЕН: SKDM ОБЯЗАН уйти ДО шифротекста сообщения.
    // _broadcastSkdm синхронно (await) отправляет SKDM участникам
    // через ws.sendMsg ДО того, как мы вернём зашифрованный текст в send().
    // Сервер присваивает seq в порядке поступления кадров, поэтому SKDM
    // получит меньший seq и получатель обработает ключ раньше сообщения.
    // НЕ выносить рассылку SKDM в фон (unawaited) и НЕ менять порядок:
    // иначе получатель увидит сообщение без ключа (enc='pending_key') и
    // сможет прочитать его только после повторной расшифровки по SKDM.
    await _broadcastSkdm(chatId, distributionId);

    try {
      final cipher = await signal.groupEncrypt(
        distributionId,
        Uint8List.fromList(utf8.encode(plaintext)),
      );
      return _Prepared(cipher, kEncSignal);
    } catch (_) {
      // Шифрование не удалось — оставляем в outbox до следующей попытки.
      return _Prepared(plaintext, kEncSignal, waitingKeys: true);
    }
  }

  /// Создаёт свой sender key для группы и рассылает SKDM адресно: каждому
  /// участнику уходит отдельный кадр `enc=skdm` с полем `to` (сервер
  /// доставляет его только адресату, а офлайн-участнику кладёт в его
  /// персональную очередь). SKDM — персональный шифротекст (1:1 под
  /// получателя), поэтому широковещательная рассылка недопустима: остальные
  /// получали бы нерасшифровываемые кадры и просили ключи.
  ///
  /// [only] — адресно переслать только этим участникам (ответ на
  /// `key_request`). Иначе рассылка идёт всем, кому SKDM ещё не отправлен
  /// (отметка `_skdmSent` хранится по паре чат+участник).
  ///
  /// Возвращает true, если SKDM удалось отправить всем нужным участникам.
  /// Офлайн-участник не блокирует отправку: сервер ставит кадр в его очередь,
  /// поэтому «отправлено» здесь = «доставлено или в очереди».
  Future<bool> _broadcastSkdm(
    String chatId,
    String distributionId, {
    Iterable<String>? only,
  }) async {
    final signal = ref.read(signalServiceProvider);
    final db = ref.read(databaseProvider);
    if (signal == null || db == null) return false;

    final chat = await db.getChat(chatId);
    if (chat == null) return false;
    final me = _myClientId();
    var members = chat.membersJson
        .split(',')
        .where((p) => p.isNotEmpty && p != me)
        .toList();
    if (only != null) {
      final allowed = only.toSet();
      members = members.where(allowed.contains).toList();
    }
    if (members.isEmpty) return true;

    // Свой sender key мог быть сброшен локально (например, MAC-fail в
    // группе → resetSenderKey). Тогда отметки «SKDM отправлен» недействительны:
    // следующий ключ будет новым, и его нужно разослать заново. Без сброса
    // отметок groupEncrypt упал бы (ключа нет), а SKDM никто бы не получил.
    if (!await signal.hasOwnSenderKey(chatId)) {
      _skdmSent.removeWhere((k) => k.startsWith('$chatId|'));
    }

    final ws = ref.read(wsClientProvider);
    final token = _token();
    var allDelivered = true;
    Uint8List? skdm;
    String? skdmB64;

    for (final member in members) {
      final key = _skdmKey(chatId, member);
      // Этому участнику SKDM уже отправлен — не спамим.
      if (_skdmSent.contains(key)) continue;

      // Генерируем (или берём из кэша counter=0) SKDM один раз на всю рассылку.
      skdm ??= await signal.createSkdm(distributionId);
      skdmB64 ??= base64Encode(skdm);

      final payload = await _encryptSkdmFor(
        signal,
        token,
        member,
        skdmB64,
        chatId: chatId,
      );
      if (payload == null) {
        // Нет сессии/ключей и авто-принятие не помогло — просим bundle,
        // SKDM дошлём позже (после bundle или следующего key_request).
        // Троттлинг: иначе на каждое сообщение уходил бы новый key_request.
        allDelivered = false;
        final now = DateTime.now();
        final last = _skdmRetryAt[key];
        if (last == null || now.difference(last) >= _skdmRetryInterval) {
          _skdmRetryAt[key] = now;
          ws.sendKeyRequest(to: member);
          _log('SKDM no keys to=$member chat=$chatId (key_request)');
        }
        continue;
      }
      // Диагностика: 0x03 (PreKey) — сессия устанавливается заново;
      // 0x02 (Signal) — используется старая сессия. После key_request нам
      // нужен именно 0x03, иначе получатель с потерянными ключами не
      // расшифрует SKDM.
      _log('SKDM to=$member chat=$chatId marker=0x${_markerOf(payload)}');
      final ok = ws.sendMsg(
        chatId: chatId,
        clientMsgId: const Uuid().v4(),
        payload: payload,
        enc: kEncSkdm,
        // Адресная доставка: кадр получит только этот участник.
        to: member,
      );
      if (!ok) {
        allDelivered = false;
        continue;
      }
      // Сервер принял кадр: онлайн — доставлено, офлайн — в персональной
      // очереди (сервер буферизует `msg` для каждого получателя).
      _skdmSent.add(key);
      _skdmRetryAt.remove(key);
    }
    return allDelivered;
  }

  /// Ключ отметки «SKDM отправлен участнику [member] в чате [chatId]».
  static String _skdmKey(String chatId, String member) => '$chatId|$member';

  /// Шифрует SKDM для участника [member] по его 1:1 сессии.
  ///
  /// Возвращает payload (base64 с маркером типа) или null, если доставить
  /// нельзя: нет сессии и bundle недоступен.
  ///
  /// При `UntrustedIdentityError` новый identity key собеседника принимается
  /// автоматически (гибрид-TOFU) с баннером в чате [chatId] — для ЛЮБОГО
  /// участника, не только для бота. Иначе участник, переустановивший
  /// приложение (или очистивший БД), навсегда оставался без SKDM:
  /// `processPreKeyBundle` падал на его новом ключе, кадр не уходил вообще,
  /// и клиенты бесконечно обменивались `key_request` («SKDM no keys»).
  Future<String?> _encryptSkdmFor(
    SignalService signal,
    String? token,
    String member,
    String skdmB64, {
    String? chatId,
  }) async {
    final remote = ProtocolAddress(name: member, deviceId: 1);
    final plaintext = Uint8List.fromList(utf8.encode(skdmB64));

    Future<String?> attempt() async {
      PreKeyBundle? bundle;
      if (!await signal.hasSession(remote)) {
        if (token == null) return null;
        bundle = await signal.fetchBundle(token: token, userId: member);
        if (bundle == null) return null;
      }
      return signal.encryptToPayload(remote, plaintext, remoteBundle: bundle);
    }

    try {
      return await attempt();
    } on UntrustedIdentityError {
      if (token == null) {
        _log('SKDM untrusted identity to=$member (нет токена)');
        return null;
      }
      try {
        final accepted = await signal.acceptNewIdentity(
          token: token,
          remoteAddress: remote,
        );
        if (!accepted) {
          _log('SKDM identity accept failed to=$member');
          return null;
        }
        if (chatId != null) {
          ref.read(securityNoticeProvider.notifier).mark(chatId);
        }
        final reason = _isBotId(member) ? 'bot restart' : 'переустановка';
        _log('SKDM identity accepted to=$member chat=$chatId ($reason)');
        // После trustIdentity сессия удалена — attempt() выполнит X3DH
        // по свежему bundle и вернёт PreKeySignalMessage (0x03).
        return await attempt();
      } catch (_) {
        return null;
      }
    } catch (_) {
      return null;
    }
  }

  /// Пересылает SKDM участнику [member] по всем группам, где он состоит.
  ///
  /// Вызывается по `key_request`: собеседник потерял ключи (очистка БД,
  /// переустановка, рестарт бота). Слать нужно ТОЛЬКО запросившему —
  /// остальные участники свои копии не теряли. Полагаться на [resendAll]
  /// нельзя: если outbox пуст, он ничего не отправит, и запросивший останется
  /// без ключа до следующего сообщения.
  ///
  /// Пересылается закэшированный SKDM (counter=0): только он позволяет
  /// прочитать и новые, и уже накопленные (`pending_key`) сообщения. Сессия
  /// с запросившим к этому моменту уже сброшена, поэтому SKDM уходит
  /// PreKey-сообщением (0x03).
  Future<void> sendSkdmTo(String member) async {
    final db = ref.read(databaseProvider);
    if (db == null) return;
    final ws = ref.read(wsClientProvider);
    if (!ws.isConnected) return;
    final me = _myClientId();
    final chats = await db.allChats();
    for (final chat in chats) {
      final members = chat.membersJson
          .split(',')
          .where((p) => p.isNotEmpty)
          .toList();
      if (members.length <= 2) continue; // 1:1 — не группа
      if (!members.contains(me) || !members.contains(member)) continue;
      // Снимаем отметку, иначе _broadcastSkdm решит «уже отправлено».
      _skdmSent.remove(_skdmKey(chat.chatId, member));
      final delivered = await _broadcastSkdm(
        chat.chatId,
        chat.chatId,
        only: [member],
      );
      _log('SKDM resend chat=${chat.chatId} to=$member delivered=$delivered');
    }
  }

  /// true, если чат 1:1 (ровно 2 участника) — для него включаем E2E.
  Future<bool> _isE2EChat(String chatId) async {
    final opponent = await _opponentId(chatId);
    return opponent != null;
  }

  /// Собеседник в 1:1-чате (единственный участник, кроме меня).
  /// null — если это группа или собеседника определить не удалось.
  Future<String?> _opponentId(String chatId) async {
    final db = ref.read(databaseProvider);
    if (db == null) return null;
    final chat = await db.getChat(chatId);
    if (chat == null) return null;
    final members = chat.membersJson
        .split(',')
        .where((p) => p.isNotEmpty)
        .toList();
    if (members.length != 2) return null; // группа
    final me = _myClientId();
    for (final m in members) {
      if (m != me) return m;
    }
    return null;
  }

  String? _token() {
    // Токен нужен для HTTP /keys. Берём из auth-нотифаера через рефлексию
    // состояния: он хранится в secure storage, но для запроса достаточно
    // того, что мы уже авторизованы (WS подключён).
    return ref.read(authTokenProvider);
  }

  /// Свой client_id для локальных записей и E2E-адресации.
  ///
  /// Основной источник — [clientIdProvider]: он выставляется в начале
  /// обработки `auth_ok` и НЕ сбрасывается при обрыве связи, вытеснении
  /// (4409) или ошибке auth. `authProvider.value` в этих состояниях
  /// (AsyncLoading/AsyncError/AuthSuperseded) уже не `AuthAuthenticated`
  /// и раньше давал '', из-за чего сообщение сохранялось с `from = ''` и
  /// показывалось в чате как входящее без имени (слева, «, дата»).
  /// Фолбэк на authProvider — только пока clientId ещё не установлен.
  String _myClientId() {
    final clientId = ref.read(clientIdProvider);
    if (clientId != null && clientId.isNotEmpty) return clientId;
    final auth = ref.read(authProvider);
    return switch (auth.value) {
      AuthAuthenticated(:final clientId) => clientId,
      _ => '',
    };
  }
}

final outboxProvider = NotifierProvider<OutboxNotifier, void>(
  OutboxNotifier.new,
);
