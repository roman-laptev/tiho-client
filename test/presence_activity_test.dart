import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal/libsignal.dart';
import 'package:messenger_client/data/database.dart';
import 'package:messenger_client/data/ws_client.dart';
import 'package:messenger_client/providers/auth_provider.dart';
import 'package:messenger_client/providers/data_providers.dart';
import 'package:messenger_client/providers/presence_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Тесты активности приложения (PROTOCOL.md §3.3):
/// передний план/фон → кадр `presence_set` (сервер различает «сокет открыт»
/// и «пользователь на переднем плане»). В фоне WebSocket может продолжать
/// работать (Android Foreground Service), но собеседники видят «не в сети».

/// WsClient без сети: копит исходящие кадры и позволяет «прислать» входящие.
class _FakeWs extends WsClient {
  final List<Map<String, dynamic>> sent = [];
  final _incoming = StreamController<Map<String, dynamic>>.broadcast();
  final _conn = StreamController<bool>.broadcast();

  @override
  Stream<Map<String, dynamic>> get frames => _incoming.stream;

  @override
  Stream<bool> get connected => _conn.stream;

  @override
  bool get isConnected => true;

  @override
  bool send(Map<String, dynamic> frame) {
    sent.add(frame);
    return true;
  }

  /// Имитирует входящий кадр от сервера.
  void emit(Map<String, dynamic> frame) => _incoming.add(frame);

  /// Только кадры `presence_set` в порядке отправки.
  List<Map<String, dynamic>> presenceFrames() =>
      sent.where((f) => f['type'] == 'presence_set').toList();

  @override
  Future<void> dispose() async {
    await super.dispose();
    await _incoming.close();
    await _conn.close();
  }
}

/// Мок канала flutter_secure_storage: пустое хранилище без задержек.
void _mockSecureStorage() {
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async => null);
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}

/// Валидная цепочка переходов в фон (resumed → inactive → hidden → paused):
/// AppLifecycleListener проверяет допустимость переходов ассертами.
void _lifecycleBackground() {
  final b = TestWidgetsFlutterBinding.instance;
  if (b.lifecycleState == AppLifecycleState.paused) return;
  for (final s in const [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]) {
    b.handleAppLifecycleStateChanged(s);
  }
}

/// Возврат на передний план (paused → hidden → inactive → resumed).
void _lifecycleForeground() {
  final b = TestWidgetsFlutterBinding.instance;
  if (b.lifecycleState == AppLifecycleState.resumed) return;
  for (final s in const [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    b.handleAppLifecycleStateChanged(s);
  }
}

/// Даёт завершиться асинхронной обработке кадров (очередь `_frameChain`).
Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Ждёт обработки `auth_ok`.
Future<void> _waitAuthenticated(ProviderContainer c) async {
  for (var i = 0; i < 200; i++) {
    if (c.read(authProvider).value is AuthAuthenticated) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('auth_ok не обработан за отведённое время');
}

/// Создаёт контейнер с фейковым WS и in-memory БД.
ProviderContainer _container(_FakeWs ws, AppDatabase db) {
  final c = ProviderContainer(
    overrides: [
      wsClientProvider.overrideWithValue(ws),
      databaseProvider.overrideWithValue(db),
    ],
  );
  addTearDown(c.dispose);
  return c;
}

const Map<String, dynamic> _authOk = {
  'type': 'auth_ok',
  'client_id': 'alice',
  'chats': <dynamic>[],
  'read_hwm': <dynamic>[],
  'profiles': <dynamic>[],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // auth_ok запускает фоновую публикацию bundle (SignalService) — без
  // инициализации Rust-моста она падает даже при пустом auth_ok.
  setUpAll(LibSignal.init);

  tearDown(_lifecycleForeground);

  test('appForegroundProvider: по умолчанию передний план, повторы молчат', () {
    final c = ProviderContainer();
    addTearDown(c.dispose);

    expect(c.read(appForegroundProvider), isTrue);

    var notifications = 0;
    c.listen<bool>(appForegroundProvider, (_, _) => notifications++);

    c.read(appForegroundProvider.notifier).set(false);
    expect(c.read(appForegroundProvider), isFalse);
    expect(notifications, 1);

    // Повторное значение не уведомляет (лишний presence_set не шлём).
    c.read(appForegroundProvider.notifier).set(false);
    expect(notifications, 1);

    c.read(appForegroundProvider.notifier).set(true);
    expect(c.read(appForegroundProvider), isTrue);
    expect(notifications, 2);
  });

  test('sendPresenceActive отправляет кадр presence_set', () async {
    final ws = _FakeWs();
    addTearDown(ws.dispose);

    expect(ws.sendPresenceActive(false), isTrue);
    expect(ws.sendPresenceActive(true), isTrue);

    expect(ws.presenceFrames(), [
      {'type': 'presence_set', 'active': false},
      {'type': 'presence_set', 'active': true},
    ]);
  });

  test('lifecycle: фон → presence_set false, возврат → true', () async {
    SharedPreferences.setMockInitialValues({});
    _mockSecureStorage();
    final ws = _FakeWs();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final c = _container(ws, db);

    await c.read(authProvider.future);
    expect(c.read(appForegroundProvider), isTrue);

    ws.emit(_authOk);
    await _waitAuthenticated(c);
    await _settle();

    // После входа на переднем плане сразу сообщаем active=true.
    expect(ws.presenceFrames(), [
      {'type': 'presence_set', 'active': true},
    ]);

    // inactive (шторка уведомлений, системный диалог) — не фон: кадр не шлём.
    final b = TestWidgetsFlutterBinding.instance;
    b.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    b.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _settle();
    expect(c.read(appForegroundProvider), isTrue);
    expect(ws.presenceFrames(), hasLength(1));

    // Уход в фон: onHide + onPause → один кадр active=false.
    _lifecycleBackground();
    await _settle();
    expect(c.read(appForegroundProvider), isFalse);
    expect(ws.presenceFrames(), [
      {'type': 'presence_set', 'active': true},
      {'type': 'presence_set', 'active': false},
    ]);

    // Возврат: onResume → кадр active=true.
    _lifecycleForeground();
    await _settle();
    expect(c.read(appForegroundProvider), isTrue);
    expect(ws.presenceFrames(), [
      {'type': 'presence_set', 'active': true},
      {'type': 'presence_set', 'active': false},
      {'type': 'presence_set', 'active': true},
    ]);
  });

  test(
    'вход из фона: после auth_ok уходит presence_set active=false',
    () async {
      SharedPreferences.setMockInitialValues({});
      _mockSecureStorage();
      final ws = _FakeWs();
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final c = _container(ws, db);

      await c.read(authProvider.future);

      // Уходим в фон ещё до входа (например, Android FGS поднял движок без
      // Activity): до auth_ok кадры presence_set не шлём — сервер до входа
      // принимает только `auth`.
      _lifecycleBackground();
      await _settle();
      expect(c.read(appForegroundProvider), isFalse);
      expect(ws.presenceFrames(), isEmpty);

      ws.emit(_authOk);
      await _waitAuthenticated(c);
      await _settle();

      // После auth_ok отправляется ТЕКУЩЕЕ состояние — фон.
      expect(ws.presenceFrames(), [
        {'type': 'presence_set', 'active': false},
      ]);

      // Возврат в приложение — сразу active=true.
      _lifecycleForeground();
      await _settle();
      expect(ws.presenceFrames(), [
        {'type': 'presence_set', 'active': false},
        {'type': 'presence_set', 'active': true},
      ]);
    },
  );
}
