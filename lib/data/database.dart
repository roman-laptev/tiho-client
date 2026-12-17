import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../services/server_config.dart';

import 'db_crypto.dart';

part 'database.g.dart';

class Chats extends Table {
  TextColumn get chatId => text()();
  TextColumn get membersJson => text()();
  IntColumn get lastSeq => integer().withDefault(const Constant(0))();
  // Название группы (для 1:1 пусто) — из auth_ok.chats[].title и кадра group.
  TextColumn get title => text().withDefault(const Constant(''))();
  // Версия аватарки группы (sha256) — из auth_ok.chats[].avatar_version.
  TextColumn get avatarVersion => text().withDefault(const Constant(''))();
  // Последняя непустая версия аватарки группы. Нужна как fallback, когда
  // сервер прислал пустую версию (потеря данных): показываем старую картинку
  // из кэша вместо заглушки. Пустая версия с сервера это поле НЕ затирает.
  TextColumn get lastKnownAvatarVersion =>
      text().withDefault(const Constant(''))();

  @override
  Set<Column> get primaryKey => {chatId};
}

class Messages extends Table {
  TextColumn get chatId => text()();
  IntColumn get seq => integer()();
  TextColumn get clientMsgId => text()();
  TextColumn get from => text()();
  TextColumn get payload => text()();
  TextColumn get enc => text().withDefault(const Constant('none'))();
  TextColumn get status => text().withDefault(const Constant('pending'))();
  IntColumn get clientTs => integer().withDefault(const Constant(0))();
  IntColumn get serverTs => integer().withDefault(const Constant(0))();
  TextColumn get replyToJson => text().nullable()();
  TextColumn get forwardedFromJson => text().nullable()();
  TextColumn get mediaJson => text().nullable()();
  TextColumn get mediaLocalPath => text().nullable()();
  TextColumn get mediaStatus => text().withDefault(const Constant('none'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {chatId, seq};
}

class Outbox extends Table {
  TextColumn get clientMsgId => text()();
  TextColumn get chatId => text()();
  TextColumn get payload => text()();
  IntColumn get clientTs => integer()();
  TextColumn get replyToJson => text().nullable()();
  TextColumn get forwardedFromJson => text().nullable()();
  TextColumn get mediaJson => text().nullable()();
  TextColumn get mediaLocalPath => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  IntColumn get attempts => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {clientMsgId};
}

class ReadHwm extends Table {
  TextColumn get chatId => text()();
  TextColumn get reader => text()();
  IntColumn get upTo => integer()();
  IntColumn get readTs => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {chatId, reader};
}

class Reactions extends Table {
  TextColumn get chatId => text()();
  IntColumn get seq => integer()();
  TextColumn get userId => text()();
  TextColumn get emoji => text()();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {chatId, seq, userId};
}

/// Профили пользователей (имя + версия аватарки).
/// Источник — сервер: `auth_ok.profiles` и кадр `profile`.
class Profiles extends Table {
  TextColumn get clientId => text()();
  TextColumn get displayName => text().withDefault(const Constant(''))();
  TextColumn get avatarVersion => text().withDefault(const Constant(''))();
  // Последняя непустая версия аватарки (fallback при пустой версии с сервера).
  TextColumn get lastKnownAvatarVersion =>
      text().withDefault(const Constant(''))();

  @override
  Set<Column> get primaryKey => {clientId};
}

// ---------- Signal Protocol (E2E) ----------
// Все поля — сериализованные байты libsignal (serialize()/deserialize()).
// Rust-объекты между вызовами НЕ хранятся (см. PROJECT_ACTIVE, Шаг 2).

/// Своя identity-пара и registrationId (одна запись, id = 1).
/// Имя таблицы с суффиксом Rows, чтобы не конфликтовать с типами libsignal
/// (SignalIdentity, SignalMessage и т.п.) в сгенерированном коде.
class SignalLocalIdentityRows extends Table {
  @override
  String get tableName => 'signal_identity';
  IntColumn get id => integer()();
  BlobColumn get identityKeyPair => blob()();
  IntColumn get registrationId => integer()();

  @override
  Set<Column> get primaryKey => {id};
}

/// Сессии Double Ratchet по адресу `'${name}:${deviceId}'`.
class SignalSessions extends Table {
  TextColumn get address => text()();
  BlobColumn get record => blob()();

  @override
  Set<Column> get primaryKey => {address};
}

/// Одноразовые pre-keys.
class SignalPreKeys extends Table {
  IntColumn get preKeyId => integer()();
  BlobColumn get record => blob()();

  @override
  Set<Column> get primaryKey => {preKeyId};
}

/// Подписанные pre-keys.
class SignalSignedPreKeys extends Table {
  IntColumn get signedPreKeyId => integer()();
  BlobColumn get record => blob()();

  @override
  Set<Column> get primaryKey => {signedPreKeyId};
}

/// Kyber (PQXDH) pre-keys.
///
/// Признака «ключ использован» нет: ключ переиспользуется (last-resort, как
/// в libsignal при исчерпании одноразовых), а защита от replay живёт в
/// [SignalKyberTriples] — учёте троек `(kyber, signed, base)`.
class SignalKyberPreKeys extends Table {
  IntColumn get kyberPreKeyId => integer()();
  BlobColumn get record => blob()();

  @override
  Set<Column> get primaryKey => {kyberPreKeyId};
}

/// Израсходованные PQXDH-соглашения (last-resort Kyber).
///
/// Kyber pre-key из bundle переиспользуется (как last-resort у libsignal),
/// поэтому защита от повторной обработки того же PreKey-сообщения — учёт
/// троек `(kyberPreKeyId, signedPreKeyId, baseKey)`. Это заменяет пометку
/// «ключ использован» в [SignalKyberPreKeys]: она ломала второй X3DH при
/// статичном bundle с сервера.
class SignalKyberTriples extends Table {
  IntColumn get kyberPreKeyId => integer()();
  IntColumn get signedPreKeyId => integer()();
  // Identity-ключ инициатора (baseKey) — сырые байты PublicKey.
  BlobColumn get baseKey => blob()();

  @override
  Set<Column> get primaryKey => {kyberPreKeyId, signedPreKeyId, baseKey};
}

/// Публичные identity-ключи собеседников (TOFU).
class SignalIdentities extends Table {
  TextColumn get address => text()();
  BlobColumn get identityKey => blob()();

  @override
  Set<Column> get primaryKey => {address};
}

/// Sender keys для групп (SenderKeyStore).
class SignalSenderKeys extends Table {
  TextColumn get sender => text()();
  IntColumn get deviceId => integer()();
  TextColumn get distributionId => text()();
  BlobColumn get record => blob()();

  @override
  Set<Column> get primaryKey => {sender, deviceId, distributionId};
}

/// Кэш СВОЕГО SKDM (Sender Key Distribution Message) для группы.
///
/// `createDistributionMessage` в libsignal НЕ идемпотентен: после шифрования
/// он возвращает SKDM с уже продвинутым counter, и получатель не сможет
/// расшифровать более ранние сообщения. Поэтому исходный SKDM (counter=0)
/// сохраняем при создании ключа и переиспользуем при повторной рассылке
/// (офлайн-участникам, зашедшим позже и т.п.).
class SignalSkdmCache extends Table {
  TextColumn get distributionId => text()();
  BlobColumn get skdm => blob()();

  @override
  Set<Column> get primaryKey => {distributionId};
}

@DriftDatabase(
  tables: [
    Chats,
    Messages,
    Outbox,
    ReadHwm,
    Reactions,
    Profiles,
    SignalLocalIdentityRows,
    SignalSessions,
    SignalPreKeys,
    SignalSignedPreKeys,
    SignalKyberPreKeys,
    SignalKyberTriples,
    SignalIdentities,
    SignalSenderKeys,
    SignalSkdmCache,
  ],
)
class AppDatabase extends _$AppDatabase {
  /// [dbKey] — ключ локальной базы: `clientId` (общий профиль) или
  /// `clientId@host_port` (профиль сервера). Из него строится имя файла
  /// `messenger_<dbKey>.sqlite`.
  AppDatabase(this.dbKey) : super(_openConnection(dbKey));

  /// Конструктор для тестов: внешнее соединение (например, in-memory).
  AppDatabase.forTesting(super.executor) : dbKey = 'test';

  final String dbKey;

  // При смене схемы база пересоздаётся (destructiveFallback): локальные данные
  // не бережём — пользователь просто логинится заново (см. PROJECT_PROTOCOLS).
  @override
  int get schemaVersion => 11;

  @override
  MigrationStrategy get migration => destructiveFallback;

  // ---------- Chats ----------

  /// Один чат по id (или null, если его ещё нет в БД).
  Future<Chat?> getChat(String chatId) {
    return (select(
      chats,
    )..where((t) => t.chatId.equals(chatId))).getSingleOrNull();
  }

  /// Все чаты (для массовых операций, например рассылки SKDM по группам
  /// при получении `key_request`).
  Future<List<Chat>> allChats() => select(chats).get();

  Future<void> upsertChat(
    String chatId,
    List<String> members,
    int lastSeq, {
    String title = '',
    String avatarVersion = '',
    String lastKnownAvatarVersion = '',
  }) {
    return into(chats).insertOnConflictUpdate(
      ChatsCompanion.insert(
        chatId: chatId,
        membersJson: members.join(','),
        lastSeq: Value(lastSeq),
        title: Value(title),
        avatarVersion: Value(avatarVersion),
        lastKnownAvatarVersion: Value(lastKnownAvatarVersion),
      ),
    );
  }

  /// Обновляет название и/или версию аватарки группы (кадр `group`).
  /// Пустая строка означает «не менять» — чтобы не затирать данные.
  Future<void> updateChatMeta(
    String chatId, {
    String? title,
    String? avatarVersion,
    String? lastKnownAvatarVersion,
  }) {
    final companion = ChatsCompanion(
      title: title == null ? const Value.absent() : Value(title),
      avatarVersion: avatarVersion == null
          ? const Value.absent()
          : Value(avatarVersion),
      lastKnownAvatarVersion: lastKnownAvatarVersion == null
          ? const Value.absent()
          : Value(lastKnownAvatarVersion),
    );
    return (update(
      chats,
    )..where((t) => t.chatId.equals(chatId))).write(companion);
  }

  Future<void> updateChatLastSeq(String chatId, int lastSeq) {
    return (update(chats)..where((t) => t.chatId.equals(chatId))).write(
      ChatsCompanion(lastSeq: Value(lastSeq)),
    );
  }

  /// Список чатов, отсортированный по времени последнего сообщения
  /// (свежие сверху). Время берём по serverTs, если он есть, иначе clientTs.
  /// Чаты без сообщений оказываются в конце (NULL при DESC).
  Stream<List<Chat>> watchChats() {
    // Время последнего сообщения: serverTs, при нуле — clientTs.
    final lastTs = coalesce<int>([messages.serverTs, messages.clientTs]).max();
    final query =
        select(chats).join([
            leftOuterJoin(messages, messages.chatId.equalsExp(chats.chatId)),
          ])
          ..groupBy([chats.chatId])
          ..orderBy([
            OrderingTerm.desc(lastTs),
            OrderingTerm.asc(chats.chatId),
          ]);
    return query.watch().map(
      (rows) => rows.map((r) => r.readTable(chats)).toList(),
    );
  }

  // ---------- Messages ----------

  Future<bool> insertMessageIfAbsent(MessagesCompanion msg) async {
    final rows = await into(
      messages,
    ).insert(msg, mode: InsertMode.insertOrIgnore);
    return rows > 0;
  }

  Stream<List<Message>> watchMessages(String chatId) {
    return (select(messages)
          ..where((t) => t.chatId.equals(chatId))
          ..orderBy([
            (t) => OrderingTerm.asc(t.clientTs),
            (t) => OrderingTerm.asc(t.seq),
          ]))
        .watch();
  }

  Stream<Map<String, Message>> watchLastMessages() {
    final query = select(messages)
      ..orderBy([
        (t) => OrderingTerm.desc(t.clientTs),
        (t) => OrderingTerm.desc(t.seq),
      ]);
    return query.watch().map((all) {
      final out = <String, Message>{};
      for (final m in all) {
        out.putIfAbsent(m.chatId, () => m);
      }
      return out;
    });
  }

  Future<void> updateMessageStatus(String chatId, int seq, String status) {
    return (update(messages)
          ..where((t) => t.chatId.equals(chatId) & t.seq.equals(seq)))
        .write(MessagesCompanion(status: Value(status)));
  }

  /// Входящие сообщения чата, ожидающие ключ (enc='pending_key').
  ///
  /// Используется при получении SKDM: после сохранения sender key мы
  /// повторно пытаемся расшифровать ранее нерасшифрованные сообщения
  /// этого отправителя. [from] — фильтр по отправителю (null — все).
  ///
  /// [includeSignalError] добавляет уже помеченные как окончательно
  /// нерасшифрованные (`signal_error`): в группе причина могла быть не в
  /// потерянных ключах отправителя, а в сбое детекции/сессии, и пришедший
  /// SKDM даёт шанс прочитать их (см. _retryPendingKey в auth_provider).
  Future<List<Message>> pendingKeyMessages(
    String chatId, {
    String? from,
    bool includeSignalError = false,
  }) {
    final encs = includeSignalError
        ? const ['pending_key', 'signal_error']
        : const ['pending_key'];
    final q = select(messages)
      ..where((t) => t.chatId.equals(chatId) & t.enc.isIn(encs));
    if (from != null) {
      q.where((t) => t.from.equals(from));
    }
    q.orderBy([(t) => OrderingTerm.asc(t.seq)]);
    return q.get();
  }

  /// Помечает нерасшифрованные сообщения от [from] как окончательно
  /// потерянные (enc='signal_error').
  ///
  /// Нужно, когда ключи собеседника потеряны безвозвратно (например,
  /// рестарт бота без персистентности: его sender keys исчезли). Повторная
  /// расшифровка таких сообщений невозможна, а попытки при каждом новом
  /// SKDM только засоряют лог и UI. Историю НЕ удаляем — пользователь
  /// увидит «не удалось прочитать».
  ///
  /// [includeGroups] — трогать ли сообщения групповых чатов (`grp:*`).
  /// По умолчанию НЕТ: в группе кадр восстановим — sender key придёт позже
  /// вместе с SKDM, и `_retryPendingKey` его прочитает. Отметка «потеряно»
  /// убивает сообщение навсегда (именно так терялось ПЕРВОЕ сообщение у
  /// участника с чистой БД, когда собеседник присылал `key_request`).
  /// Включаем только для собеседника без персистентности (бот `deepseek`).
  ///
  /// Возвращает число затронутых сообщений.
  Future<int> markPendingKeyAsLost(String from, {bool includeGroups = false}) {
    final query = update(messages)
      ..where((t) => t.from.equals(from) & t.enc.equals('pending_key'));
    if (!includeGroups) {
      query.where((t) => t.chatId.like('grp:%').not());
    }
    return query.write(const MessagesCompanion(enc: Value('signal_error')));
  }

  /// Заменяет payload сообщения на расшифрованный открытый текст и
  /// помечает его как успешно расшифрованное (enc='signal').
  ///
  /// Нужно для повторной расшифровки «поздних» групповых сообщений после
  /// получения SKDM: сообщение уже лежит в БД с сырым payload и
  /// enc='pending_key', теперь мы его расшифровали.
  Future<void> updateMessageDecrypted(String chatId, int seq, String payload) {
    return (update(
      messages,
    )..where((t) => t.chatId.equals(chatId) & t.seq.equals(seq))).write(
      MessagesCompanion(payload: Value(payload), enc: const Value('signal')),
    );
  }

  Future<void> updateMessageStatusByClientMsgId(
    String clientMsgId,
    String status,
  ) {
    return (update(messages)..where((t) => t.clientMsgId.equals(clientMsgId)))
        .write(MessagesCompanion(status: Value(status)));
  }

  Future<void> updateMessageAfterResult({
    required String clientMsgId,
    required int seq,
    required String status,
  }) async {
    await (update(messages)..where((t) => t.clientMsgId.equals(clientMsgId)))
        .write(MessagesCompanion(seq: Value(seq), status: Value(status)));
  }

  /// Помечает «прочитанными» только СВОИ сообщения (from == me)
  /// с seq <= upTo. Чужие сообщения не трогаем: ✓✓ ставится
  /// только на собственные сообщения (PROTOCOL.md §6.3).
  Future<void> markOwnMessagesRead(String chatId, String me, int upTo) async {
    await (update(messages)..where(
          (t) =>
              t.chatId.equals(chatId) &
              t.from.equals(me) &
              t.seq.isSmallerOrEqualValue(upTo) &
              t.status.isNotValue('read'),
        ))
        .write(const MessagesCompanion(status: Value('read')));
  }

  /// Удаляет сообщение по client_msg_id (отмена недоставленного).
  Future<void> deleteMessageByClientMsgId(String clientMsgId) async {
    await (delete(
      messages,
    )..where((t) => t.clientMsgId.equals(clientMsgId))).go();
  }

  Future<void> clearChatMessages(String chatId) async {
    await (delete(messages)..where((t) => t.chatId.equals(chatId))).go();
    await (delete(outbox)..where((t) => t.chatId.equals(chatId))).go();
    await (delete(reactions)..where((t) => t.chatId.equals(chatId))).go();
  }

  // ---------- История (автоочистка) ----------

  /// Удаляет сообщения старше [cutoffMs] (мс от эпохи).
  ///
  /// Время сообщения — `serverTs`, если он есть, иначе `clientTs`
  /// (недоставленные сообщения серверного времени не имеют).
  /// Вместе с сообщениями удаляются их реакции и записи outbox.
  ///
  /// Возвращает число удалённых сообщений.
  Future<int> deleteMessagesOlderThan(int cutoffMs) async {
    // Сначала запоминаем, что удаляем: реакции и outbox чистим по тем же
    // ключам, чтобы не оставлять «сирот».
    final doomed = await customSelect(
      '''
      SELECT chat_id, seq, client_msg_id
      FROM messages
      WHERE COALESCE(NULLIF(server_ts, 0), client_ts) < ?
      ''',
      variables: [Variable.withInt(cutoffMs)],
      readsFrom: {messages},
    ).get();
    if (doomed.isEmpty) return 0;

    await transaction(() async {
      for (final row in doomed) {
        final chatId = row.read<String>('chat_id');
        final seq = row.read<int>('seq');
        final clientMsgId = row.read<String>('client_msg_id');
        await (delete(
          reactions,
        )..where((t) => t.chatId.equals(chatId) & t.seq.equals(seq))).go();
        await (delete(
          outbox,
        )..where((t) => t.clientMsgId.equals(clientMsgId))).go();
        await (delete(
          messages,
        )..where((t) => t.chatId.equals(chatId) & t.seq.equals(seq))).go();
      }
    });
    return doomed.length;
  }

  /// Удаляет всю историю: сообщения, outbox и реакции.
  /// Возвращает число удалённых сообщений.
  Future<int> deleteAllMessages() async {
    final count = await messages.count().getSingle();
    await transaction(() async {
      await delete(messages).go();
      await delete(outbox).go();
      await delete(reactions).go();
    });
    return count;
  }

  /// Все локальные пути медиа (из сообщений и outbox), без пустых.
  Future<List<String>> allMediaPaths() async {
    final rows = await customSelect(
      '''
      SELECT media_local_path AS path FROM messages
      WHERE media_local_path IS NOT NULL AND media_local_path != ''
      UNION
      SELECT media_local_path AS path FROM outbox
      WHERE media_local_path IS NOT NULL AND media_local_path != ''
      ''',
      readsFrom: {messages, outbox},
    ).get();
    return rows.map((r) => r.read<String>('path')).toList();
  }

  /// Сбрасывает ссылки на локальные медиафайлы: путь в NULL,
  /// статус — `none` (UI предложит скачать заново).
  Future<void> clearMediaPaths() async {
    await transaction(() async {
      await update(messages).write(
        const MessagesCompanion(
          mediaLocalPath: Value(null),
          mediaStatus: Value('none'),
        ),
      );
      await update(
        outbox,
      ).write(const OutboxCompanion(mediaLocalPath: Value(null)));
    });
  }

  /// Тексты всех сообщений (payload) — для поиска URL превью ссылок.
  Future<List<String>> allMessageTexts() async {
    final rows = await select(messages).get();
    return rows.map((m) => m.payload).toList();
  }

  // ---------- Outbox ----------

  Future<void> enqueueOutbox(OutboxCompanion row) =>
      into(outbox).insertOnConflictUpdate(row);

  Future<List<OutboxData>> pendingOutbox() =>
      (select(outbox)..orderBy([(t) => OrderingTerm.asc(t.createdAt)])).get();

  Future<void> removeOutbox(String clientMsgId) =>
      (delete(outbox)..where((t) => t.clientMsgId.equals(clientMsgId))).go();

  Future<void> incrementAttempts(String clientMsgId) async {
    await customUpdate(
      'UPDATE outbox SET attempts = attempts + 1 WHERE client_msg_id = ?',
      variables: [Variable.withString(clientMsgId)],
      updates: {outbox},
    );
  }

  // ---------- ReadHWM ----------

  Future<void> upsertReadHwm(ReadHwmCompanion row) =>
      into(readHwm).insertOnConflictUpdate(row);

  /// Поднимает read_hwm только вверх.
  ///
  /// Нужен для серверного снимка при `auth_ok`: сервер может прислать
  /// устаревшее значение (например, Redis пуст после рестарта), и оно
  /// не должно откатывать локальный прогресс чтения — иначе счётчики
  /// непрочитанных «всплывают» заново.
  Future<void> raiseReadHwm({
    required String chatId,
    required String reader,
    required int upTo,
    int readTs = 0,
  }) async {
    final cur =
        await (select(readHwm)
              ..where((t) => t.chatId.equals(chatId) & t.reader.equals(reader)))
            .getSingleOrNull();
    // Локальное значение не хуже серверного — ничего не меняем.
    if (cur != null && cur.upTo >= upTo) return;
    await into(readHwm).insertOnConflictUpdate(
      ReadHwmCompanion.insert(
        chatId: chatId,
        reader: reader,
        upTo: upTo,
        readTs: Value(readTs),
      ),
    );
  }

  Stream<List<ReadHwmData>> watchReadHwm(String chatId) {
    return (select(readHwm)..where((t) => t.chatId.equals(chatId))).watch();
  }

  /// Количество непрочитанных сообщений по каждому чату.
  ///
  /// Непрочитанное — чужое сообщение (`from != myId`) с `seq` больше моего
  /// `read_hwm.up_to` в этом чате. Считаем одним запросом с GROUP BY:
  /// вызывается при входе в список чатов и при возврате из чата.
  Future<Map<String, int>> unreadCounts(String myId) async {
    final rows = await customSelect(
      '''
      SELECT m.chat_id AS chat_id, COUNT(*) AS cnt
      FROM messages m
      LEFT JOIN read_hwm h
        ON h.chat_id = m.chat_id AND h.reader = ?
      WHERE m."from" != ?
        AND m.seq > COALESCE(h.up_to, 0)
      GROUP BY m.chat_id
      ''',
      variables: [Variable.withString(myId), Variable.withString(myId)],
      readsFrom: {messages, readHwm},
    ).get();

    final out = <String, int>{};
    for (final row in rows) {
      out[row.read<String>('chat_id')] = row.read<int>('cnt');
    }
    return out;
  }

  // ---------- Profiles ----------

  /// Сохраняет профиль пользователя (имя + версия аватарки).
  Future<void> upsertProfile({
    required String clientId,
    required String displayName,
    required String avatarVersion,
    String lastKnownAvatarVersion = '',
  }) {
    return into(profiles).insertOnConflictUpdate(
      ProfilesCompanion.insert(
        clientId: clientId,
        displayName: Value(displayName),
        avatarVersion: Value(avatarVersion),
        lastKnownAvatarVersion: Value(lastKnownAvatarVersion),
      ),
    );
  }

  /// Поток всех известных профилей: client_id → профиль.
  Stream<Map<String, Profile>> watchProfiles() {
    return select(
      profiles,
    ).watch().map((rows) => {for (final r in rows) r.clientId: r});
  }

  // ---------- Reactions ----------

  Future<void> upsertReaction({
    required String chatId,
    required int seq,
    required String userId,
    required String emoji,
  }) async {
    if (emoji.isEmpty) {
      await (delete(reactions)..where(
            (t) =>
                t.chatId.equals(chatId) &
                t.seq.equals(seq) &
                t.userId.equals(userId),
          ))
          .go();
      return;
    }
    await into(reactions).insertOnConflictUpdate(
      ReactionsCompanion.insert(
        chatId: chatId,
        seq: seq,
        userId: userId,
        emoji: emoji,
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  Stream<List<Reaction>> watchReactions(String chatId) {
    return (select(reactions)..where((t) => t.chatId.equals(chatId))).watch();
  }

  // ---------- Media ----------

  Future<void> updateMessageMedia({
    required String chatId,
    required int seq,
    String? mediaJson,
    String? mediaLocalPath,
    String? mediaStatus,
  }) async {
    final comp = MessagesCompanion(
      mediaJson: mediaJson != null ? Value(mediaJson) : const Value.absent(),
      mediaLocalPath: mediaLocalPath != null
          ? Value(mediaLocalPath)
          : const Value.absent(),
      mediaStatus: mediaStatus != null
          ? Value(mediaStatus)
          : const Value.absent(),
    );
    await (update(
      messages,
    )..where((t) => t.chatId.equals(chatId) & t.seq.equals(seq))).write(comp);
  }

  Future<void> updateMessageMediaByClientMsgId({
    required String clientMsgId,
    String? mediaLocalPath,
    String? mediaStatus,
  }) async {
    final comp = MessagesCompanion(
      mediaLocalPath: mediaLocalPath != null
          ? Value(mediaLocalPath)
          : const Value.absent(),
      mediaStatus: mediaStatus != null
          ? Value(mediaStatus)
          : const Value.absent(),
    );
    await (update(
      messages,
    )..where((t) => t.clientMsgId.equals(clientMsgId))).write(comp);
  }

  // ---------- Кэш SKDM (Sender Key Distribution Message) ----------

  /// Возвращает сохранённый SKDM для группы (или null).
  Future<Uint8List?> getCachedSkdm(String distributionId) async {
    final row = await (select(
      signalSkdmCache,
    )..where((t) => t.distributionId.equals(distributionId))).getSingleOrNull();
    return row == null ? null : Uint8List.fromList(row.skdm);
  }

  /// Сохраняет SKDM для группы (перезаписывает при наличии).
  Future<void> putCachedSkdm(String distributionId, Uint8List skdm) =>
      into(signalSkdmCache).insertOnConflictUpdate(
        SignalSkdmCacheCompanion.insert(
          distributionId: distributionId,
          skdm: skdm,
        ),
      );

  /// Удаляет кэш SKDM (при сбросе/ротации sender key).
  Future<void> deleteCachedSkdm(String distributionId) => (delete(
    signalSkdmCache,
  )..where((t) => t.distributionId.equals(distributionId))).go();

  /// Удаляет ВЕСЬ кэш SKDM (при сбросе всех sender keys по key_request).
  Future<void> deleteAllCachedSkdm() => delete(signalSkdmCache).go();

  // ---------- Last-resort Kyber pre-key ----------

  /// Регистрирует тройку `(kyber pre-key, signed pre-key, base key)`.
  ///
  /// Kyber pre-key из bundle переиспользуется (last-resort), поэтому
  /// единственная защита от повторной обработки того же PreKey-сообщения —
  /// учёт троек: она и есть «replay check» libsignal
  /// (`KyberPreKeyStore.markKyberPreKeyUsed`).
  ///
  /// Возвращает true, если тройка встретилась впервые (соглашение новое).
  Future<bool> registerKyberTriple({
    required int kyberPreKeyId,
    required int signedPreKeyId,
    required Uint8List baseKey,
  }) async {
    // insertReturningOrNull возвращает null, если insertOrIgnore ничего не
    // вставил (тройка уже есть) — это и есть признак replay.
    final row = await into(signalKyberTriples).insertReturningOrNull(
      SignalKyberTriplesCompanion.insert(
        kyberPreKeyId: kyberPreKeyId,
        signedPreKeyId: signedPreKeyId,
        baseKey: baseKey,
      ),
      mode: InsertMode.insertOrIgnore,
    );
    return row != null;
  }
}

LazyDatabase _openConnection(String dbKey) {
  return LazyDatabase(() async {
    final dir = await getApplicationDocumentsDirectory();
    final file = File(p.join(dir.path, dbFileName(dbKey)));
    // Ключ SQLCipher читается из secure storage (инвариант 4).
    final key = await loadOrCreateDbKey(appSecureStorage);
    return NativeDatabase.createInBackground(
      file,
      setup: (db) {
        applyCipherSetup(db, key);
        // Инвариант 5: без активного SQLCipher работать нельзя.
        requireCipherVersion(db);
        verifyCipherKey(db);
      },
    );
  });
}
