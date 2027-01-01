import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:messenger_client/providers/call_provider.dart';
import 'package:messenger_client/services/call_service.dart';
import 'package:messenger_client/widgets/call_overlay.dart';

/// Тесты экрана звонка (Модуль 4): входящий/исходящий/активный/завершён,
/// видеозвонок (Модуль 3): удалённое видео, PiP превью, кнопки камеры.
///
/// `callProvider` подменяется фейковым notifier'ом (без WebSocket и WebRTC):
/// он отдаёт заданный снимок и записывает нажатия кнопок.
class _FakeCallNotifier extends CallNotifier {
  _FakeCallNotifier(this.initial, {this.local, this.remote})
    : _current = initial;

  final CallSnapshot initial;
  CallSnapshot _current;

  /// Рендереры видео звонка. Настоящие `RTCVideoRenderer` без `initialize()`:
  /// `RTCVideoView` тогда рисует пустой контейнер, платформенные каналы не
  /// трогаются; для теста UI этого достаточно.
  final webrtc.RTCVideoRenderer? local;
  final webrtc.RTCVideoRenderer? remote;

  @override
  webrtc.RTCVideoRenderer? get localRenderer => local;

  @override
  webrtc.RTCVideoRenderer? get remoteRenderer => remote;

  /// Нажатия кнопок: `accept`, `reject`, `end`, `mute:true`, `speaker:true`.
  final List<String> actions = <String>[];

  @override
  CallSnapshot build() => _current;

  /// Обновить снимок (переход состояния в тесте).
  void update(CallSnapshot next) {
    _current = next;
    state = next;
  }

  @override
  Future<void> acceptCall() async => actions.add('accept');

  @override
  Future<void> rejectCall() async => actions.add('reject');

  @override
  Future<void> endCall({String reason = 'hangup'}) async => actions.add('end');

  @override
  Future<void> setMicrophoneMuted(bool muted) async =>
      actions.add('mute:$muted');

  @override
  Future<void> setSpeakerphoneOn(bool enabled) async =>
      actions.add('speaker:$enabled');

  @override
  Future<void> setVideoEnabled(bool enabled) async =>
      actions.add('video:$enabled');

  @override
  Future<void> switchCamera() async => actions.add('switchcam');
}

/// Снимок звонка с указанным состоянием (по умолчанию 1:1 с `alice`).
CallSnapshot _snap(
  CallState state, {
  bool incoming = false,
  String? callId = 'c-1',
  CallEndReason? reason,
  DateTime? connectedAt,
  bool muted = false,
  bool speakerOn = false,
  bool videoCall = false,
  bool videoEnabled = false,
  String cameraFacing = kCameraUser,
  bool remoteVideoActive = false,
  bool localVideoActive = false,
  bool localVideoBlocked = false,
  bool remoteVideoBlocked = false,
  CallConnectionPath? connectionPath,
}) => CallSnapshot(
  state: state,
  callId: callId,
  peerId: 'alice',
  incoming: incoming,
  endReason: reason,
  connectedAt: connectedAt,
  muted: muted,
  speakerOn: speakerOn,
  videoCall: videoCall,
  videoEnabled: videoEnabled,
  cameraFacing: cameraFacing,
  localVideoActive: localVideoActive,
  remoteVideoActive: remoteVideoActive,
  localVideoBlocked: localVideoBlocked,
  remoteVideoBlocked: remoteVideoBlocked,
  connectionPath: connectionPath,
);

/// Кнопка «Переключить камеру» на превью: подпись задаётся `Semantics`
/// (не `Tooltip`: у оверлея звонка нет `Overlay`-предка).
final Finder _pipSwitchLabel = find.byWidgetPredicate(
  (w) => w is Semantics && w.properties.label == 'Переключить камеру',
);

/// Приложение так, как его собирает `main.dart`: оверлей в `builder`
/// поверх навигатора (то есть поверх любого экрана).
Widget _app(_FakeCallNotifier notifier) => ProviderScope(
  overrides: [callProvider.overrideWith(() => notifier)],
  child: MaterialApp(
    builder: (context, child) => Stack(children: [child!, const CallOverlay()]),
    home: const Scaffold(body: Center(child: Text('список чатов'))),
  ),
);

void main() {
  // Кнопка «Динамик» есть только на Android: платформу в widget-тестах
  // задаём через `variant` (ручной debugDefaultTargetPlatformOverride
  // внутри testWidgets ломает проверку инвариантов foundation).
  const androidOnly = TargetPlatformVariant(<TargetPlatform>{
    TargetPlatform.android,
  });
  const linuxOnly = TargetPlatformVariant(<TargetPlatform>{
    TargetPlatform.linux,
  });

  testWidgets('idle — оверлей ничего не показывает', (tester) async {
    final n = _FakeCallNotifier(CallSnapshot.idle);
    await tester.pumpWidget(_app(n));

    expect(find.text('список чатов'), findsOneWidget);
    expect(find.text('Входящий звонок'), findsNothing);
    expect(find.byKey(const Key('call-accept')), findsNothing);
  });

  testWidgets('формат длительности звонка', (tester) async {
    expect(formatCallDuration(const Duration(seconds: 5)), '00:05');
    expect(formatCallDuration(const Duration(minutes: 2, seconds: 9)), '02:09');
    expect(
      formatCallDuration(const Duration(hours: 1, minutes: 2, seconds: 3)),
      '1:02:03',
    );
    expect(formatCallDuration(const Duration(seconds: -5)), '00:00');
  });

  testWidgets('тексты причин завершения', (tester) async {
    expect(callEndReasonText(CallEndReason.hangup), 'Звонок завершён');
    expect(callEndReasonText(null), 'Звонок завершён');
    expect(callEndReasonText(CallEndReason.reject), 'Звонок отклонён');
    expect(callEndReasonText(CallEndReason.timeout), 'Нет ответа');
    expect(callEndReasonText(CallEndReason.offline), 'Собеседник не в сети');
    expect(callEndReasonText(CallEndReason.error), 'Звонок прерван');
  });

  testWidgets('входящий: «звонит…», Принять/Отклонить', (tester) async {
    final n = _FakeCallNotifier(_snap(CallState.ringing, incoming: true));
    await tester.pumpWidget(_app(n));

    expect(find.text('звонит…'), findsOneWidget);
    expect(find.text('Входящий звонок'), findsOneWidget);
    expect(find.byKey(const Key('call-accept')), findsOneWidget);
    expect(find.byKey(const Key('call-decline')), findsOneWidget);

    await tester.tap(find.byKey(const Key('call-accept')));
    await tester.pump();
    expect(n.actions, ['accept']);

    await tester.tap(find.byKey(const Key('call-decline')));
    await tester.pump();
    expect(n.actions, ['accept', 'reject']);
  });

  testWidgets(
    'входящий на заблокированном экране (lifecycle paused): экран звонка '
    'виден, Принять/Отклонить работают',
    (tester) async {
      // Заблокированный экран: activity поднята поверх keyguard полноэкранным
      // уведомлением (звонок на локскрине), жизненный цикл Flutter при этом
      // paused. Оверлей рисуется независимо от lifecycle — пользователь видит
      // «Входящий звонок» и может принять/отклонить без разблокировки.
      final n = _FakeCallNotifier(_snap(CallState.ringing, incoming: true));
      await tester.pumpWidget(_app(n));

      tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'flutter/lifecycle',
        const StringCodec().encodeMessage('AppLifecycleState.paused'),
        (_) {},
      );
      await tester.pump();

      expect(find.text('Входящий звонок'), findsOneWidget);
      expect(find.text('звонит…'), findsOneWidget);
      expect(find.byKey(const Key('call-accept')), findsOneWidget);
      expect(find.byKey(const Key('call-decline')), findsOneWidget);

      await tester.tap(find.byKey(const Key('call-accept')));
      await tester.pump();
      expect(n.actions, ['accept']);

      await tester.tap(find.byKey(const Key('call-decline')));
      await tester.pump();
      expect(n.actions, ['accept', 'reject']);

      // Возвращаем lifecycle, чтобы не влиять на следующие тесты.
      tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'flutter/lifecycle',
        const StringCodec().encodeMessage('AppLifecycleState.resumed'),
        (_) {},
      );
      await tester.pump();
    },
  );

  testWidgets('исходящий: «вызов…», кнопка Отменить → endCall', (tester) async {
    final n = _FakeCallNotifier(_snap(CallState.calling));
    await tester.pumpWidget(_app(n));

    expect(find.text('вызов…'), findsOneWidget);
    expect(find.byKey(const Key('call-cancel')), findsOneWidget);
    expect(find.byKey(const Key('call-accept')), findsNothing);

    await tester.tap(find.byKey(const Key('call-cancel')));
    await tester.pump();
    expect(n.actions, ['end']);
  });

  testWidgets(
    'активный звонок: таймер, микрофон, завершить',
    variant: linuxOnly,
    (tester) async {
      final n = _FakeCallNotifier(
        _snap(
          CallState.connected,
          connectedAt: DateTime.now().subtract(const Duration(seconds: 5)),
        ),
      );
      await tester.pumpWidget(_app(n));

      // Таймер идёт от connectedAt (5 секунд назад → 00:05 или 00:06).
      expect(find.textContaining(RegExp(r'^00:0[56]$')), findsOneWidget);
      expect(find.byKey(const Key('call-mute')), findsOneWidget);
      expect(find.byKey(const Key('call-hangup')), findsOneWidget);
      // На Linux кнопки «Динамик» нет.
      expect(find.byKey(const Key('call-speaker')), findsNothing);

      await tester.tap(find.byKey(const Key('call-mute')));
      await tester.pump();
      expect(n.actions, ['mute:true']);

      await tester.tap(find.byKey(const Key('call-hangup')));
      await tester.pump();
      expect(n.actions, ['mute:true', 'end']);

      // Останавливаем таймер (виджет снимается) — иначе тест «зависнет» на нём.
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('микрофон выключен — иконка mic_off и подпись', (tester) async {
    final n = _FakeCallNotifier(
      _snap(CallState.connected, connectedAt: DateTime.now(), muted: true),
    );
    await tester.pumpWidget(_app(n));

    expect(find.byIcon(Icons.mic_off), findsOneWidget);
    expect(find.text('Включить звук'), findsOneWidget);

    await tester.tap(find.byKey(const Key('call-mute')));
    await tester.pump();
    expect(n.actions, ['mute:false']);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Android: в активном звонке есть кнопка «Динамик»',
    variant: androidOnly,
    (tester) async {
      final n = _FakeCallNotifier(
        _snap(CallState.connected, connectedAt: DateTime.now()),
      );
      await tester.pumpWidget(_app(n));

      expect(find.byKey(const Key('call-speaker')), findsOneWidget);
      await tester.tap(find.byKey(const Key('call-speaker')));
      await tester.pump();
      expect(n.actions, ['speaker:true']);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('путь медиа P2P — подпись в углу экрана звонка', (tester) async {
    final n = _FakeCallNotifier(
      _snap(
        CallState.connected,
        connectedAt: DateTime.now(),
        connectionPath: const CallConnectionPath(
          localType: 'srflx',
          remoteType: 'srflx',
        ),
      ),
    );
    await tester.pumpWidget(_app(n));

    expect(find.byKey(const Key('call-connection-path')), findsOneWidget);
    expect(find.text('P2P (srflx↔srflx)'), findsOneWidget);
    expect(find.byIcon(Icons.swap_horiz), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('путь медиа Relay — текст и иконка релея; без пути бейджа нет', (
    tester,
  ) async {
    final n = _FakeCallNotifier(
      _snap(
        CallState.connected,
        connectedAt: DateTime.now(),
        connectionPath: const CallConnectionPath(
          localType: 'relay',
          remoteType: 'srflx',
        ),
      ),
    );
    await tester.pumpWidget(_app(n));

    expect(find.text('Relay (relay↔srflx)'), findsOneWidget);
    expect(find.byIcon(Icons.cloud_queue), findsOneWidget);

    // Путь ещё не определён — бейдж не показываем.
    n.update(_snap(CallState.connected, connectedAt: DateTime.now()));
    await tester.pump();
    expect(find.byKey(const Key('call-connection-path')), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('ended: плашка с причиной и скрытие через 1.5 с', (tester) async {
    final n = _FakeCallNotifier(
      _snap(CallState.ended, reason: CallEndReason.timeout),
    );
    await tester.pumpWidget(_app(n));

    expect(find.text('Нет ответа'), findsOneWidget);

    // Через 1.5 с плашка исчезает.
    await tester.pump(
      CallOverlay.endedVisible + const Duration(milliseconds: 100),
    );
    await tester.pump();
    expect(find.text('Нет ответа'), findsNothing);
    expect(find.text('список чатов'), findsOneWidget);
  });

  testWidgets('новый звонок после ended снова показывает оверлей', (
    tester,
  ) async {
    final n = _FakeCallNotifier(_snap(CallState.ended, callId: 'c-1'));
    await tester.pumpWidget(_app(n));
    expect(find.text('Звонок завершён'), findsOneWidget);

    await tester.pump(
      CallOverlay.endedVisible + const Duration(milliseconds: 100),
    );
    await tester.pump();
    expect(find.text('Звонок завершён'), findsNothing);

    // Пришёл новый входящий звонок — оверлей снова активен.
    n.update(_snap(CallState.ringing, incoming: true, callId: 'c-2'));
    await tester.pump();
    expect(find.text('звонит…'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  // --- Видеозвонок (docs/video/05, Модуль 3) ---

  /// Рендереры видео для теста (без initialize: платформа не нужна).
  ({webrtc.RTCVideoRenderer local, webrtc.RTCVideoRenderer remote})
  newRenderers() {
    final local = webrtc.RTCVideoRenderer();
    final remote = webrtc.RTCVideoRenderer();
    addTearDown(local.dispose);
    addTearDown(remote.dispose);
    return (local: local, remote: remote);
  }

  testWidgets(
    'видеозвонок: удалённое видео на весь экран, превью и кнопки (Linux)',
    variant: linuxOnly,
    (tester) async {
      final r = newRenderers();
      final n = _FakeCallNotifier(
        _snap(
          CallState.connected,
          connectedAt: DateTime.now(),
          videoCall: true,
          videoEnabled: true,
          localVideoActive: true,
          remoteVideoActive: true,
        ),
        local: r.local,
        remote: r.remote,
      );
      await tester.pumpWidget(_app(n));

      expect(find.byKey(const Key('call-remote-video')), findsOneWidget);
      expect(find.byKey(const Key('call-local-video')), findsOneWidget);
      expect(find.byKey(const Key('call-remote-placeholder')), findsNothing);
      expect(find.byKey(const Key('call-video-header')), findsOneWidget);
      expect(find.text('Видеозвонок'), findsOneWidget);
      expect(find.byKey(const Key('call-mute')), findsOneWidget);
      expect(find.byKey(const Key('call-video-toggle')), findsOneWidget);
      expect(find.byKey(const Key('call-hangup')), findsOneWidget);
      // «Динамик» и переключение камеры на превью — только Android.
      expect(find.byKey(const Key('call-speaker')), findsNothing);
      expect(find.byKey(const Key('call-pip-switch-camera')), findsNothing);
      expect(_pipSwitchLabel, findsNothing);
      // Превью зеркальное и на Linux: камера считается фронтальной.
      final pipView = tester.widget<webrtc.RTCVideoView>(
        find.byKey(const Key('call-local-video-view')),
      );
      expect(pipView.mirror, isTrue, reason: 'фронтальная камера — зеркало');

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('видеозвонок: пока нет удалённого трека — заглушка с именем', (
    tester,
  ) async {
    final r = newRenderers();
    final n = _FakeCallNotifier(
      _snap(
        CallState.connected,
        connectedAt: DateTime.now(),
        videoCall: true,
        videoEnabled: true,
        localVideoActive: true,
      ),
      local: r.local,
      remote: r.remote,
    );
    await tester.pumpWidget(_app(n));

    expect(find.byKey(const Key('call-remote-placeholder')), findsOneWidget);
    expect(find.byKey(const Key('call-remote-video')), findsNothing);
    // Имя собеседника в заглушке (и в шапке — поэтому ищем внутри заглушки).
    expect(
      find.descendant(
        of: find.byKey(const Key('call-remote-placeholder')),
        matching: find.text('alice'),
      ),
      findsOneWidget,
    );
    // Своё превью есть и без удалённого видео.
    expect(find.byKey(const Key('call-local-video')), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('кнопка «Камера»: выключение камеры скрывает превью', (
    tester,
  ) async {
    final r = newRenderers();
    final n = _FakeCallNotifier(
      _snap(
        CallState.connected,
        connectedAt: DateTime.now(),
        videoCall: true,
        videoEnabled: true,
        remoteVideoActive: true,
      ),
      local: r.local,
      remote: r.remote,
    );
    await tester.pumpWidget(_app(n));
    expect(find.byKey(const Key('call-local-video')), findsOneWidget);

    // Камера выключена: превью нет, иконка videocam_off, подпись «Камера выкл».
    n.update(
      _snap(
        CallState.connected,
        connectedAt: DateTime.now(),
        videoCall: true,
        videoEnabled: false,
        remoteVideoActive: true,
      ),
    );
    await tester.pump();
    expect(find.byKey(const Key('call-local-video')), findsNothing);
    expect(find.byIcon(Icons.videocam_off), findsOneWidget);
    expect(find.text('Камера выкл'), findsOneWidget);

    // Нажатие просит включить камеру обратно.
    await tester.tap(find.byKey(const Key('call-video-toggle')));
    await tester.pump();
    expect(n.actions, ['video:true']);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'кнопка «Камера» при включённой камере → setVideoEnabled(false)',
    (tester) async {
      final r = newRenderers();
      final n = _FakeCallNotifier(
        _snap(
          CallState.connected,
          connectedAt: DateTime.now(),
          videoCall: true,
          videoEnabled: true,
          localVideoActive: true,
        ),
        local: r.local,
        remote: r.remote,
      );
      await tester.pumpWidget(_app(n));

      // Камера включена: иконка videocam, подпись «Камера».
      expect(find.byIcon(Icons.videocam), findsOneWidget);
      expect(find.text('Камера'), findsOneWidget);

      await tester.tap(find.byKey(const Key('call-video-toggle')));
      await tester.pump();
      expect(n.actions, ['video:false']);
      // Тип звонка не меняется: превью и кнопка на месте до нового снимка.
      expect(find.byKey(const Key('call-local-video')), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Android: «Динамик» в панели, переключение камеры — на превью; зеркало',
    variant: androidOnly,
    (tester) async {
      final r = newRenderers();
      final n = _FakeCallNotifier(
        _snap(
          CallState.connected,
          connectedAt: DateTime.now(),
          videoCall: true,
          videoEnabled: true,
          localVideoActive: true,
        ),
        local: r.local,
        remote: r.remote,
      );
      await tester.pumpWidget(_app(n));

      expect(find.byKey(const Key('call-speaker')), findsOneWidget);
      // В нижней панели переключателя камеры больше нет.
      expect(find.byKey(const Key('call-switch-camera')), findsNothing);
      expect(find.text('Переключить'), findsNothing);
      // Кнопка переключения — внутри превью, в его правом верхнем углу.
      final pipSwitch = find.byKey(const Key('call-pip-switch-camera'));
      expect(
        find.descendant(
          of: find.byKey(const Key('call-local-video')),
          matching: pipSwitch,
        ),
        findsOneWidget,
      );
      expect(_pipSwitchLabel, findsOneWidget);
      expect(pipSwitch.hitTestable(), findsOneWidget);
      // Маленькая: 28–32 dp.
      final btnSize = tester.getSize(pipSwitch);
      expect(btnSize.width, inInclusiveRange(28, 32));
      expect(btnSize.height, inInclusiveRange(28, 32));
      // Угол превью — правый верхний.
      final pipRect = tester.getRect(
        find.byKey(const Key('call-local-video-pip')),
      );
      final btnRect = tester.getRect(pipSwitch);
      expect(btnRect.right, lessThanOrEqualTo(pipRect.right));
      expect(btnRect.top - pipRect.top, lessThanOrEqualTo(8));

      // Фронтальная камера — зеркальное превью. Кнопка зеркалу не подлежит:
      // она сосед `RTCVideoView` в Stack, а не его потомок.
      webrtc.RTCVideoView pipView() => tester.widget<webrtc.RTCVideoView>(
        find.byKey(const Key('call-local-video-view')),
      );
      expect(pipView().mirror, isTrue);
      expect(
        find.descendant(
          of: find.byKey(const Key('call-local-video-view')),
          matching: pipSwitch,
        ),
        findsNothing,
        reason: 'кнопка вне зеркального RTCVideoView',
      );

      await tester.tap(pipSwitch);
      await tester.pump();
      expect(n.actions, ['switchcam']);

      // Тыловая камера — без зеркала.
      n.update(
        _snap(
          CallState.connected,
          connectedAt: DateTime.now(),
          videoCall: true,
          videoEnabled: true,
          cameraFacing: kCameraEnvironment,
          localVideoActive: true,
        ),
      );
      await tester.pump();
      expect(pipView().mirror, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Android: тап по кнопке на превью не запускает перетаскивание окна',
    variant: androidOnly,
    (tester) async {
      final r = newRenderers();
      final n = _FakeCallNotifier(
        _snap(
          CallState.connected,
          connectedAt: DateTime.now(),
          videoCall: true,
          videoEnabled: true,
          localVideoActive: true,
          remoteVideoActive: true,
        ),
        local: r.local,
        remote: r.remote,
      );
      await tester.pumpWidget(_app(n));

      AnimatedPositioned pip() => tester.widget<AnimatedPositioned>(
        find.byKey(const Key('call-local-video-pip')),
      );
      final left = pip().left;
      final top = pip().top;
      // В покое окно анимируется (180 мс), при перетаскивании едет без
      // анимации (`Duration.zero`) — длительность и есть индикатор drag.
      final idleDuration = pip().duration;

      await tester.tap(find.byKey(const Key('call-pip-switch-camera')));
      await tester.pump();

      // Тап ушёл в кнопку (gesture arena отдала его tap, а не pan превью).
      expect(n.actions, ['switchcam']);
      expect(pip().left, left, reason: 'окно не сдвинулось');
      expect(pip().top, top, reason: 'окно не сдвинулось');
      expect(pip().duration, idleDuration, reason: 'drag не начинался');

      // Перетаскивание самого превью работает как раньше.
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('call-local-video-view'))),
      );
      await gesture.moveBy(const Offset(-30, -20));
      await tester.pump();
      await gesture.moveBy(const Offset(-60, -40));
      await tester.pump();
      expect(pip().left, lessThan(left!));
      expect(pip().duration, Duration.zero, reason: 'окно в режиме drag');
      await gesture.up();
      await tester.pump();

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Android: камера выключена — превью и кнопки переключения нет',
    variant: androidOnly,
    (tester) async {
      final r = newRenderers();
      final n = _FakeCallNotifier(
        _snap(
          CallState.connected,
          connectedAt: DateTime.now(),
          videoCall: true,
          videoEnabled: false,
          remoteVideoActive: true,
        ),
        local: r.local,
        remote: r.remote,
      );
      await tester.pumpWidget(_app(n));

      // PiP скрыт вместе с камерой — кнопка переключения тоже.
      expect(find.byKey(const Key('call-local-video')), findsNothing);
      expect(find.byKey(const Key('call-pip-switch-camera')), findsNothing);
      expect(_pipSwitchLabel, findsNothing);
      // Остальные кнопки на месте.
      expect(find.byKey(const Key('call-mute')), findsOneWidget);
      expect(find.byKey(const Key('call-speaker')), findsOneWidget);
      expect(find.byKey(const Key('call-hangup')), findsOneWidget);

      // Камера вернулась — вернулись превью и кнопка на нём.
      n.update(
        _snap(
          CallState.connected,
          connectedAt: DateTime.now(),
          videoCall: true,
          videoEnabled: true,
          localVideoActive: true,
          remoteVideoActive: true,
        ),
      );
      await tester.pump();
      expect(find.byKey(const Key('call-pip-switch-camera')), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Android: нижняя панель — 4 кнопки; на узком экране отступы сжимаются',
    variant: androidOnly,
    (tester) async {
      final r = newRenderers();
      final n = _FakeCallNotifier(
        _snap(
          CallState.connected,
          connectedAt: DateTime.now(),
          videoCall: true,
          videoEnabled: true,
          remoteVideoActive: true,
        ),
        local: r.local,
        remote: r.remote,
      );
      await tester.pumpWidget(_app(n));

      for (final key in const [
        'call-mute',
        'call-video-toggle',
        'call-speaker',
        'call-hangup',
      ]) {
        expect(find.byKey(Key(key)), findsOneWidget, reason: key);
      }
      double gap() =>
          tester.getRect(find.byKey(const Key('call-video-toggle'))).left -
          tester.getRect(find.byKey(const Key('call-mute'))).right;
      expect(gap(), 16, reason: 'на широком экране обычные отступы');

      // Узкий экран (компактный Android): отступы между кнопками вдвое меньше.
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_app(n));
      expect(gap(), 8);
      expect(tester.takeException(), isNull, reason: 'панель не переполняется');

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('превью: по умолчанию справа сверху, перетаскивание и snap', (
    tester,
  ) async {
    final r = newRenderers();
    final n = _FakeCallNotifier(
      _snap(
        CallState.connected,
        connectedAt: DateTime.now(),
        videoCall: true,
        videoEnabled: true,
        localVideoActive: true,
        remoteVideoActive: true,
      ),
      local: r.local,
      remote: r.remote,
    );
    await tester.pumpWidget(_app(n));

    AnimatedPositioned pip() => tester.widget<AnimatedPositioned>(
      find.byKey(const Key('call-local-video-pip')),
    );
    // По умолчанию — правый верхний угол (подальше от кнопок внизу).
    final rightEdge = pip().left!;
    expect(rightEdge, greaterThan(300));
    expect(pip().top, 12);
    expect(pip().width, 100);
    expect(pip().height, 150);

    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const Key('call-local-video-view'))),
    );
    // Первый сдвиг преодолевает порог pan, дальше окно идёт за пальцем.
    await gesture.moveBy(const Offset(-30, -20));
    await tester.pump();
    await gesture.moveBy(const Offset(-60, -40));
    await tester.pump();
    expect(pip().left, lessThan(rightEdge));

    // Уводим далеко за левый верхний край — окно упирается в отступ.
    await gesture.moveBy(const Offset(-800, -600));
    await tester.pump();
    expect(pip().left, 12);
    expect(pip().top, 12);

    // Отпустили — прилипает к ближайшему (левому верхнему) углу.
    await gesture.up();
    await tester.pumpAndSettle();
    expect(pip().left, 12);
    expect(pip().top, 12);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'превью: после перетаскивания вниз-вправо липнет к нижнему углу',
    (tester) async {
      final r = newRenderers();
      final n = _FakeCallNotifier(
        _snap(
          CallState.connected,
          connectedAt: DateTime.now(),
          videoCall: true,
          videoEnabled: true,
          localVideoActive: true,
        ),
        local: r.local,
        remote: r.remote,
      );
      await tester.pumpWidget(_app(n));

      AnimatedPositioned pip() => tester.widget<AnimatedPositioned>(
        find.byKey(const Key('call-local-video-pip')),
      );
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('call-local-video-view'))),
      );
      await gesture.moveBy(const Offset(0, 20));
      await tester.pump();
      await gesture.moveBy(const Offset(0, 400));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      // Нижний правый угол: та же правая граница, но низ экрана.
      expect(pip().left, greaterThan(300));
      final screenHeight =
          tester.view.physicalSize.height / tester.view.devicePixelRatio;
      expect(pip().top! + pip().height!, lessThanOrEqualTo(screenHeight));
      expect(pip().top!, greaterThan(300));

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'превью: из середины экрана липнет к ближайшему углу (снап по сторонам)',
    (tester) async {
      final r = newRenderers();
      final n = _FakeCallNotifier(
        _snap(
          CallState.connected,
          connectedAt: DateTime.now(),
          videoCall: true,
          videoEnabled: true,
          localVideoActive: true,
        ),
        local: r.local,
        remote: r.remote,
      );
      await tester.pumpWidget(_app(n));

      AnimatedPositioned pip() => tester.widget<AnimatedPositioned>(
        find.byKey(const Key('call-local-video-pip')),
      );
      const margin = 12.0;
      const pipW = 100.0;
      const pipH = 150.0;
      final screenW =
          tester.view.physicalSize.width / tester.view.devicePixelRatio;
      final screenH =
          tester.view.physicalSize.height / tester.view.devicePixelRatio;
      final maxLeft = screenW - pipW - margin;
      final maxTop = screenH - pipH - margin;

      // Уводим окно в середину экрана (не к краям) и отпускаем.
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('call-local-video-view'))),
      );
      await gesture.moveBy(const Offset(-30, -20));
      await tester.pump();
      await gesture.moveBy(const Offset(-420, 250));
      await tester.pump();
      final dragged = pip();
      expect(dragged.left, greaterThan(margin));
      expect(dragged.left, lessThan(maxLeft));
      expect(dragged.top, greaterThan(margin));
      expect(dragged.top, lessThan(maxTop));

      await gesture.up();
      await tester.pumpAndSettle();
      // Прилипает к ближайшей стороне по каждой оси.
      expect(
        pip().left,
        dragged.left! > (maxLeft + margin) / 2 ? maxLeft : margin,
      );
      expect(pip().top, dragged.top! > (maxTop + margin) / 2 ? maxTop : margin);
      // Размер окна не меняется при перетаскивании и снапе.
      expect(pip().width, pipW);
      expect(pip().height, pipH);

      // Второе перетаскивание в противоположную четверть — меняет угол.
      final second = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('call-local-video-view'))),
      );
      await second.moveBy(const Offset(30, -20));
      await tester.pump();
      await second.moveBy(const Offset(420, -250));
      await tester.pump();
      final dragged2 = pip();
      expect(dragged2.left, greaterThan(margin));
      expect(dragged2.left, lessThan(maxLeft));
      expect(dragged2.top, greaterThan(margin));
      expect(dragged2.top, lessThan(maxTop));
      await second.up();
      await tester.pumpAndSettle();
      expect(
        pip().left,
        dragged2.left! > (maxLeft + margin) / 2 ? maxLeft : margin,
      );
      expect(
        pip().top,
        dragged2.top! > (maxTop + margin) / 2 ? maxTop : margin,
      );
      expect(pip().width, pipW);
      expect(pip().height, pipH);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('исходящий видеозвонок: «Исходящий видеозвонок», Отменить', (
    tester,
  ) async {
    final r = newRenderers();
    final n = _FakeCallNotifier(
      _snap(CallState.calling, videoCall: true, videoEnabled: true),
      local: r.local,
      remote: r.remote,
    );
    await tester.pumpWidget(_app(n));

    expect(find.text('Исходящий видеозвонок'), findsOneWidget);
    expect(find.byKey(const Key('call-remote-placeholder')), findsOneWidget);
    expect(find.byKey(const Key('call-local-video')), findsOneWidget);
    expect(find.byKey(const Key('call-cancel')), findsOneWidget);
    expect(find.byKey(const Key('call-hangup')), findsNothing);

    await tester.tap(find.byKey(const Key('call-cancel')));
    await tester.pump();
    expect(n.actions, ['end']);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'аудиозвонок не меняется: видео-виджетов нет даже с рендерерами',
    (tester) async {
      final r = newRenderers();
      final n = _FakeCallNotifier(
        _snap(
          CallState.connected,
          connectedAt: DateTime.now(),
          localVideoActive: true,
          remoteVideoActive: true,
        ),
        local: r.local,
        remote: r.remote,
      );
      await tester.pumpWidget(_app(n));

      expect(find.byKey(const Key('call-remote-video')), findsNothing);
      expect(find.byKey(const Key('call-local-video')), findsNothing);
      expect(find.byKey(const Key('call-video-toggle')), findsNothing);
      expect(find.byKey(const Key('call-mute')), findsOneWidget);
      expect(find.byKey(const Key('call-hangup')), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('видеозвонок: бейдж пути медиа — в левом нижнем углу', (
    tester,
  ) async {
    final r = newRenderers();
    final n = _FakeCallNotifier(
      _snap(
        CallState.connected,
        connectedAt: DateTime.now(),
        videoCall: true,
        videoEnabled: true,
        remoteVideoActive: true,
        connectionPath: const CallConnectionPath(
          localType: 'srflx',
          remoteType: 'srflx',
        ),
      ),
      local: r.local,
      remote: r.remote,
    );
    await tester.pumpWidget(_app(n));

    final badge = find.byKey(const Key('call-connection-path'));
    expect(badge, findsOneWidget);
    final positioned = tester.widget<Positioned>(
      find.ancestor(of: badge, matching: find.byType(Positioned)).first,
    );
    expect(positioned.left, 12);
    expect(positioned.right, isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  // --- Уведомления «видео нет» (детект по счётчикам кадров) ---

  testWidgets('камера недоступна: баннер, превью скрыто, звонок продолжается', (
    tester,
  ) async {
    final r = newRenderers();
    final n = _FakeCallNotifier(
      _snap(
        CallState.connected,
        connectedAt: DateTime.now(),
        videoCall: true,
        videoEnabled: false,
        localVideoBlocked: true,
        remoteVideoActive: true,
      ),
      local: r.local,
      remote: r.remote,
    );
    await tester.pumpWidget(_app(n));

    expect(find.byKey(const Key('call-local-video-blocked')), findsOneWidget);
    expect(find.text(kLocalVideoBlockedNotice), findsOneWidget);
    // Превью нет (камера выключена), но удалённое видео и кнопки на месте.
    expect(find.byKey(const Key('call-local-video')), findsNothing);
    expect(find.byKey(const Key('call-remote-video')), findsOneWidget);
    expect(find.text('Камера выкл'), findsOneWidget);
    expect(find.byKey(const Key('call-hangup')), findsOneWidget);
    expect(find.byKey(const Key('call-remote-video-blocked')), findsNothing);

    // Камера снова даёт кадры — уведомление исчезает, превью вернулось.
    n.update(
      _snap(
        CallState.connected,
        connectedAt: DateTime.now(),
        videoCall: true,
        videoEnabled: true,
        localVideoActive: true,
        remoteVideoActive: true,
      ),
    );
    await tester.pump();
    expect(find.byKey(const Key('call-local-video-blocked')), findsNothing);
    expect(find.text(kLocalVideoBlockedNotice), findsNothing);
    expect(find.byKey(const Key('call-local-video')), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('видео собеседника не приходит: заглушка и баннер', (
    tester,
  ) async {
    final r = newRenderers();
    final n = _FakeCallNotifier(
      _snap(
        CallState.connected,
        connectedAt: DateTime.now(),
        videoCall: true,
        videoEnabled: true,
        localVideoActive: true,
        remoteVideoBlocked: true,
      ),
      local: r.local,
      remote: r.remote,
    );
    await tester.pumpWidget(_app(n));

    expect(find.byKey(const Key('call-remote-video-blocked')), findsOneWidget);
    expect(find.text(kRemoteVideoBlockedNotice), findsOneWidget);
    // Вместо видео — заглушка с именем собеседника; своё превью работает.
    expect(find.byKey(const Key('call-remote-placeholder')), findsOneWidget);
    expect(find.byKey(const Key('call-remote-video')), findsNothing);
    expect(find.byKey(const Key('call-local-video')), findsOneWidget);
    expect(find.byKey(const Key('call-local-video-blocked')), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('оба уведомления одновременно: два баннера в шапке', (
    tester,
  ) async {
    final r = newRenderers();
    final n = _FakeCallNotifier(
      _snap(
        CallState.connected,
        connectedAt: DateTime.now(),
        videoCall: true,
        videoEnabled: false,
        localVideoBlocked: true,
        remoteVideoBlocked: true,
      ),
      local: r.local,
      remote: r.remote,
    );
    await tester.pumpWidget(_app(n));

    expect(find.byKey(const Key('call-video-header')), findsOneWidget);
    expect(find.text(kLocalVideoBlockedNotice), findsOneWidget);
    expect(find.text(kRemoteVideoBlockedNotice), findsOneWidget);
    expect(find.byKey(const Key('call-remote-placeholder')), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('аудиозвонок: баннеров «видео нет» нет даже с флагами', (
    tester,
  ) async {
    final n = _FakeCallNotifier(
      _snap(
        CallState.connected,
        connectedAt: DateTime.now(),
        localVideoBlocked: true,
        remoteVideoBlocked: true,
      ),
    );
    await tester.pumpWidget(_app(n));

    expect(find.text(kLocalVideoBlockedNotice), findsNothing);
    expect(find.text(kRemoteVideoBlockedNotice), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  // --- Входящий видеозвонок (docs/video/06, Модуль 4) ---

  testWidgets('входящий видеозвонок: «Входящий видеозвонок» и иконка камеры', (
    tester,
  ) async {
    final n = _FakeCallNotifier(
      _snap(CallState.ringing, incoming: true, videoCall: true),
    );
    await tester.pumpWidget(_app(n));

    expect(find.text('Входящий видеозвонок'), findsOneWidget);
    expect(find.text('Входящий звонок'), findsNothing);
    expect(find.byIcon(Icons.videocam), findsOneWidget);
    expect(find.text('звонит…'), findsOneWidget);
    expect(find.byKey(const Key('call-accept')), findsOneWidget);
    expect(find.byKey(const Key('call-decline')), findsOneWidget);
    // Видео-UI (удалённое видео, превью) до принятия не показываем.
    expect(find.byKey(const Key('call-remote-video')), findsNothing);
    expect(find.byKey(const Key('call-local-video')), findsNothing);

    // «Принять» — сервис сам захватит камеру (входящий offer с video).
    await tester.tap(find.byKey(const Key('call-accept')));
    await tester.pump();
    expect(n.actions, ['accept']);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('входящий аудиозвонок: подпись без иконки камеры', (
    tester,
  ) async {
    final n = _FakeCallNotifier(_snap(CallState.ringing, incoming: true));
    await tester.pumpWidget(_app(n));

    expect(find.text('Входящий звонок'), findsOneWidget);
    expect(find.text('Входящий видеозвонок'), findsNothing);
    expect(find.byIcon(Icons.videocam), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
