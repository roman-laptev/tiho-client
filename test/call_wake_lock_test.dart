import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/data/ws_client.dart';
import 'package:messenger_client/providers/call_provider.dart';
import 'package:messenger_client/providers/data_providers.dart';
import 'package:messenger_client/providers/profiles_provider.dart';
import 'package:messenger_client/services/call_service.dart';
import 'package:messenger_client/services/call_wake_lock.dart';

/// Тесты удержания экрана во время видеозвонка (`wakelock_plus`):
/// - видеозвонок в `calling`/`connected` — экран не гаснет (удержание берём
///   один раз, повторные снимки его не дёргают);
/// - аудиозвонок — удержание не берём (экран гаснет по системному таймауту);
/// - выключенная камера (`videoEnabled == false`) тип звонка не меняет —
///   удержание остаётся (пользователь смотрит на видео собеседника);
/// - `ended`/`idle`, деградация видео → аудио и `dispose` провайдера —
///   удержание отпускаем;
/// - во входящем (`ringing`) не берём (экран активен для «Принять»);
/// - удержание работает не только на Android (Linux — тоже видеозвонок).

/// `CallNotifier` без WebSocket: снимки подаём вручную через
/// `debugEmitSnapshot`.
class _TestCallNotifier extends CallNotifier {
  @override
  CallSnapshot build() {
    ref.keepAlive();
    return CallSnapshot.idle;
  }
}

/// Тумблер «Звуки звонков» без SharedPreferences: всегда включены (иначе
/// `_load()` лез бы в плагин prefs).
class _TestSoundsEnabledNotifier extends CallSoundsEnabledNotifier {
  @override
  bool build() => true;
}

/// Фейк удержания экрана: пишет порядок вызовов `enable`/`disable`.
class _FakeWakeLock implements CallWakeLock {
  final List<String> log = <String>[];

  @override
  Future<void> enable() async => log.add('enable');

  @override
  Future<void> disable() async => log.add('disable');
}

/// Снимок звонка (1:1, собеседник `alice`).
CallSnapshot _snap(
  CallState state, {
  bool incoming = false,
  bool muted = false,
  bool videoCall = false,
  bool videoEnabled = false,
}) => CallSnapshot(
  state: state,
  callId: 'c-1',
  peerId: 'alice',
  incoming: incoming,
  muted: muted,
  videoCall: videoCall,
  videoEnabled: videoEnabled,
);

/// Контейнер с подменёнными провайдерами: удержание экрана — фейк, профили —
/// из памяти, БД не нужна.
ProviderContainer _container(_FakeWakeLock fake) {
  final c = ProviderContainer(
    overrides: [
      callProvider.overrideWith(() => _TestCallNotifier()),
      callWakeLockProvider.overrideWithValue(fake),
      profilesProvider.overrideWith((ref) => Stream.value(const {})),
      databaseProvider.overrideWithValue(null),
    ],
  );
  addTearDown(c.dispose);
  return c;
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

  group('CallNotifier: удержание экрана (видеозвонок)', () {
    test(
      'видеозвонок calling → connected: удержание берётся один раз',
      () async {
        usePlatform(TargetPlatform.android);
        final fake = _FakeWakeLock();
        final c = _container(fake);

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(_snap(CallState.calling, videoCall: true));
        n.debugEmitSnapshot(
          _snap(CallState.connected, videoCall: true, videoEnabled: true),
        );
        await _settle();

        expect(fake.log, ['enable']);
      },
    );

    test('аудиозвонок удержание не берёт (calling/connected/ended)', () async {
      usePlatform(TargetPlatform.android);
      final fake = _FakeWakeLock();
      final c = _container(fake);

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.calling));
      n.debugEmitSnapshot(_snap(CallState.connected));
      n.debugEmitSnapshot(_snap(CallState.ended));
      await _settle();

      expect(fake.log, isEmpty);
    });

    test(
      'завершение видеозвонка (connected → ended) отпускает экран',
      () async {
        usePlatform(TargetPlatform.android);
        final fake = _FakeWakeLock();
        final c = _container(fake);

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(
          _snap(CallState.connected, videoCall: true, videoEnabled: true),
        );
        await _settle();
        // `_finish` сбрасывает videoCall в false — в `ended` его уже нет.
        n.debugEmitSnapshot(_snap(CallState.ended));
        await _settle();

        expect(fake.log, ['enable', 'disable']);
      },
    );

    test('обрыв связи (connected → idle) отпускает экран', () async {
      usePlatform(TargetPlatform.android);
      final fake = _FakeWakeLock();
      final c = _container(fake);

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.connected, videoCall: true));
      n.debugEmitSnapshot(CallSnapshot.idle);
      await _settle();

      expect(fake.log, ['enable', 'disable']);
    });

    test(
      'выключенная камера (videoEnabled=false) экран не отпускает',
      () async {
        usePlatform(TargetPlatform.android);
        final fake = _FakeWakeLock();
        final c = _container(fake);

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(
          _snap(CallState.connected, videoCall: true, videoEnabled: true),
        );
        await _settle();
        // Кнопка «Камера»: тип звонка прежний, видео собеседника смотрим.
        n.debugEmitSnapshot(
          _snap(CallState.connected, videoCall: true, videoEnabled: false),
        );
        await _settle();

        expect(fake.log, ['enable']);
      },
    );

    test('деградация видео → аудио (videoCall=false) отпускает экран', () async {
      usePlatform(TargetPlatform.android);
      final fake = _FakeWakeLock();
      final c = _container(fake);

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.calling, videoCall: true));
      await _settle();
      // Собеседник принял без видео / камера не дала трек — звонок стал аудио.
      n.debugEmitSnapshot(_snap(CallState.calling));
      await _settle();

      expect(fake.log, ['enable', 'disable']);
    });

    test(
      'входящий (ringing) экран не удерживает, принятый (connected) — держит',
      () async {
        usePlatform(TargetPlatform.android);
        final fake = _FakeWakeLock();
        final c = _container(fake);

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(
          _snap(CallState.ringing, incoming: true, videoCall: true),
        );
        await _settle();
        expect(fake.log, isEmpty);

        // Пользователь нажал «Принять» — соединение установлено.
        n.debugEmitSnapshot(
          _snap(CallState.connected, videoCall: true, videoEnabled: true),
        );
        await _settle();
        expect(fake.log, ['enable']);
      },
    );

    test(
      'повторные снимки connected (смена muted) удержание не дёргают',
      () async {
        usePlatform(TargetPlatform.android);
        final fake = _FakeWakeLock();
        final c = _container(fake);

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(_snap(CallState.connected, videoCall: true));
        n.debugEmitSnapshot(
          _snap(CallState.connected, videoCall: true, muted: true),
        );
        await _settle();

        expect(fake.log, ['enable']);
      },
    );

    test(
      'Linux: видеозвонок тоже удерживает экран (не только Android)',
      () async {
        usePlatform(TargetPlatform.linux);
        final fake = _FakeWakeLock();
        final c = _container(fake);

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(_snap(CallState.calling, videoCall: true));
        n.debugEmitSnapshot(_snap(CallState.connected, videoCall: true));
        await _settle();
        n.debugEmitSnapshot(_snap(CallState.ended));
        await _settle();

        expect(fake.log, ['enable', 'disable']);
      },
    );

    test(
      'dispose провайдера отпускает удержание активного видеозвонка',
      () async {
        usePlatform(TargetPlatform.android);
        final fake = _FakeWakeLock();
        // Настоящий `CallNotifier`: именно его `build()` вешает `onDispose`,
        // поэтому WebSocket подменяем (сокет в тесте не поднимается).
        final c = ProviderContainer(
          overrides: [
            wsClientProvider.overrideWithValue(WsClient()),
            callSoundsEnabledProvider.overrideWith(
              _TestSoundsEnabledNotifier.new,
            ),
            callWakeLockProvider.overrideWithValue(fake),
            profilesProvider.overrideWith((ref) => Stream.value(const {})),
            databaseProvider.overrideWithValue(null),
          ],
        );

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(
          _snap(CallState.connected, videoCall: true, videoEnabled: true),
        );
        await _settle();
        expect(fake.log, ['enable']);

        // Выход из аккаунта / dispose: снимок `ended` мог не прийти.
        c.dispose();
        await _settle();

        expect(fake.log, ['enable', 'disable']);
      },
    );
  });
}
