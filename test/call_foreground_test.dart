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

/// Тесты Модуля 5 (Android-специфика звонков):
/// - канал `tiho/call`: `startCallForeground` / `stopCallForeground` — FGS
///   активного звонка (тип `microphone`), только на Android;
/// - `CallNotifier`: FGS поднимается при входе в `connected` и опускается при
///   уходе из него (завершение/отбой/обрыв);
/// - `getInitialCallAction` — кнопка «Принять» уведомления о входящем на
///   холодном старте (Android), `callAction` с `hangup` — кнопка «Завершить»
///   у активного звонка.

/// `CallNotifier` без WebSocket: подписки базового `build` в тесте не нужны —
/// снимки звонка подаём вручную через `debugEmitSnapshot`.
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
  bool videoCall = false,
}) => CallSnapshot(
  state: state,
  callId: callId,
  peerId: 'alice',
  incoming: incoming,
  videoCall: videoCall,
);

/// Контейнер с подменёнными провайдерами: профили — из памяти, БД не нужна.
ProviderContainer _container({Map<String, Profile> profiles = const {}}) {
  final c = ProviderContainer(
    overrides: [
      callProvider.overrideWith(() => _TestCallNotifier()),
      profilesProvider.overrideWith((ref) => Stream.value(profiles)),
      databaseProvider.overrideWithValue(null),
    ],
  );
  addTearDown(c.dispose);
  return c;
}

/// Перехватывает вызовы канала FGS активного звонка `tiho/call`.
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

/// Перехватывает вызовы канала уведомлений `tiho/notifications`.
/// [initialCallAction] — ответ на getInitialCallAction (кнопка «Принять»).
List<MethodCall> _mockNotificationsChannel({
  Map<String, Object>? initialCallAction,
}) {
  final calls = <MethodCall>[];
  const channel = MethodChannel('tiho/notifications');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    calls.add(call);
    if (call.method == 'requestPermission') return true;
    if (call.method == 'getInitialCallAction') return initialCallAction;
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

  setUp(() {
    SystemNotifications.debugResetPermission();
    SystemNotifications.debugResetPlugin();
  });

  Profile profile(String id, String name) => Profile(
    clientId: id,
    displayName: name,
    avatarVersion: '',
    lastKnownAvatarVersion: '',
  );

  group('CallNotifier: FGS активного звонка (Android)', () {
    test(
      'вход в connected поднимает FGS с callId и именем собеседника',
      () async {
        usePlatform(TargetPlatform.android);
        final calls = _mockCallChannel();
        final c = _container(profiles: {'alice': profile('alice', 'Алиса')});
        // Stream.value асинхронен — подписываемся и ждём, чтобы имя было готово.
        c.listen(profilesProvider, (_, __) {});
        await _settle();

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(_snap(CallState.calling));
        n.debugEmitSnapshot(_snap(CallState.connected));
        await _settle();

        final start = calls.where((m) => m.method == 'startCallForeground');
        expect(start, hasLength(1));
        final args = Map<String, dynamic>.from(start.single.arguments as Map);
        expect(args['callId'], 'c-1');
        expect(args['peerName'], 'Алиса');
        // Аудиозвонок — FGS-тип только microphone.
        expect(args['video'], isFalse);
      },
    );

    test(
      'видеозвонок: FGS поднимается с video: true (тип camera|microphone)',
      () async {
        usePlatform(TargetPlatform.android);
        final calls = _mockCallChannel();
        final c = _container(profiles: {'alice': profile('alice', 'Алиса')});
        c.listen(profilesProvider, (_, __) {});
        await _settle();

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(_snap(CallState.calling, videoCall: true));
        n.debugEmitSnapshot(_snap(CallState.connected, videoCall: true));
        await _settle();

        final start = calls
            .where((m) => m.method == 'startCallForeground')
            .single;
        final args = Map<String, dynamic>.from(start.arguments as Map);
        expect(args['video'], isTrue);
      },
    );

    test('завершение звонка (connected → ended) опускает FGS', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.connected));
      await _settle();
      n.debugEmitSnapshot(_snap(CallState.ended));
      await _settle();

      // Только методы FGS: рядом идут вызовы датчика приближения (отдельная
      // группа тестов в call_proximity_test.dart).
      expect(
        calls.map((m) => m.method).where((m) => m.endsWith('CallForeground')),
        ['startCallForeground', 'stopCallForeground'],
      );
    });

    test(
      'повторный снимок connected (тот же callId) не перезапускает FGS',
      () async {
        usePlatform(TargetPlatform.android);
        final calls = _mockCallChannel();
        final c = _container();

        final n = c.read(callProvider.notifier);
        n.debugEmitSnapshot(_snap(CallState.connected));
        n.debugEmitSnapshot(_snap(CallState.connected, callId: 'c-1'));
        // Смена muted/speaker — тоже connected, FGS не трогаем.
        n.debugEmitSnapshot(
          const CallSnapshot(
            state: CallState.connected,
            callId: 'c-1',
            peerId: 'alice',
            muted: true,
            speakerOn: true,
          ),
        );
        await _settle();

        expect(
          calls.where((m) => m.method == 'startCallForeground'),
          hasLength(1),
        );
      },
    );

    test('Linux: FGS звонка не вызывается (канал tiho/call молчит)', () async {
      usePlatform(TargetPlatform.linux);
      final calls = _mockCallChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.connected));
      n.debugEmitSnapshot(_snap(CallState.ended));
      await _settle();

      expect(calls, isEmpty);
    });

    test('обрыв связи (connected → idle) опускает FGS', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();
      final c = _container();

      final n = c.read(callProvider.notifier);
      n.debugEmitSnapshot(_snap(CallState.connected));
      n.debugEmitSnapshot(CallSnapshot.idle);
      await _settle();

      expect(
        calls.map((m) => m.method).where((m) => m.endsWith('CallForeground')),
        ['startCallForeground', 'stopCallForeground'],
      );
    });
  });

  group('SystemNotifications: канал tiho/call', () {
    test('Android: startCallForeground передаёт callId и имя', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();

      await SystemNotifications.startCallForeground(
        callId: 'c-5',
        peerName: 'Bobbi',
      );

      final start = calls.single;
      expect(start.method, 'startCallForeground');
      final args = Map<String, dynamic>.from(start.arguments as Map);
      expect(args['callId'], 'c-5');
      expect(args['peerName'], 'Bobbi');
    });

    test('Android: stopCallForeground вызывает stopCallForeground', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel();

      await SystemNotifications.stopCallForeground();

      expect(calls.single.method, 'stopCallForeground');
    });

    test('Linux: startCallForeground/stopCallForeground — no-op', () async {
      usePlatform(TargetPlatform.linux);
      final calls = _mockCallChannel();

      await SystemNotifications.startCallForeground(
        callId: 'c-5',
        peerName: 'Bobbi',
      );
      await SystemNotifications.stopCallForeground();

      expect(calls, isEmpty);
    });
  });

  group('Android: кнопки уведомления о звонке', () {
    test(
      'getInitialCallAction (холодный старт по «Принять») → onCallAction',
      () async {
        usePlatform(TargetPlatform.android);
        _mockNotificationsChannel(
          initialCallAction: {'action': 'accept', 'callId': 'c-9'},
        );
        final actions = <String>[];
        SystemNotifications.init(
          onTap: (_) {},
          onCallAction: (action, callId) => actions.add('$action:$callId'),
        );
        await _settle();

        expect(actions, ['accept:c-9']);
      },
    );

    test('getInitialCallAction пустой — onCallAction не вызывается', () async {
      usePlatform(TargetPlatform.android);
      _mockNotificationsChannel();
      final actions = <String>[];
      SystemNotifications.init(
        onTap: (_) {},
        onCallAction: (action, callId) => actions.add('$action:$callId'),
      );
      await _settle();

      expect(actions, isEmpty);
    });

    test(
      'callAction «hangup» из канала (кнопка «Завершить») → onCallAction',
      () async {
        usePlatform(TargetPlatform.android);
        _mockNotificationsChannel();
        final actions = <String>[];
        SystemNotifications.init(
          onTap: (_) {},
          onCallAction: (action, callId) => actions.add('$action:$callId'),
        );

        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
              'tiho/notifications',
              const StandardMethodCodec().encodeMethodCall(
                const MethodCall('callAction', <String, String>{
                  'action': 'hangup',
                  'callId': 'c-3',
                }),
              ),
              (_) {},
            );

        expect(actions, ['hangup:c-3']);
      },
    );
  });
}
