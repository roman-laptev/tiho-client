import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/data/database.dart';
import 'package:messenger_client/providers/call_provider.dart';
import 'package:messenger_client/providers/data_providers.dart';
import 'package:messenger_client/providers/profiles_provider.dart';
import 'package:messenger_client/services/call_service.dart';
import 'package:messenger_client/services/system_notifications.dart';

/// Тесты звонка на заблокированном экране Android (Модуль 5, full-screen
/// intent):
/// - `SystemNotifications`: `canUseFullScreenIntent` (разрешение Android 14+),
///   `openFullScreenIntentSettings` (переход в системные настройки) и
///   `clearCallLockScreen` (сброс показа поверх keyguard после звонка);
/// - `CallNotifier`: флаги локскрина не сбрасываются, пока звонок идёт, и
///   сбрасываются один раз после его завершения (только Android).
///
/// Сам показ поверх keyguard делает нативная сторона (`MainActivity`:
/// `applyCallLockScreenFlags`/`showOverLockScreen`) — здесь проверяется
/// Dart-обвязка: правильные вызовы канала `tiho/notifications`.

/// `CallNotifier` без WebSocket: снимки звонка подаём вручную через
/// `debugEmitSnapshot`.
class _TestCallNotifier extends CallNotifier {
  @override
  CallSnapshot build() {
    ref.keepAlive();
    return CallSnapshot.idle;
  }
}

/// Снимок звонка с указанным состоянием (1:1, собеседник `alice`).
CallSnapshot _snap(
  CallState state, {
  String? callId = 'c-1',
  bool incoming = false,
}) => CallSnapshot(
  state: state,
  callId: callId,
  peerId: 'alice',
  incoming: incoming,
);

/// Контейнер с подменённым `CallNotifier` (без WebSocket и WebRTC).
ProviderContainer _container() {
  final c = ProviderContainer(
    overrides: [
      callProvider.overrideWith(() => _TestCallNotifier()),
      profilesProvider.overrideWith((ref) => Stream.value(<String, Profile>{})),
      databaseProvider.overrideWithValue(null),
    ],
  );
  addTearDown(c.dispose);
  return c;
}

/// Мок канала `tiho/notifications`: отвечает на запросы разрешения и
/// полноэкранных уведомлений, остальное — null.
List<MethodCall> _mockNotificationsChannel({
  bool fullScreenAllowed = false,
  bool settingsOpened = true,
  bool throwError = false,
}) {
  final calls = <MethodCall>[];
  const channel = MethodChannel('tiho/notifications');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    calls.add(call);
    if (throwError) throw PlatformException(code: 'unavailable');
    switch (call.method) {
      case 'requestPermission':
        return true;
      case 'canUseFullScreenIntent':
        return fullScreenAllowed;
      case 'openFullScreenIntentSettings':
        return settingsOpened;
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return calls;
}

/// Мок канала `tiho/call` (звуки звонка, FGS): в этих тестах не проверяется,
/// но `CallNotifier` дергает его на снимках — без мока были бы
/// MissingPluginException.
void _mockCallChannel() {
  const channel = MethodChannel('tiho/call');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async => null);
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}

/// Даёт завершиться асинхронным вызовам (unawaited / Stream.value).
Future<void> _settle() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void usePlatform(TargetPlatform platform) {
    debugDefaultTargetPlatformOverride = platform;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
  }

  setUp(() {
    SystemNotifications.debugResetPermission();
    SystemNotifications.debugResetPlugin();
  });

  group('SystemNotifications: полноэкранные уведомления (канал)', () {
    test(
      'Android: canUseFullScreenIntent возвращает значение канала',
      () async {
        usePlatform(TargetPlatform.android);
        final calls = _mockNotificationsChannel(fullScreenAllowed: false);

        expect(await SystemNotifications.canUseFullScreenIntent(), isFalse);
        expect(calls.map((c) => c.method), contains('canUseFullScreenIntent'));
      },
    );

    test('Android 14+: разрешение выдано → true', () async {
      usePlatform(TargetPlatform.android);
      _mockNotificationsChannel(fullScreenAllowed: true);

      expect(await SystemNotifications.canUseFullScreenIntent(), isTrue);
    });

    test('не Android → true, канал не вызывается', () async {
      usePlatform(TargetPlatform.linux);
      final calls = _mockNotificationsChannel(fullScreenAllowed: false);

      expect(await SystemNotifications.canUseFullScreenIntent(), isTrue);
      expect(calls, isEmpty);
    });

    test('ошибка канала → true (не дёргаем ложным диалогом)', () async {
      usePlatform(TargetPlatform.android);
      _mockNotificationsChannel(throwError: true);

      expect(await SystemNotifications.canUseFullScreenIntent(), isTrue);
    });

    test('Android: openFullScreenIntentSettings открывает настройки', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockNotificationsChannel(settingsOpened: true);

      expect(await SystemNotifications.openFullScreenIntentSettings(), isTrue);
      expect(
        calls.map((c) => c.method),
        contains('openFullScreenIntentSettings'),
      );
    });

    test('не Android → false, канал не вызывается', () async {
      usePlatform(TargetPlatform.linux);
      final calls = _mockNotificationsChannel();

      expect(await SystemNotifications.openFullScreenIntentSettings(), isFalse);
      expect(calls, isEmpty);
    });

    test('ошибка канала → false', () async {
      usePlatform(TargetPlatform.android);
      _mockNotificationsChannel(throwError: true);

      expect(await SystemNotifications.openFullScreenIntentSettings(), isFalse);
    });

    test('Android: clearCallLockScreen вызывает канал', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockNotificationsChannel();

      await SystemNotifications.clearCallLockScreen();

      expect(calls.map((c) => c.method), contains('clearCallLockScreen'));
    });

    test('ошибка канала clearCallLockScreen не всплывает', () async {
      usePlatform(TargetPlatform.android);
      _mockNotificationsChannel(throwError: true);

      await expectLater(SystemNotifications.clearCallLockScreen(), completes);
    });

    test('не Android: clearCallLockScreen — no-op', () async {
      usePlatform(TargetPlatform.linux);
      final calls = _mockNotificationsChannel();

      await SystemNotifications.clearCallLockScreen();

      expect(calls, isEmpty);
    });
  });

  group('CallNotifier: показ поверх экрана блокировки (Android)', () {
    test('во время входящего флаги локскрина не сбрасываются', () async {
      usePlatform(TargetPlatform.android);
      _mockCallChannel();
      final calls = _mockNotificationsChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.ringing, incoming: true));
      await _settle();

      expect(
        calls.map((m) => m.method),
        isNot(contains('clearCallLockScreen')),
      );
    });

    test('звонок принят и завершён → clearCallLockScreen один раз', () async {
      usePlatform(TargetPlatform.android);
      _mockCallChannel();
      final calls = _mockNotificationsChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.ringing, incoming: true));
      n.debugEmitSnapshot(_snap(CallState.connected));
      await _settle();
      // Пока звонок идёт, флаги не сбрасываем.
      expect(calls.where((m) => m.method == 'clearCallLockScreen'), isEmpty);

      n.debugEmitSnapshot(_snap(CallState.ended));
      await _settle();

      expect(
        calls.where((m) => m.method == 'clearCallLockScreen'),
        hasLength(1),
      );
    });

    test('повторные снимки ended/idle не сбрасывают флаги повторно', () async {
      usePlatform(TargetPlatform.android);
      _mockCallChannel();
      final calls = _mockNotificationsChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.connected));
      n.debugEmitSnapshot(_snap(CallState.ended));
      n.debugEmitSnapshot(_snap(CallState.ended));
      n.debugEmitSnapshot(CallSnapshot.idle);
      await _settle();

      expect(
        calls.where((m) => m.method == 'clearCallLockScreen'),
        hasLength(1),
      );
    });

    test('Linux: clearCallLockScreen не вызывается', () async {
      usePlatform(TargetPlatform.linux);
      _mockCallChannel();
      final calls = _mockNotificationsChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.ringing, incoming: true));
      n.debugEmitSnapshot(_snap(CallState.ended));
      await _settle();

      expect(calls, isEmpty);
    });
  });
}
