import 'dart:convert';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqlite3/sqlite3.dart';

/// Ключ шифрования локальной БД (SQLCipher).
///
/// Инвариант 4: пароль генерируется случайно при первом запуске и хранится
/// только в `flutter_secure_storage`. В коде, SharedPreferences и логах его нет.
const String kDbKeyStorageKey = 'db_encrypt_key';

/// Общий экземпляр secure storage для токена и ключа БД.
///
/// На macOS Data Protection Keychain (`useDataProtectionKeyChain: true`, дефолт
/// плагина) требует provisioning profile/application-identifier и падает с
/// -34018 на ad-hoc подписи. Обычная связка ключей macOS работает без него.
const FlutterSecureStorage appSecureStorage = FlutterSecureStorage(
  mOptions: MacOsOptions(useDataProtectionKeyChain: false),
);

/// Возвращает пароль БД, создавая его при первом запуске.
///
/// 32 случайных байта из `Random.secure()` в hex (64 символа).
Future<String> loadOrCreateDbKey(FlutterSecureStorage storage) async {
  final existing = await storage.read(key: kDbKeyStorageKey);
  if (existing != null && existing.isNotEmpty) return existing;

  final rnd = Random.secure();
  final bytes = List<int>.generate(32, (_) => rnd.nextInt(256));
  final key = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  await storage.write(key: kDbKeyStorageKey, value: key);
  return key;
}

/// Настройка соединения SQLCipher сразу после открытия файла.
///
/// Порядок важен: `PRAGMA key` должен идти ПЕРВОЙ командой, иначе SQLCipher
/// попытается прочитать заголовок как обычный SQLite и упадёт.
void applyCipherSetup(Database db, String key) {
  // Ключ передаём как hex-литерал: `x'...'` — без экранирования кавычек.
  db.execute("PRAGMA key = \"x'$key'\";");
  // Инвариант 2 (durable before release): каждая транзакция сбрасывается на диск.
  db.execute('PRAGMA synchronous = FULL;');
  // WAL не используем: с FULL он не даёт выигрыша, а файлы -wal/-shm
  // усложняют проверку «БД нечитаема без пароля».
  db.execute('PRAGMA journal_mode = DELETE;');
  db.execute('PRAGMA foreign_keys = ON;');
}

/// Проверка, что SQLCipher действительно активен (инвариант 5).
///
/// Если библиотека оказалась обычным SQLite, `cipher_version` вернёт пусто —
/// это значит, что данные пишутся в открытом виде, и работать нельзя.
String requireCipherVersion(Database db) {
  final rows = db.select('PRAGMA cipher_version;');
  final version = rows.isEmpty ? '' : '${rows.first.values.first ?? ''}';
  if (version.isEmpty) {
    throw StateError(
      'SQLCipher не активен: PRAGMA cipher_version пуст. '
      'Проверьте hooks.user_defines.sqlite3.source в pubspec.yaml.',
    );
  }
  return version;
}

/// Проверка, что ключ подходит к файлу (иначе SQLCipher молча отдаст
/// «file is not a database» на первом же запросе).
void verifyCipherKey(Database db) {
  db.select('SELECT count(*) FROM sqlite_master;');
}

/// Hex-строка ключа → байты (для тестов и отладки).
List<int> dbKeyBytes(String hexKey) {
  return [
    for (var i = 0; i < hexKey.length; i += 2)
      int.parse(hexKey.substring(i, i + 2), radix: 16),
  ];
}

/// Кодирование ключа в base64 (на случай, если понадобится другой формат).
String dbKeyToBase64(String hexKey) => base64Encode(dbKeyBytes(hexKey));
