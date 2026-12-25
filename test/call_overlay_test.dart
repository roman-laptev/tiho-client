import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/providers/call_provider.dart';
import 'package:messenger_client/services/call_service.dart';
import 'package:messenger_client/widgets/call_overlay.dart';

/// Тесты экрана звонка (Модуль 4): входящий/исходящий/активный/завершён.
///
/// `callProvider` подменяется фейковым notifier'ом (без WebSocket и WebRTC):
/// он отдаёт заданный снимок и записывает нажатия кнопок.
class _FakeCallNotifier extends CallNotifier {
  _FakeCallNotifier(this.initial) : _current = initial;

  final CallSnapshot initial;
  CallSnapshot _current;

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
  connectionPath: connectionPath,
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
}
