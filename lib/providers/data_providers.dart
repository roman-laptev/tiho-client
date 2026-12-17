import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:libsignal/libsignal.dart';

import '../data/database.dart';
import '../data/db_crypto.dart';
import '../data/ws_client.dart';
import '../services/server_config.dart';
import '../services/signal_service.dart';
import 'server_config_provider.dart';

/// Текущий clientId (null, пока не залогинен).
class ClientIdNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  void set(String? id) => state = id;
}

final clientIdProvider = NotifierProvider<ClientIdNotifier, String?>(
  ClientIdNotifier.new,
);

/// БД, зависит от clientId и выбранного профиля (общий / сервер).
/// При смене clientId/адреса/профиля — новая БД, старая закрывается.
final databaseProvider = Provider<AppDatabase?>((ref) {
  final clientId = ref.watch(clientIdProvider);
  if (clientId == null) return null;
  final cfg = ref.watch(serverConfigProvider).value;
  final mode = ref.watch(dbProfileModeProvider).value ?? DbProfileMode.common;
  // Общий профиль: файл не зависит от адреса → переезд сервера незаметен.
  final db = AppDatabase(dbKeyFor(clientId: clientId, mode: mode, server: cfg));
  ref.onDispose(() => db.close());
  return db;
});

final secureStorageProvider = Provider<FlutterSecureStorage>((ref) {
  return appSecureStorage;
});

/// WebSocket-клиент. Адрес задаётся при подключении (`connect(token, url:)`),
/// поэтому смена сервера не пересоздаёт провайдер и не ломает подписки.
final wsClientProvider = Provider<WsClient>((ref) {
  final client = WsClient();
  ref.onDispose(() => client.dispose());
  return client;
});

/// Сервис E2E-шифрования (libsignal). null, пока нет БД/логина.
/// Адрес — (clientId, deviceId=1): мультиустройство не поддерживаем.
final signalServiceProvider = Provider<SignalService?>((ref) {
  final db = ref.watch(databaseProvider);
  final clientId = ref.watch(clientIdProvider);
  if (db == null || clientId == null) return null;
  return SignalService(
    db: db,
    localAddress: ProtocolAddress(name: clientId, deviceId: 1),
    httpBase: ref.watch(httpBaseProvider),
  );
});
