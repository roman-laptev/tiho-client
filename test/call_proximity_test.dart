import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/providers/call_provider.dart';
import 'package:messenger_client/providers/data_providers.dart';
import 'package:messenger_client/providers/profiles_provider.dart';
import 'package:messenger_client/services/call_service.dart';
import 'package:messenger_client/services/system_notifications.dart';

/// Тесты датчика приближения (Модуль 5, Android): экран гаснет у уха во время
/// набора и разговора (`PROXIMITY_SCREEN_OFF_WAKE_LOCK`, канал `tiho/call`).
/// - `CallNotifier`: wakelock держим в `calling`/`connected` и не на громкой
///   связи; `ended`/`idle` и `speakerOn=true` — отпускаем, возврат на ухо —
///   снова берём; во входящем (`ringing`) не берём (экран должен оставаться
///   активным для «Принять»/«Отклонить»); повторные снимки канал не дёргают.
/// - `SystemNotifications`: на Android идут методы `enableProximityLock` /
///   `disableProximityLock`, на других платформах — no-op.

/// `CallNotifier` без WebSocket: снимки подаём вручную через
/// `debugEmitSnapshot`.
class _TestCallNotifier extends CallNotifier {
  @override
  CallSnapshot build() {
    ref.keepAlive();
    return CallSnapshot.idle;
  }
}

/// Снимок звонка (1:1, собеседник `alice`).
CallSnapshot _snap(
  CallState state, {
  bool speakerOn = false,
  bool videoCall = false,
}) => CallSnapshot(
  state: state,
  callId: 'c-1',
  peerId: 'alice',
  speakerOn: speakerOn,
  videoCall: videoCall,
);

/// Контейнер с подменёнными провайдерами: профили — из памяти, БД не нужна.
ProviderContainer _container() {
  final c = ProviderContainer(
    overrides: [
      callProvider.overrideWith(() => _TestCallNotifier()),
      profilesProvider.overrideWith((ref) => Stream.value(const {})),
      databaseProvider.overrideWithValue(null),
    ],
  );
  addTearDown(c.dispose);
  return c;
}

/// Перехватывает вызовы канала `tiho/call`.
List<MethodCall> _mockCallChannel() {
  final calls = <MethodCall>[];
  const channel = MethodChannel('tiho/call');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    calls.add(call);
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return calls;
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

  /// Методы датчика приближения из перехваченных вызовов канала.
  List<String> proximityCalls(List<MethodCall> calls) => calls
      .map((m) => m.method)
      .where((m) => m == 'enableProximityLock' || m == 'disableProximityLock')
      .toList();

  group('CallNotifier: датчик приближения (Android)', () {
    test('calling → connected: датчик включается один раз (дедуп)', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.calling));
      n.debugEmitSnapshot(_snap(CallState.connected));
      await _settle();

      expect(proximityCalls(calls), ['enableProximityLock']);
    });

    test('завершение звонка (connected → ended) выключает датчик', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.connected));
      await _settle();
      n.debugEmitSnapshot(_snap(CallState.ended));
      await _settle();

      expect(proximityCalls(calls), [
        'enableProximityLock',
        'disableProximityLock',
      ]);
    });

    test(
      'громкая связь выключает датчик, возврат на ухо — включает снова',
      () async {
        usePlatform(TargetPlatform.android);
        final calls = _mockCallChannel();
        final c = _container();

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(_snap(CallState.connected));
        await _settle();
        n.debugEmitSnapshot(_snap(CallState.connected, speakerOn: true));
        await _settle();
        n.debugEmitSnapshot(_snap(CallState.connected, speakerOn: false));
        await _settle();

        expect(proximityCalls(calls), [
          'enableProximityLock',
          'disableProximityLock',
          'enableProximityLock',
        ]);
      },
    );

    test('снимок connected с громкой связью датчик не включает', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.connected, speakerOn: true));
      await _settle();

      expect(proximityCalls(calls), isEmpty);
    });

    test('видеозвонок датчик приближения не включает (инвариант 6)', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      // Набор и разговор видеозвонка: пользователь смотрит на экран.
      n.debugEmitSnapshot(_snap(CallState.calling, videoCall: true));
      n.debugEmitSnapshot(_snap(CallState.connected, videoCall: true));
      await _settle();

      expect(proximityCalls(calls), isEmpty);
    });

    test(
      'переход аудио → видео отпускает датчик (connected с videoCall)',
      () async {
        usePlatform(TargetPlatform.android);
        final calls = _mockCallChannel();
        final c = _container();

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(_snap(CallState.connected));
        await _settle();
        n.debugEmitSnapshot(_snap(CallState.connected, videoCall: true));
        await _settle();

        expect(proximityCalls(calls), [
          'enableProximityLock',
          'disableProximityLock',
        ]);
      },
    );

    test(
      'повторные снимки connected (тот же режим) канал не дёргают',
      () async {
        usePlatform(TargetPlatform.android);
        final calls = _mockCallChannel();
        final c = _container();

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(_snap(CallState.connected));
        await _settle();
        // Смена микрофона — по-прежнему connected и не громкая связь.
        n.debugEmitSnapshot(
          const CallSnapshot(
            state: CallState.connected,
            callId: 'c-1',
            peerId: 'alice',
            muted: true,
          ),
        );
        await _settle();

        expect(proximityCalls(calls), ['enableProximityLock']);
      },
    );

    test('набор (calling) включает датчик приближения', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.calling));
      await _settle();

      expect(proximityCalls(calls), ['enableProximityLock']);
    });

    test(
      'входящий звонок (ringing) датчик не берёт, принятый (connected) — берёт',
      () async {
        usePlatform(TargetPlatform.android);
        final calls = _mockCallChannel();
        final c = _container();

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(_snap(CallState.ringing));
        await _settle();
        expect(proximityCalls(calls), isEmpty);

        // Пользователь нажал «Принять» — звонок соединён, датчик включается.
        n.debugEmitSnapshot(_snap(CallState.connected));
        await _settle();
        expect(proximityCalls(calls), ['enableProximityLock']);
      },
    );

    test('ringing отпускает датчик, если тот был включён', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.calling));
      await _settle();
      n.debugEmitSnapshot(_snap(CallState.ringing));
      await _settle();

      expect(proximityCalls(calls), [
        'enableProximityLock',
        'disableProximityLock',
      ]);
    });

    test(
      'Linux: датчик приближения не вызывается (канал tiho/call молчит)',
      () async {
        usePlatform(TargetPlatform.linux);
        final calls = _mockCallChannel();
        final c = _container();

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(_snap(CallState.connected));
        n.debugEmitSnapshot(_snap(CallState.ended));
        await _settle();

        expect(calls, isEmpty);
      },
    );
  });

  group('SystemNotifications: канал tiho/call (датчик приближения)', () {
    test(
      'Android: enableProximityLock/disableProximityLock идут в канал',
      () async {
        usePlatform(TargetPlatform.android);
        final calls = _mockCallChannel();

        await SystemNotifications.enableProximityLock();
        await SystemNotifications.disableProximityLock();

        expect(calls.map((m) => m.method), [
          'enableProximityLock',
          'disableProximityLock',
        ]);
      },
    );

    test('Linux: enableProximityLock/disableProximityLock — no-op', () async {
      usePlatform(TargetPlatform.linux);
      final calls = _mockCallChannel();

      await SystemNotifications.enableProximityLock();
      await SystemNotifications.disableProximityLock();

      expect(calls, isEmpty);
    });
  });
}
