import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:messenger_client/services/call_service.dart';

/// Тесты голосовых звонков (Модуль 3, docs/calls/05-module-3-webrtc-client.md).
///
/// Реальный WebRTC не поднимается: [CallRtc] подменяется фейком, кадры
/// signaling'а складываются в список. Таймеры — короткие (50 мс), чтобы
/// проверять 30-секундные таймауты без ожидания.

/// Фейковый WebRTC: пишет вызовы и позволяет тесту «дёргать» события.
class _FakeRtc implements CallRtc {
  /// Эмулировать локальный ICE-кандидат прямо в setLocalDescription.
  bool emitIceOnLocalDescription = false;

  @override
  void Function(Map<String, dynamic> candidate)? onIceCandidate;

  @override
  void Function(webrtc.MediaStream stream)? onRemoteStream;

  @override
  void Function(String state)? onConnectionState;

  final List<String> calls = <String>[];
  final List<Map<String, dynamic>> remoteCandidates = <Map<String, dynamic>>[];
  String? lastLocalSdp;
  String? lastRemoteSdp;
  int audioStarts = 0;
  bool closed = false;
  bool? lastMuted;
  bool? lastSpeaker;
  int muteCalls = 0;
  int speakerCalls = 0;

  /// Эмулировать ошибку платформы при mute (проверка «не роняем звонок»).
  bool throwOnMute = false;

  @override
  Future<void> startLocalAudio() async {
    audioStarts++;
  }

  @override
  Future<String> createOffer() async {
    calls.add('createOffer');
    return 'offer-sdp';
  }

  @override
  Future<String> createAnswer() async {
    calls.add('createAnswer');
    return 'answer-sdp';
  }

  @override
  Future<void> setLocalDescription(String sdp, String type) async {
    calls.add('setLocal:$type');
    lastLocalSdp = sdp;
    if (emitIceOnLocalDescription) emitLocalIce('cand-early');
  }

  @override
  Future<void> setRemoteDescription(String sdp, String type) async {
    calls.add('setRemote:$type');
    lastRemoteSdp = sdp;
  }

  @override
  Future<void> addIceCandidate(Map<String, dynamic> candidate) async {
    remoteCandidates.add(candidate);
  }

  @override
  Future<void> setMicrophoneMuted(bool muted) async {
    muteCalls++;
    lastMuted = muted;
    if (throwOnMute) throw StateError('mute failed');
  }

  @override
  Future<void> setSpeakerphoneOn(bool enabled) async {
    speakerCalls++;
    lastSpeaker = enabled;
  }

  @override
  Future<void> close() async {
    closed = true;
  }

  /// Событие платформы: собран локальный ICE-кандидат.
  void emitLocalIce(String candidate) => onIceCandidate?.call(<String, dynamic>{
    'candidate': candidate,
    'sdpMid': '0',
    'sdpMLineIndex': 0,
  });

  /// Событие платформы: состояние соединения (`connected`, `failed`, ...).
  void emitState(String st) => onConnectionState?.call(st);
}

class _Harness {
  final List<Map<String, dynamic>> sent = <Map<String, dynamic>>[];
  final List<_FakeRtc> rtcs = <_FakeRtc>[];
  late final CallService service;
  CallSnapshot? lastSnapshot;

  /// Кадры указанного типа в порядке отправки.
  List<Map<String, dynamic>> framesOf(String type) =>
      sent.where((f) => f['type'] == type).toList();

  /// Индекс кадра указанного типа в общем списке отправленных.
  int indexOf(String type) => sent.indexWhere((f) => f['type'] == type);
}

_Harness _harness({
  Duration timeout = const Duration(seconds: 30),
  Duration connectTimeout = const Duration(seconds: 30),
  bool emitIceOnLocalDescription = false,
}) {
  final h = _Harness();
  h.service = CallService(
    send: (frame) {
      h.sent.add(frame);
      return true;
    },
    createRtc: (cfg) {
      final rtc = _FakeRtc()
        ..emitIceOnLocalDescription = emitIceOnLocalDescription;
      h.rtcs.add(rtc);
      return rtc;
    },
    iceConfiguration: () => buildIceConfiguration(
      urls: const <String>['stun:turn.test:3478'],
      clientId: 'me',
      token: 'secret',
      fallbackHost: 'srv.test',
    ),
    timeout: timeout,
    connectTimeout: connectTimeout,
  );
  h.service.onChanged = (snap) => h.lastSnapshot = snap;
  addTearDown(h.service.dispose);
  return h;
}

/// SDP-заглушка кадра (содержимое для логики сервиса не важно).
const String _sdp = 'v=0\r\n';

void main() {
  group('buildIceConfiguration', () {
    test('URL из auth_ok: STUN без creds, TURN с clientId и токеном', () {
      final cfg = buildIceConfiguration(
        urls: const <String>[
          'stun:turn.test:3478',
          'turn:turn.test:3478?transport=udp',
        ],
        clientId: 'alice',
        token: 'tok',
        fallbackHost: 'srv.test',
      );
      final servers = cfg['iceServers'] as List<Map<String, dynamic>>;
      expect(servers, hasLength(2));
      expect(servers[0]['urls'], ['stun:turn.test:3478']);
      expect(servers[0].containsKey('username'), isFalse);
      expect(servers[1]['urls'], ['turn:turn.test:3478?transport=udp']);
      expect(servers[1]['username'], 'alice');
      expect(servers[1]['credential'], 'tok');
      expect(cfg['iceTransportPolicy'], 'all');
      expect(cfg['sdpSemantics'], 'unified-plan');
    });

    test('пустой список → фолбэк stun/turn на host:3478', () {
      final cfg = buildIceConfiguration(
        urls: const <String>[],
        clientId: 'alice',
        token: 'tok',
        fallbackHost: 'srv.test',
      );
      final servers = cfg['iceServers'] as List<Map<String, dynamic>>;
      expect(servers[0]['urls'], ['stun:srv.test:3478']);
      expect(servers[1]['urls'], ['turn:srv.test:3478?transport=udp']);
      expect(servers[1]['username'], 'alice');
    });

    test('только TURN → одна группа с credentials', () {
      final cfg = buildIceConfiguration(
        urls: const <String>['turn:h:3478?transport=tcp'],
        clientId: 'bob',
        token: 't2',
        fallbackHost: 'srv.test',
        fallbackPort: 3479,
      );
      final servers = cfg['iceServers'] as List<Map<String, dynamic>>;
      expect(servers, hasLength(1));
      expect(servers[0]['urls'], ['turn:h:3478?transport=tcp']);
      expect(servers[0]['credential'], 't2');
    });
  });

  group('исходящий звонок', () {
    test('startCall отправляет call_offer и переводит в calling', () async {
      final h = _harness();
      await h.service.startCall('bob');

      expect(h.service.state, CallState.calling);
      expect(h.service.peerId, 'bob');
      expect(h.service.isIncoming, isFalse);
      final offer = h.framesOf('call_offer');
      expect(offer, hasLength(1));
      expect(offer.first['to'], 'bob');
      expect(offer.first['call_id'], h.service.callId);
      expect(offer.first['sdp'], 'offer-sdp');
      // Микрофон открыт, локальное описание установлено до отправки.
      expect(h.rtcs.single.audioStarts, 1);
      expect(h.rtcs.single.lastLocalSdp, 'offer-sdp');
    });

    test('второй startCall во время активного звонка игнорируется', () async {
      final h = _harness();
      await h.service.startCall('bob');
      final callId = h.service.callId;
      await h.service.startCall('carol');

      expect(h.service.peerId, 'bob');
      expect(h.service.callId, callId);
      expect(h.framesOf('call_offer'), hasLength(1));
    });

    test('call_answer: setRemoteDescription и connected по ICE', () async {
      final h = _harness();
      await h.service.startCall('bob');
      await h.service.handleAnswer(<String, dynamic>{
        'type': 'call_answer',
        'call_id': h.service.callId,
        'sdp': _sdp,
      });

      expect(h.rtcs.single.lastRemoteSdp, _sdp);
      expect(h.rtcs.single.calls.contains('setRemote:answer'), isTrue);
      expect(h.service.state, CallState.calling);

      h.rtcs.single.emitState('connected');
      expect(h.service.state, CallState.connected);
      expect(h.service.endReason, isNull);
    });

    test('локальные кандидаты уходят после call_offer (trickle)', () async {
      final h = _harness(emitIceOnLocalDescription: true);
      await h.service.startCall('bob');

      final ice = h.framesOf('call_ice');
      expect(ice, hasLength(1));
      expect(ice.first['call_id'], h.service.callId);
      expect(
        (ice.first['candidate'] as Map<String, dynamic>)['candidate'],
        'cand-early',
      );
      expect(h.indexOf('call_offer'), lessThan(h.indexOf('call_ice')));
    });

    test('входящий call_ice до answer буферизуется и применяется', () async {
      final h = _harness();
      await h.service.startCall('bob');
      final cand = <String, dynamic>{
        'candidate': 'remote-cand',
        'sdpMid': '0',
        'sdpMLineIndex': 0,
      };
      await h.service.handleIce(<String, dynamic>{
        'type': 'call_ice',
        'call_id': h.service.callId,
        'candidate': cand,
      });
      // SDP ещё не установлен — кандидат ждёт в буфере.
      expect(h.rtcs.single.remoteCandidates, isEmpty);

      await h.service.handleAnswer(<String, dynamic>{
        'type': 'call_answer',
        'call_id': h.service.callId,
        'sdp': _sdp,
      });
      expect(h.rtcs.single.remoteCandidates, hasLength(1));
      expect(h.rtcs.single.remoteCandidates.first['candidate'], 'remote-cand');
    });

    test('кадры с чужим call_id игнорируются', () async {
      final h = _harness();
      await h.service.startCall('bob');
      await h.service.handleAnswer(<String, dynamic>{
        'type': 'call_answer',
        'call_id': 'чужой',
        'sdp': _sdp,
      });
      await h.service.handleEnd(<String, dynamic>{
        'type': 'call_end',
        'call_id': 'чужой',
        'reason': 'hangup',
      });
      expect(h.service.state, CallState.calling);
      expect(h.rtcs.single.lastRemoteSdp, isNull);
    });
  });

  group('входящий звонок', () {
    Map<String, dynamic> offer([String callId = 'c-1']) => <String, dynamic>{
      'type': 'call_offer',
      'call_id': callId,
      'from': 'bob',
      'sdp': _sdp,
    };

    test('call_offer → ringing без соединения и микрофона', () {
      final h = _harness();
      h.service.handleIncomingOffer(offer());

      expect(h.service.state, CallState.ringing);
      expect(h.service.isIncoming, isTrue);
      expect(h.service.peerId, 'bob');
      expect(h.service.callId, 'c-1');
      // Микрофон не открываем, пока пользователь не принял звонок.
      expect(h.rtcs, isEmpty);
    });

    test('acceptCall: answer отправлен, удалённый SDP установлен', () async {
      final h = _harness();
      h.service.handleIncomingOffer(offer());
      await h.service.acceptCall();

      expect(h.rtcs, hasLength(1));
      expect(h.rtcs.single.audioStarts, 1);
      expect(h.rtcs.single.lastRemoteSdp, _sdp);
      expect(h.rtcs.single.lastLocalSdp, 'answer-sdp');
      final answer = h.framesOf('call_answer');
      expect(answer, hasLength(1));
      expect(answer.first['call_id'], 'c-1');
      expect(answer.first['sdp'], 'answer-sdp');
    });

    test('после acceptCall ICE собеседника применяется сразу', () async {
      final h = _harness();
      h.service.handleIncomingOffer(offer());
      await h.service.acceptCall();
      await h.service.handleIce(<String, dynamic>{
        'type': 'call_ice',
        'call_id': 'c-1',
        'candidate': <String, dynamic>{'candidate': 'c2', 'sdpMid': '0'},
      });

      expect(h.rtcs.single.remoteCandidates, hasLength(1));
      expect(h.rtcs.single.remoteCandidates.first['candidate'], 'c2');
    });

    test('rejectCall: call_reject и ended/reject', () async {
      final h = _harness();
      h.service.handleIncomingOffer(offer());
      await h.service.rejectCall();

      expect(h.service.state, CallState.ended);
      expect(h.service.endReason, CallEndReason.reject);
      final rej = h.framesOf('call_reject');
      expect(rej, hasLength(1));
      expect(rej.first['call_id'], 'c-1');
      expect(h.rtcs, isEmpty);
    });

    test('отмена входящего звонка собеседником (call_end)', () async {
      final h = _harness();
      h.service.handleIncomingOffer(offer());
      await h.service.handleEnd(<String, dynamic>{
        'type': 'call_end',
        'call_id': 'c-1',
        'reason': 'hangup',
      });

      expect(h.service.state, CallState.ended);
      expect(h.service.endReason, CallEndReason.hangup);
      expect(h.framesOf('call_end'), isEmpty);
    });

    test('второй call_offer во время ringing игнорируется', () {
      final h = _harness();
      h.service.handleIncomingOffer(offer('c-1'));
      h.service.handleIncomingOffer(offer('c-2'));

      expect(h.service.callId, 'c-1');
    });
  });

  group('таймеры', () {
    test('нет ответа за timeout → ended/timeout и call_end error', () async {
      final h = _harness(timeout: const Duration(milliseconds: 50));
      await h.service.startCall('bob');
      await Future<void>.delayed(const Duration(milliseconds: 90));

      expect(h.service.state, CallState.ended);
      expect(h.service.endReason, CallEndReason.timeout);
      // `timeout` от клиента протокол не принимает — уходит `error`.
      final end = h.framesOf('call_end');
      expect(end, hasLength(1));
      expect(end.first['reason'], 'error');
      expect(h.rtcs.single.closed, isTrue);
    });

    test('входящий без ответа за timeout → ended/timeout', () async {
      final h = _harness(timeout: const Duration(milliseconds: 50));
      h.service.handleIncomingOffer(<String, dynamic>{
        'type': 'call_offer',
        'call_id': 'c-1',
        'from': 'bob',
        'sdp': _sdp,
      });
      await Future<void>.delayed(const Duration(milliseconds: 90));

      expect(h.service.state, CallState.ended);
      expect(h.service.endReason, CallEndReason.timeout);
    });

    test('ICE не поднялся за connectTimeout → ended/error', () async {
      final h = _harness(connectTimeout: const Duration(milliseconds: 50));
      await h.service.startCall('bob');
      await h.service.handleAnswer(<String, dynamic>{
        'type': 'call_answer',
        'call_id': h.service.callId,
        'sdp': _sdp,
      });
      await Future<void>.delayed(const Duration(milliseconds: 90));

      expect(h.service.state, CallState.ended);
      expect(h.service.endReason, CallEndReason.error);
      expect(h.framesOf('call_end'), hasLength(1));
    });

    test('connected отменяет таймеры: звонок живёт', () async {
      final h = _harness(
        timeout: const Duration(milliseconds: 50),
        connectTimeout: const Duration(milliseconds: 50),
      );
      await h.service.startCall('bob');
      await h.service.handleAnswer(<String, dynamic>{
        'type': 'call_answer',
        'call_id': h.service.callId,
        'sdp': _sdp,
      });
      h.rtcs.single.emitState('connected');
      await Future<void>.delayed(const Duration(milliseconds: 90));

      expect(h.service.state, CallState.connected);
      expect(h.framesOf('call_end'), isEmpty);
    });
  });

  group('прочее', () {
    test('endCall без активного звонка — no-op', () async {
      final h = _harness();
      await h.service.endCall();

      expect(h.service.state, CallState.idle);
      expect(h.sent, isEmpty);
    });

    test('rejectCall без входящего звонка — no-op', () async {
      final h = _harness();
      await h.service.rejectCall();

      expect(h.sent, isEmpty);
    });

    test('dispose сбрасывает состояние и закрывает соединение', () async {
      final h = _harness();
      await h.service.startCall('bob');
      await h.service.dispose();

      expect(h.service.state, CallState.idle);
      expect(h.service.callId, isNull);
      expect(h.rtcs.single.closed, isTrue);
    });

    test('onChanged получает снимки состояний', () async {
      final h = _harness();
      await h.service.startCall('bob');
      expect(h.lastSnapshot?.state, CallState.calling);
      expect(h.lastSnapshot?.peerId, 'bob');
      expect(h.lastSnapshot?.isActive, isTrue);
    });
  });

  // Модуль 4: поля для UI (таймер длительности, микрофон, динамик).
  group('управление звонком (UI)', () {
    test('connected фиксирует connectedAt в снимке', () async {
      final h = _harness();
      await h.service.startCall('bob');
      expect(h.lastSnapshot?.connectedAt, isNull);
      await h.service.handleAnswer(<String, dynamic>{
        'type': 'call_answer',
        'call_id': h.service.callId,
        'sdp': _sdp,
      });
      final before = DateTime.now();
      h.rtcs.single.emitState('connected');
      final at = h.lastSnapshot?.connectedAt;
      expect(at, isNotNull);
      // Момент соединения — между началом теста и «сейчас».
      expect(at!.isBefore(before.add(const Duration(seconds: 1))), isTrue);
      expect(h.service.connectedAt, at);
    });

    test('микрофон: mute/unmute идёт в RTC и в снимок', () async {
      final h = _harness();
      await h.service.startCall('bob');
      final rtc = h.rtcs.single;

      await h.service.setMicrophoneMuted(true);
      expect(h.lastSnapshot?.muted, isTrue);
      expect(rtc.lastMuted, isTrue);
      expect(rtc.muteCalls, 1);

      await h.service.setMicrophoneMuted(false);
      expect(h.lastSnapshot?.muted, isFalse);
      expect(rtc.lastMuted, isFalse);
      expect(rtc.muteCalls, 2);
    });

    test('динамик: speakerOn идёт в RTC и в снимок', () async {
      final h = _harness();
      await h.service.startCall('bob');
      final rtc = h.rtcs.single;

      await h.service.setSpeakerphoneOn(true);
      expect(h.lastSnapshot?.speakerOn, isTrue);
      expect(rtc.lastSpeaker, isTrue);
      expect(rtc.speakerCalls, 1);

      await h.service.setSpeakerphoneOn(false);
      expect(h.lastSnapshot?.speakerOn, isFalse);
      expect(rtc.speakerCalls, 2);
    });

    test('вне звонка mute/speaker — no-op', () async {
      final h = _harness();
      await h.service.setMicrophoneMuted(true);
      await h.service.setSpeakerphoneOn(true);

      expect(h.service.muted, isFalse);
      expect(h.service.speakerOn, isFalse);
      expect(h.rtcs, isEmpty);
    });

    test('завершение звонка сбрасывает mute/speaker', () async {
      final h = _harness();
      await h.service.startCall('bob');
      await h.service.setMicrophoneMuted(true);
      await h.service.setSpeakerphoneOn(true);
      await h.service.endCall();

      expect(h.lastSnapshot?.state, CallState.ended);
      expect(h.lastSnapshot?.muted, isFalse);
      expect(h.lastSnapshot?.speakerOn, isFalse);
    });

    test('ошибка RTC при mute не роняет звонок', () async {
      final h = _harness();
      await h.service.startCall('bob');
      h.rtcs.single.throwOnMute = true;

      await h.service.setMicrophoneMuted(true);

      expect(h.service.state, CallState.calling);
      expect(h.lastSnapshot?.muted, isTrue);
    });
  });
}
