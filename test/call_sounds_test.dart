import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/providers/call_provider.dart';
import 'package:messenger_client/providers/data_providers.dart';
import 'package:messenger_client/providers/profiles_provider.dart';
import 'package:messenger_client/services/call_service.dart';
import 'package:messenger_client/services/call_sounds.dart';
import 'package:messenger_client/services/system_notifications.dart';

/// Тесты звуковых сигналов звонка (гудок при `calling`, рингтон при
/// `ringing`):
/// - `CallNotifier`: `calling` → гудок, `ringing` → рингтон, `connected`/
///   `ended` → тишина, принятие/отклонение входящего гасит рингтон сразу;
///   повторные снимки (muted/speakerOn) звук не перезапускают; настройка
///   «Звуки звонков» учитывается;
/// - `PlatformCallSoundPlayer`: Android — канал `tiho/call`
///   (`startCallSound`/`stopCallSound`), play идемпотентен, прочие
///   платформы — no-op;
/// - `SystemNotifications`: обёртки канала `tiho/call` (no-op вне Android).

/// `CallNotifier` без WebSocket: подписки базового `build` в тесте не нужны —
/// снимки звонка подаём вручную через `debugEmitSnapshot`.
class _TestCallNotifier extends CallNotifier {
  @override
  CallSnapshot build() {
    ref.keepAlive();
    return CallSnapshot.idle;
  }
}

/// Настройка «Звуки звонков» без чтения prefs (по умолчанию включена).
class _TestSoundsEnabledNotifier extends CallSoundsEnabledNotifier {
  @override
  bool build() => true;
}

/// Фейковый плеер сигналов: пишет вызовы в [log] (`play:dial`/`play:ring`/
/// `stop`/`dispose`).
class _FakeSoundPlayer implements CallSoundPlayer {
  final List<String> log = <String>[];

  @override
  Future<void> play(CallSound sound) async => log.add('play:${sound.wire}');

  @override
  Future<void> stop() async => log.add('stop');

  @override
  Future<void> dispose() async => log.add('dispose');
}

/// Снимок звонка с указанным состоянием (1:1, собеседник `alice`).
CallSnapshot _snap(
  CallState state, {
  String? callId = 'c-1',
  bool incoming = false,
  bool muted = false,
  bool speakerOn = false,
}) => CallSnapshot(
  state: state,
  callId: callId,
  peerId: 'alice',
  incoming: incoming,
  muted: muted,
  speakerOn: speakerOn,
);

/// Контейнер с подменёнными провайдерами: звук — фейк, профили — из памяти,
/// БД не нужна.
ProviderContainer _container(_FakeSoundPlayer fake) {
  final c = ProviderContainer(
    overrides: [
      callProvider.overrideWith(() => _TestCallNotifier()),
      callSoundPlayerProvider.overrideWithValue(fake),
      callSoundsEnabledProvider.overrideWith(_TestSoundsEnabledNotifier.new),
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

  group('CallNotifier: сигналы звонка', () {
    test('исходящий: calling → гудок, connected → тишина', () async {
      final fake = _FakeSoundPlayer();
      final c = _container(fake);

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.calling));
      await _settle();
      n.debugEmitSnapshot(_snap(CallState.connected));
      await _settle();

      expect(fake.log, ['play:dial', 'stop']);
    });

    test('исходящий: отмена/таймаут (calling → ended) гасит гудок', () async {
      final fake = _FakeSoundPlayer();
      final c = _container(fake);

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.calling));
      await _settle();
      n.debugEmitSnapshot(_snap(CallState.ended));
      await _settle();

      expect(fake.log, ['play:dial', 'stop']);
    });

    test('входящий: ringing → рингтон, ended → тишина', () async {
      final fake = _FakeSoundPlayer();
      final c = _container(fake);

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.ringing, incoming: true));
      await _settle();
      n.debugEmitSnapshot(_snap(CallState.ended));
      await _settle();

      expect(fake.log, ['play:ring', 'stop']);
    });

    test('входящий: acceptCall() гасит рингтон сразу (до connected)', () async {
      final fake = _FakeSoundPlayer();
      final c = _container(fake);

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.ringing, incoming: true));
      await _settle();
      await n.acceptCall();
      await _settle();

      expect(fake.log, ['play:ring', 'stop']);
    });

    test('входящий: rejectCall() гасит рингтон', () async {
      final fake = _FakeSoundPlayer();
      final c = _container(fake);

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.ringing, incoming: true));
      await _settle();
      await n.rejectCall();
      await _settle();

      expect(fake.log, ['play:ring', 'stop']);
    });

    test('соединённый звонок: звук выключен (play не вызывается)', () async {
      final fake = _FakeSoundPlayer();
      final c = _container(fake);

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.connected));
      await _settle();

      expect(fake.log, isEmpty);
    });

    test(
      'повторные снимки calling (muted/speakerOn) не перезапускают гудок',
      () async {
        final fake = _FakeSoundPlayer();
        final c = _container(fake);

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(_snap(CallState.calling));
        n.debugEmitSnapshot(_snap(CallState.calling, muted: true));
        n.debugEmitSnapshot(_snap(CallState.calling, speakerOn: true));
        await _settle();

        expect(fake.log, ['play:dial']);
      },
    );

    test('настройка «Звуки звонков» выключена → сигналы не играют', () async {
      final fake = _FakeSoundPlayer();
      final c = _container(fake);
      await c.read(callSoundsEnabledProvider.notifier).set(false);

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.calling));
      n.debugEmitSnapshot(_snap(CallState.ringing, incoming: true));
      await _settle();

      expect(fake.log, isEmpty);
    });

    test('тумблер выключили во время входящего → рингтон глохнет', () async {
      final fake = _FakeSoundPlayer();
      final c = _container(fake);

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.ringing, incoming: true));
      await _settle();
      await c.read(callSoundsEnabledProvider.notifier).set(false);
      // В проде пересинхронизацию делает ref.listen на настройку — здесь
      // повторяем её повторным снимком.
      n.debugEmitSnapshot(_snap(CallState.ringing, incoming: true));
      await _settle();

      expect(fake.log, ['play:ring', 'stop']);
    });
  });

  group('PlatformCallSoundPlayer (Android: канал tiho/call)', () {
    test('Android: play → startCallSound(kind), play идемпотентен, stop → '
        'stopCallSound', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();
      final player = PlatformCallSoundPlayer();

      await player.play(CallSound.dial);
      await player.play(CallSound.dial);
      await player.play(CallSound.ring);
      await player.stop();
      await player.stop();

      expect(calls.map((m) => m.method), [
        'startCallSound',
        'startCallSound',
        'stopCallSound',
      ]);
      expect((calls[0].arguments as Map)['kind'], 'dial');
      expect((calls[1].arguments as Map)['kind'], 'ring');
    });

    test('macOS: play/stop — no-op (канал tiho/call молчит)', () async {
      usePlatform(TargetPlatform.macOS);
      final calls = _mockCallChannel();
      final player = PlatformCallSoundPlayer();

      await player.play(CallSound.ring);
      await player.stop();

      expect(calls, isEmpty);
    });
  });

  group('SystemNotifications: канал tiho/call (звуки звонка)', () {
    test('Android: startCallSound передаёт kind', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();

      await SystemNotifications.startCallSound('dial');

      expect(calls.single.method, 'startCallSound');
      expect((calls.single.arguments as Map)['kind'], 'dial');
    });

    test('Android: stopCallSound вызывает stopCallSound', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();

      await SystemNotifications.stopCallSound();

      expect(calls.single.method, 'stopCallSound');
    });

    test('Linux: startCallSound/stopCallSound — no-op', () async {
      usePlatform(TargetPlatform.linux);
      final calls = _mockCallChannel();

      await SystemNotifications.startCallSound('ring');
      await SystemNotifications.stopCallSound();

      expect(calls, isEmpty);
    });
  });
}
