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
  void Function()? onRemoteVideo;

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

  /// Последний запуск локальных медиа: запрашивалось ли видео.
  bool? lastVideo;

  /// Сколько раз запускали медиа с `video: true`.
  int videoStarts = 0;

  /// Камера «недоступна»: `startLocalMedia(video: true)` бросает ошибку.
  bool throwOnVideoStart = false;

  /// Камера не даёт видеотрек (захват прошёл, трека нет).
  bool provideVideoTrack = true;

  bool _hasLocalVideo = false;
  String _cameraFacing = kCameraUser;

  /// Последнее значение [setVideoEnabled] и число вызовов.
  bool? lastVideoEnabled;
  int videoEnableCalls = 0;

  int switchCameraCalls = 0;

  @override
  bool get hasLocalVideoTrack => _hasLocalVideo;

  @override
  String get cameraFacing => _cameraFacing;

  @override
  webrtc.RTCVideoRenderer? get localRenderer => null;

  @override
  webrtc.RTCVideoRenderer? get remoteRenderer => null;

  @override
  Future<void> startLocalMedia({bool video = false}) async {
    audioStarts++;
    lastVideo = video;
    calls.add('startLocalMedia');
    if (video) {
      videoStarts++;
      if (throwOnVideoStart) throw StateError('камера недоступна');
      _hasLocalVideo = provideVideoTrack;
    } else {
      _hasLocalVideo = false;
    }
  }

  @override
  Future<void> setVideoEnabled(bool enabled) async {
    videoEnableCalls++;
    lastVideoEnabled = enabled;
  }

  @override
  Future<String> switchCamera() async {
    switchCameraCalls++;
    _cameraFacing = _cameraFacing == kCameraUser
        ? kCameraEnvironment
        : kCameraUser;
    return _cameraFacing;
  }

  /// Сколько раз «закрепляли» аудио-менеджер (pinAudio).
  int pinCalls = 0;

  @override
  Future<void> pinAudio() async {
    pinCalls++;
    calls.add('pinAudio');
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

  /// Что вернёт [audioStats] (null — «платформа не отдала статистику»).
  CallAudioStats? stats;

  /// Сколько раз опрашивали статистику звука.
  int statsPolls = 0;

  /// Эмулировать ошибку платформы при опросе статистики.
  bool throwOnStats = false;

  @override
  Future<CallAudioStats?> audioStats() async {
    statsPolls++;
    if (throwOnStats) throw StateError('stats failed');
    return stats;
  }

  /// Что вернёт [connectionPath] (null — «путь ещё не определён»).
  CallConnectionPath? path;

  /// Сколько раз спрашивали путь медиа.
  int pathPolls = 0;

  /// Эмулировать ошибку платформы при определении пути медиа.
  bool throwOnPath = false;

  @override
  Future<CallConnectionPath?> connectionPath() async {
    pathPolls++;
    if (throwOnPath) throw StateError('path failed');
    return path;
  }

  /// База для [videoStats]: по умолчанию трек есть, но кадров нет (0/0 —
  /// «камера занята»); null — «платформа статистику не отдала».
  CallVideoStats? videoStatsValue = const CallVideoStats(
    framesSent: 0,
    framesEncoded: 0,
    framesReceived: 0,
    framesDecoded: 0,
  );

  /// Своё видео «идёт»: каждый опрос прибавляет 10 кадров к отправленным.
  bool growOwnVideoFrames = false;

  /// Видео собеседника «идёт»: каждый опрос прибавляет 10 декодированных.
  bool growRemoteVideoFrames = false;

  /// Сколько раз опрашивали счётчики кадров видео.
  int videoStatsPolls = 0;

  /// Эмулировать ошибку платформы при опросе счётчиков кадров.
  bool throwOnVideoStats = false;

  int _ownFrames = 0;
  int _remoteFrames = 0;

  @override
  Future<CallVideoStats?> videoStats() async {
    videoStatsPolls++;
    if (throwOnVideoStats) throw StateError('videoStats failed');
    final base = videoStatsValue;
    if (base == null) return null;
    final own = growOwnVideoFrames ? (_ownFrames += 10) : _ownFrames;
    final remote = growRemoteVideoFrames
        ? (_remoteFrames += 10)
        : _remoteFrames;
    return CallVideoStats(
      framesSent: (base.framesSent ?? 0) + own,
      framesEncoded: (base.framesEncoded ?? 0) + own,
      framesReceived: (base.framesReceived ?? 0) + remote,
      framesDecoded: (base.framesDecoded ?? 0) + remote,
      bytesSent: base.bytesSent + own,
      bytesReceived: base.bytesReceived + remote,
    );
  }

  /// Событие платформы: собран локальный ICE-кандидат.
  void emitLocalIce(String candidate) => onIceCandidate?.call(<String, dynamic>{
    'candidate': candidate,
    'sdpMid': '0',
    'sdpMLineIndex': 0,
  });

  /// Событие платформы: состояние соединения (`connected`, `failed`, ...).
  void emitState(String st) => onConnectionState?.call(st);

  /// Событие платформы: пришёл видеотрек собеседника.
  void emitRemoteVideo() => onRemoteVideo?.call();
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
  Duration statsInterval = const Duration(milliseconds: 10),
  Duration connectionPathDelay = const Duration(milliseconds: 10),
  // Детект «видео нет» по умолчанию выключен (огромный таймаут): иначе старые
  // тесты видеозвонков деградировали бы, т.к. фейк не растит кадры.
  Duration videoWatchInterval = const Duration(milliseconds: 10),
  Duration noVideoFramesTimeout = const Duration(minutes: 5),
  void Function(String line)? onStats,
  bool provideVideoTrack = true,
  bool throwOnVideoStart = false,
  // Проверка наушников для дефолта громкой связи в видеозвонке; null —
  // «наушников нет» (безопасный дефолт).
  Future<bool> Function()? hasHeadset,
}) {
  final h = _Harness();
  h.service = CallService(
    send: (frame) {
      h.sent.add(frame);
      return true;
    },
    createRtc: (cfg) {
      final rtc = _FakeRtc()
        ..emitIceOnLocalDescription = emitIceOnLocalDescription
        ..provideVideoTrack = provideVideoTrack
        ..throwOnVideoStart = throwOnVideoStart;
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
    statsInterval: statsInterval,
    connectionPathDelay: connectionPathDelay,
    videoWatchInterval: videoWatchInterval,
    noVideoFramesTimeout: noVideoFramesTimeout,
    onStats: onStats,
    hasHeadset: hasHeadset,
  );
  h.service.onChanged = (snap) => h.lastSnapshot = snap;
  addTearDown(h.service.dispose);
  return h;
}

/// SDP-заглушка кадра (содержимое для логики сервиса не важно).
const String _sdp = 'v=0\r\n';

/// Отчёт `getStats()` для проверки [parseAudioStats] (без платформы).
webrtc.StatsReport _report(
  String id,
  String type,
  Map<String, dynamic> values,
) => webrtc.StatsReport(id, type, 0, values);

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

    test('pinAudio: после старта микрофона и до createOffer', () async {
      final h = _harness();
      await h.service.startCall('bob');
      final rtc = h.rtcs.single;
      // Аудио-менеджер плагина мог быть отпущен прошлым звонком (stop() в
      // dispose PeerConnection) — закрепляем его до отправки offer.
      expect(rtc.pinCalls, greaterThanOrEqualTo(1));
      final pin = rtc.calls.indexOf('pinAudio');
      final audio = rtc.calls.indexOf('startLocalMedia');
      final offer = rtc.calls.indexOf('createOffer');
      expect(audio, greaterThanOrEqualTo(0));
      expect(pin, greaterThan(audio));
      expect(pin, lessThan(offer));
    });

    test('pinAudio: повторно при connected (после ICE)', () async {
      final h = _harness();
      await h.service.startCall('bob');
      final rtc = h.rtcs.single;
      await h.service.handleAnswer(<String, dynamic>{
        'type': 'call_answer',
        'call_id': h.service.callId,
        'sdp': _sdp,
      });
      final before = rtc.pinCalls;
      rtc.emitState('connected');
      await Future<void>.delayed(Duration.zero);
      expect(h.service.state, CallState.connected);
      expect(rtc.pinCalls, greaterThan(before));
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

    test('acceptCall закрепляет аудио-менеджер (pinAudio)', () async {
      final h = _harness();
      h.service.handleIncomingOffer(<String, dynamic>{
        'type': 'call_offer',
        'call_id': 'c-in',
        'from': 'bob',
        'sdp': _sdp,
      });
      await h.service.acceptCall();
      final rtc = h.rtcs.single;
      // pinAudio — после старта микрофона и до setRemoteDescription/answer.
      final pin = rtc.calls.indexOf('pinAudio');
      expect(pin, greaterThan(rtc.calls.indexOf('startLocalMedia')));
      expect(pin, lessThan(rtc.calls.indexOf('setRemote:offer')));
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

  group('громкая связь по умолчанию в видеозвонке', () {
    Map<String, dynamic> videoOffer([String callId = 'v-in']) =>
        <String, dynamic>{
          'type': 'call_offer',
          'call_id': callId,
          'from': 'bob',
          'sdp': _sdp,
          'video': true,
        };

    Map<String, dynamic> answerFrame(String? callId, {bool video = false}) =>
        <String, dynamic>{
          'type': 'call_answer',
          'call_id': callId,
          'sdp': _sdp,
          if (video) 'video': true,
        };

    /// Даёт выполниться `unawaited(...)`-вызовам (дефолт в `connected`).
    Future<void> settle() async {
      for (var i = 0; i < 8; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    test(
      'startCall(video: true) без наушников → громкая связь в calling',
      () async {
        final h = _harness();
        await h.service.startCall('bob', video: true);

        final rtc = h.rtcs.single;
        expect(h.service.state, CallState.calling);
        expect(h.lastSnapshot?.speakerOn, isTrue);
        expect(rtc.lastSpeaker, isTrue);
        expect(rtc.speakerCalls, 1);
      },
    );

    test('видеозвонок: connected не форсит громкую связь повторно', () async {
      final h = _harness();
      await h.service.startCall('bob', video: true);
      await h.service.handleAnswer(answerFrame(h.service.callId, video: true));
      h.rtcs.single.emitState('connected');
      await settle();

      expect(h.service.state, CallState.connected);
      expect(h.lastSnapshot?.speakerOn, isTrue);
      expect(h.rtcs.single.speakerCalls, 1);
    });

    test('аудиозвонок: speakerOn остаётся false, RTC не трогаем', () async {
      final h = _harness();
      await h.service.startCall('bob');
      await h.service.handleAnswer(answerFrame(h.service.callId));
      h.rtcs.single.emitState('connected');
      await settle();

      expect(h.lastSnapshot?.speakerOn, isFalse);
      expect(h.rtcs.single.speakerCalls, 0);
    });

    test('наушники подключены → громкую связь не форсим', () async {
      final h = _harness(hasHeadset: () async => true);
      await h.service.startCall('bob', video: true);
      await h.service.handleAnswer(answerFrame(h.service.callId, video: true));
      h.rtcs.single.emitState('connected');
      await settle();

      expect(h.lastSnapshot?.speakerOn, isFalse);
      expect(h.rtcs.single.speakerCalls, 0);
    });

    test('ошибка проверки наушников → безопасный дефолт', () async {
      final h = _harness(
        hasHeadset: () async => throw StateError('no platform'),
      );
      await h.service.startCall('bob', video: true);

      expect(h.lastSnapshot?.speakerOn, isTrue);
      expect(h.rtcs.single.speakerCalls, 1);
    });

    test('входящий видеозвонок: ringing и accept не трогают звук, '
        'connected → громкая связь', () async {
      final h = _harness();
      h.service.handleIncomingOffer(videoOffer());
      expect(h.lastSnapshot?.speakerOn, isFalse);

      await h.service.acceptCall();
      await settle();
      // Приём ещё не соединён: громкую связь до `connected` не включаем.
      expect(h.service.state, CallState.ringing);
      expect(h.lastSnapshot?.speakerOn, isFalse);
      expect(h.rtcs.single.speakerCalls, 0);

      h.rtcs.single.emitState('connected');
      await settle();
      expect(h.service.state, CallState.connected);
      expect(h.lastSnapshot?.speakerOn, isTrue);
      expect(h.rtcs.single.lastSpeaker, isTrue);
      expect(h.rtcs.single.speakerCalls, 1);
    });

    test('ручное выключение «Динамика» не перебивается', () async {
      final h = _harness();
      await h.service.startCall('bob', video: true);
      expect(h.lastSnapshot?.speakerOn, isTrue);

      // Пользователь выключил громкую связь вручную.
      await h.service.setSpeakerphoneOn(false);
      expect(h.lastSnapshot?.speakerOn, isFalse);

      await h.service.handleAnswer(answerFrame(h.service.callId, video: true));
      h.rtcs.single.emitState('connected');
      await settle();

      // Выбор пользователя сохраняется: дефолт повторно не форсится.
      expect(h.lastSnapshot?.speakerOn, isFalse);
      expect(h.rtcs.single.lastSpeaker, isFalse);
      // Авто-включение в calling + ручное выключение — и всё.
      expect(h.rtcs.single.speakerCalls, 2);
    });

    test('деградация видео → аудио возвращает speakerOn (наш форс)', () async {
      final h = _harness();
      await h.service.startCall('bob', video: true);
      expect(h.lastSnapshot?.speakerOn, isTrue);

      // Собеседник принял без видео.
      await h.service.handleAnswer(answerFrame(h.service.callId));

      expect(h.lastSnapshot?.videoCall, isFalse);
      expect(h.lastSnapshot?.speakerOn, isFalse);
      expect(h.rtcs.single.lastSpeaker, isFalse);
      expect(h.rtcs.single.speakerCalls, 2);
    });

    test('деградация видео → аудио не трогает ручной выбор', () async {
      final h = _harness();
      await h.service.startCall('bob', video: true);
      // Пользователь сам включил громкую связь.
      await h.service.setSpeakerphoneOn(true);

      await h.service.handleAnswer(answerFrame(h.service.callId));

      expect(h.lastSnapshot?.speakerOn, isTrue);
      expect(h.rtcs.single.speakerCalls, 2);
    });
  });

  group('parseAudioStats (разбор getStats)', () {
    test('inbound/outbound audio и выбранная пара кандидатов', () {
      final stats = parseAudioStats(<webrtc.StatsReport>[
        _report('C1', 'candidate', {'candidateType': 'host'}),
        _report('C2', 'candidate', {'candidateType': 'srflx'}),
        _report('I1', 'inbound-rtp', {
          'kind': 'audio',
          'packetsReceived': 100,
          'bytesReceived': 16000,
          'packetsLost': 2,
          'jitter': 0.004,
          'audioLevel': 0.5,
          'totalAudioEnergy': 1.5,
        }),
        _report('O1', 'outbound-rtp', {
          'kind': 'audio',
          'packetsSent': 98,
          'bytesSent': 15680,
        }),
        _report('P1', 'candidate-pair', {
          'nominated': true,
          'currentRoundTripTime': 0.012,
          'localCandidateId': 'C1',
          'remoteCandidateId': 'C2',
        }),
      ]);

      expect(stats, isNotNull);
      expect(stats!.packetsReceived, 100);
      expect(stats.bytesReceived, 16000);
      expect(stats.packetsLost, 2);
      expect(stats.jitter, closeTo(0.004, 1e-9));
      expect(stats.audioLevel, 0.5);
      expect(stats.totalAudioEnergy, 1.5);
      expect(stats.packetsSent, 98);
      expect(stats.bytesSent, 15680);
      // currentRoundTripTime в отчётах — секунды, в снимке — миллисекунды.
      expect(stats.rttMs, closeTo(12, 1e-6));
      expect(stats.candidatePair, 'host→srflx');
      expect(stats.hasIncoming, isTrue);
    });

    test('кандидаты libwebrtc: local-candidate/remote-candidate', () {
      final stats = parseAudioStats(<webrtc.StatsReport>[
        _report('L1', 'local-candidate', {'candidateType': 'host'}),
        _report('R1', 'remote-candidate', {'candidateType': 'relay'}),
        _report('I1', 'inbound-rtp', {
          'kind': 'audio',
          'packetsReceived': 10,
          'bytesReceived': 160,
        }),
        _report('P1', 'candidate-pair', {
          'nominated': true,
          'currentRoundTripTime': 0.003,
          'localCandidateId': 'L1',
          'remoteCandidateId': 'R1',
        }),
      ]);

      expect(stats, isNotNull);
      expect(stats!.candidatePair, 'host→relay');
      expect(stats.rttMs, closeTo(3, 1e-6));
    });

    test('видео-отчёты игнорируются, отчёт без kind считается звуком', () {
      final stats = parseAudioStats(<webrtc.StatsReport>[
        _report('V1', 'inbound-rtp', {
          'kind': 'video',
          'packetsReceived': 999,
          'bytesReceived': 999,
        }),
        _report('A1', 'inbound-rtp', {
          'packetsReceived': 7,
          'bytesReceived': 112,
        }),
      ]);

      expect(stats, isNotNull);
      expect(stats!.packetsReceived, 7);
      expect(stats.bytesReceived, 112);
      expect(stats.audioLevel, isNull);
    });

    test('отчётов по звуку нет → null', () {
      expect(parseAudioStats(const <webrtc.StatsReport>[]), isNull);
      expect(
        parseAudioStats(<webrtc.StatsReport>[
          _report('P1', 'candidate-pair', {'nominated': true}),
        ]),
        isNull,
      );
    });

    test('toLogLine: отсутствующие поля печатаются как "-"', () {
      const stats = CallAudioStats(packetsReceived: 1, bytesReceived: 2);
      final line = stats.toLogLine();
      expect(line, contains('in(pkts=1 bytes=2 lost=0'));
      expect(line, contains('level=-'));
      expect(line, contains('rtt=-'));
      expect(line, contains('pair=-'));
      expect(const CallAudioStats().hasIncoming, isFalse);
    });
  });

  group('диагностика звука: опрос getStats в connected', () {
    /// Довести звонок до `connected` (исходящий, собеседник `bob`).
    Future<void> connect(_Harness h) async {
      await h.service.startCall('bob');
      await h.service.handleAnswer(<String, dynamic>{
        'type': 'call_answer',
        'call_id': h.service.callId,
        'sdp': _sdp,
      });
      h.rtcs.single.emitState('connected');
    }

    test('строка [call][stats] содержит счётчики in/out и pair', () async {
      final lines = <String>[];
      final h = _harness(onStats: lines.add);
      await connect(h);
      h.rtcs.single.stats = const CallAudioStats(
        packetsReceived: 50,
        bytesReceived: 8000,
        audioLevel: 0.25,
        packetsSent: 51,
        bytesSent: 8100,
        rttMs: 12,
        candidatePair: 'host→host',
      );

      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(lines, isNotEmpty);
      final line = lines.last;
      expect(line, contains('[call][stats]'));
      expect(line, contains('call=${h.service.callId}'));
      expect(line, contains('in(pkts=50 bytes=8000'));
      expect(line, contains('out(pkts=51 bytes=8100'));
      expect(line, contains('level=0.250'));
      expect(line, contains('rtt=12ms pair=host→host'));
    });

    test('без статистики платформы пишем «нет данных», звонок жив', () async {
      final lines = <String>[];
      final h = _harness(onStats: lines.add);
      await connect(h);

      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(lines, isNotEmpty);
      expect(lines.last, contains('getStats: нет данных'));
      expect(h.service.state, CallState.connected);
    });

    test('ошибка платформы в getStats не роняет звонок', () async {
      final lines = <String>[];
      final h = _harness(onStats: lines.add);
      await connect(h);
      h.rtcs.single.throwOnStats = true;

      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(lines.last, contains('getStats: нет данных'));
      expect(h.service.state, CallState.connected);
    });

    test('опрос прекращается после завершения звонка', () async {
      final lines = <String>[];
      final h = _harness(onStats: lines.add);
      await connect(h);
      h.rtcs.single.stats = const CallAudioStats(
        packetsReceived: 1,
        bytesReceived: 2,
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(lines, isNotEmpty);

      await h.service.endCall();
      final after = lines.length;
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(lines.length, after);
    });

    test('без onStats (release) статистика не опрашивается', () async {
      final h = _harness();
      await connect(h);

      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(h.rtcs.single.statsPolls, 0);
    });

    test('FlutterCallRtc.audioStats без соединения → null', () async {
      final rtc = FlutterCallRtc(<String, dynamic>{});
      expect(await rtc.audioStats(), isNull);
    });
  });

  group('parseConnectionPath (путь медиа: P2P/Relay)', () {
    test('selected-пара srflx↔srflx → P2P (невыбранные пары игнорируются)', () {
      final path = parseConnectionPath(<webrtc.StatsReport>[
        _report('L1', 'candidate', {'candidateType': 'srflx'}),
        _report('R1', 'candidate', {'candidateType': 'srflx'}),
        // Невыбранная relay-пара: медиа через неё не идёт.
        _report('L2', 'candidate', {'candidateType': 'relay'}),
        _report('R2', 'candidate', {'candidateType': 'relay'}),
        _report('P2', 'candidate-pair', {
          'selected': false,
          'state': 'succeeded',
          'currentRoundTripTime': 0.02,
          'localCandidateId': 'L2',
          'remoteCandidateId': 'R2',
        }),
        _report('P1', 'candidate-pair', {
          'selected': true,
          'currentRoundTripTime': 0.01,
          'localCandidateId': 'L1',
          'remoteCandidateId': 'R1',
        }),
      ]);

      expect(path, isNotNull);
      expect(path!.isP2P, isTrue);
      expect(path.isRelay, isFalse);
      expect(path.kind, 'P2P');
      expect(path.label, 'P2P (srflx↔srflx)');
    });

    test('selected-пара с relay → Relay (relay↔srflx)', () {
      final path = parseConnectionPath(<webrtc.StatsReport>[
        _report('L1', 'local-candidate', {'candidateType': 'relay'}),
        _report('R1', 'remote-candidate', {'candidateType': 'srflx'}),
        _report('P1', 'candidate-pair', {
          'selected': true,
          'localCandidateId': 'L1',
          'remoteCandidateId': 'R1',
        }),
      ]);

      expect(path, isNotNull);
      expect(path!.isRelay, isTrue);
      expect(path.isP2P, isFalse);
      expect(path.label, 'Relay (relay↔srflx)');
    });

    test(
      'без selected: succeeded + RTT → берётся, succeeded без RTT — нет',
      () {
        final path = parseConnectionPath(<webrtc.StatsReport>[
          _report('L1', 'local-candidate', {'candidateType': 'host'}),
          _report('R1', 'remote-candidate', {'candidateType': 'host'}),
          _report('L2', 'local-candidate', {'candidateType': 'relay'}),
          _report('R2', 'remote-candidate', {'candidateType': 'relay'}),
          // succeeded, но RTT ещё нет — такую пару не берём.
          _report('P1', 'candidate-pair', {
            'state': 'succeeded',
            'localCandidateId': 'L1',
            'remoteCandidateId': 'R1',
          }),
          _report('P2', 'candidate-pair', {
            'state': 'succeeded',
            'currentRoundTripTime': 0.005,
            'localCandidateId': 'L2',
            'remoteCandidateId': 'R2',
          }),
        ]);

        expect(path?.label, 'Relay (relay↔relay)');
      },
    );

    test('выбранной пары нет или типы кандидатов не пришли → null', () {
      expect(parseConnectionPath(const <webrtc.StatsReport>[]), isNull);
      // selected-пара есть, но без типов кандидатов.
      expect(
        parseConnectionPath(<webrtc.StatsReport>[
          _report('P1', 'candidate-pair', {
            'selected': true,
            'localCandidateId': 'L1',
            'remoteCandidateId': 'R1',
          }),
        ]),
        isNull,
      );
      // Пара не выбрана и соединение не succeeded.
      expect(
        parseConnectionPath(<webrtc.StatsReport>[
          _report('L1', 'local-candidate', {'candidateType': 'host'}),
          _report('R1', 'remote-candidate', {'candidateType': 'host'}),
          _report('P1', 'candidate-pair', {
            'selected': false,
            'state': 'in-progress',
            'localCandidateId': 'L1',
            'remoteCandidateId': 'R1',
          }),
        ]),
        isNull,
      );
    });
  });

  group('путь медиа: getConnectionPath и лог [call][path]', () {
    /// Довести звонок до `connected` (исходящий, собеседник `bob`).
    Future<void> connect(_Harness h) async {
      await h.service.startCall('bob');
      await h.service.handleAnswer(<String, dynamic>{
        'type': 'call_answer',
        'call_id': h.service.callId,
        'sdp': _sdp,
      });
      h.rtcs.single.emitState('connected');
    }

    test('connected: через задержку путь попадает в снимок и в лог', () async {
      final lines = <String>[];
      final h = _harness(onStats: lines.add);
      await connect(h);
      // Задержка (10 мс в тесте) ещё не прошла — getStats по пути не звали.
      expect(h.rtcs.single.pathPolls, 0);
      h.rtcs.single.path = const CallConnectionPath(
        localType: 'srflx',
        remoteType: 'srflx',
      );

      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(h.rtcs.single.pathPolls, 1);
      expect(h.service.connectionPath?.label, 'P2P (srflx↔srflx)');
      expect(h.lastSnapshot?.connectionPath?.label, 'P2P (srflx↔srflx)');
      expect(
        lines,
        contains('[call][path] call=${h.service.callId} P2P (srflx↔srflx)'),
      );
    });

    test('getConnectionPath() возвращает строку пути (Relay)', () async {
      final h = _harness();
      await connect(h);
      h.rtcs.single.path = const CallConnectionPath(
        localType: 'relay',
        remoteType: 'srflx',
      );

      expect(await h.service.getConnectionPath(), 'Relay (relay↔srflx)');
      expect(h.lastSnapshot?.connectionPath?.label, 'Relay (relay↔srflx)');
    });

    test(
      'вне connected getConnectionPath() → null и getStats не зовём',
      () async {
        final h = _harness();
        expect(await h.service.getConnectionPath(), isNull);

        await h.service.startCall('bob');
        expect(await h.service.getConnectionPath(), isNull);
        expect(h.rtcs.single.pathPolls, 0);
      },
    );

    test('без onStats (release) путь всё равно определяется', () async {
      final h = _harness();
      await connect(h);
      h.rtcs.single.path = const CallConnectionPath(
        localType: 'srflx',
        remoteType: 'host',
      );

      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(h.lastSnapshot?.connectionPath?.label, 'P2P (srflx↔host)');
    });

    test('ошибка платформы: путь неизвестен, звонок жив', () async {
      final lines = <String>[];
      final h = _harness(onStats: lines.add);
      await connect(h);
      h.rtcs.single.throwOnPath = true;

      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(h.service.state, CallState.connected);
      expect(h.service.connectionPath, isNull);
      expect(
        lines,
        contains('[call][path] call=${h.service.callId} неизвестно'),
      );
    });

    test('завершение звонка сбрасывает путь в снимке', () async {
      final h = _harness();
      await connect(h);
      h.rtcs.single.path = const CallConnectionPath(
        localType: 'host',
        remoteType: 'host',
      );
      await h.service.getConnectionPath();
      expect(h.lastSnapshot?.connectionPath, isNotNull);

      await h.service.endCall();

      expect(h.service.state, CallState.ended);
      expect(h.service.connectionPath, isNull);
      expect(h.lastSnapshot?.connectionPath, isNull);
    });

    test('FlutterCallRtc.connectionPath без соединения → null', () async {
      final rtc = FlutterCallRtc(<String, dynamic>{});
      expect(await rtc.connectionPath(), isNull);
    });
  });

  group('видеозвонок (Модуль 2)', () {
    Map<String, dynamic> videoOffer([String callId = 'v-1']) =>
        <String, dynamic>{
          'type': 'call_offer',
          'call_id': callId,
          'from': 'bob',
          'sdp': _sdp,
          'video': true,
        };

    Map<String, dynamic> answerFrame(String? callId, {bool video = false}) =>
        <String, dynamic>{
          'type': 'call_answer',
          'call_id': callId,
          'sdp': _sdp,
          if (video) 'video': true,
        };

    test('startCall(video: true): медиа с камерой, offer с флагом', () async {
      final h = _harness();
      await h.service.startCall('bob', video: true);

      final rtc = h.rtcs.single;
      expect(rtc.lastVideo, isTrue);
      expect(rtc.videoStarts, 1);
      final offer = h.framesOf('call_offer').single;
      expect(offer['video'], isTrue);
      final snap = h.service.snapshot;
      expect(snap.videoCall, isTrue);
      expect(snap.videoEnabled, isTrue);
      expect(snap.localVideoActive, isTrue);
      expect(snap.cameraFacing, kCameraUser);
    });

    test('startCall() без видео: флага video в call_offer нет', () async {
      final h = _harness();
      await h.service.startCall('bob');

      final offer = h.framesOf('call_offer').single;
      expect(offer.containsKey('video'), isFalse);
      expect(h.rtcs.single.lastVideo, isFalse);
      final snap = h.service.snapshot;
      expect(snap.videoCall, isFalse);
      expect(snap.videoEnabled, isFalse);
      expect(snap.localVideoActive, isFalse);
    });

    test('startCall(video: true): камера не дала трек → аудио', () async {
      final h = _harness(provideVideoTrack: false);
      await h.service.startCall('bob', video: true);

      final offer = h.framesOf('call_offer').single;
      expect(offer.containsKey('video'), isFalse);
      final snap = h.service.snapshot;
      expect(snap.videoCall, isFalse);
      expect(snap.videoEnabled, isFalse);
      expect(snap.localVideoActive, isFalse);
    });

    test(
      'входящий видеозвонок: ringing с videoCall, камера после accept',
      () async {
        final h = _harness();
        h.service.handleIncomingOffer(videoOffer());

        expect(h.service.state, CallState.ringing);
        expect(h.service.snapshot.videoCall, isTrue);
        // Камеру не включаем, пока не приняли.
        expect(h.service.snapshot.videoEnabled, isFalse);
        expect(h.rtcs, isEmpty);

        await h.service.acceptCall();

        expect(h.rtcs.single.lastVideo, isTrue);
        expect(h.rtcs.single.videoStarts, 1);
        final answer = h.framesOf('call_answer').single;
        expect(answer['video'], isTrue);
        final snap = h.service.snapshot;
        expect(snap.videoCall, isTrue);
        expect(snap.videoEnabled, isTrue);
        expect(snap.localVideoActive, isTrue);
      },
    );

    test('входящий аудиозвонок: answer без флага video', () async {
      final h = _harness();
      h.service.handleIncomingOffer(<String, dynamic>{
        'type': 'call_offer',
        'call_id': 'a-1',
        'from': 'bob',
        'sdp': _sdp,
      });
      await h.service.acceptCall();

      expect(h.rtcs.single.lastVideo, isFalse);
      final answer = h.framesOf('call_answer').single;
      expect(answer.containsKey('video'), isFalse);
      final snap = h.service.snapshot;
      expect(snap.videoCall, isFalse);
      expect(snap.videoEnabled, isFalse);
    });

    test('входящий видеозвонок, камера недоступна → аудио', () async {
      final h = _harness(throwOnVideoStart: true);
      h.service.handleIncomingOffer(videoOffer());
      await h.service.acceptCall();

      final rtc = h.rtcs.single;
      // Первая попытка — с камерой (упала), вторая — только звук.
      expect(rtc.videoStarts, 1);
      expect(rtc.audioStarts, 2);
      expect(rtc.lastVideo, isFalse);
      final answer = h.framesOf('call_answer').single;
      expect(answer.containsKey('video'), isFalse);
      final snap = h.service.snapshot;
      expect(snap.videoCall, isFalse);
      expect(snap.videoEnabled, isFalse);
      expect(snap.localVideoActive, isFalse);
      // Входящий звонок остаётся в ringing до ICE-соединения (звонок жив).
      expect(h.service.state, CallState.ringing);
    });

    test('call_answer без video: видеозвонок деградирует до аудио', () async {
      final h = _harness();
      await h.service.startCall('bob', video: true);
      await h.service.handleAnswer(answerFrame(h.service.callId));

      expect(h.rtcs.single.lastVideoEnabled, isFalse);
      expect(h.rtcs.single.lastRemoteSdp, _sdp);
      final snap = h.service.snapshot;
      expect(snap.videoCall, isFalse);
      expect(snap.videoEnabled, isFalse);
      // Звонок продолжается (аудио), не завершён.
      expect(h.service.state, CallState.calling);
      expect(h.framesOf('call_end'), isEmpty);
    });

    test('call_answer с video: true — видео остаётся', () async {
      final h = _harness();
      await h.service.startCall('bob', video: true);
      await h.service.handleAnswer(answerFrame(h.service.callId, video: true));

      expect(h.rtcs.single.videoEnableCalls, 0);
      final snap = h.service.snapshot;
      expect(snap.videoCall, isTrue);
      expect(snap.videoEnabled, isTrue);
    });

    test('setVideoEnabled(false): трек выключен, звонок жив', () async {
      final h = _harness();
      await h.service.startCall('bob', video: true);
      await h.service.setVideoEnabled(false);

      expect(h.rtcs.single.lastVideoEnabled, isFalse);
      expect(h.rtcs.single.videoEnableCalls, 1);
      var snap = h.service.snapshot;
      // Тип звонка не меняется — камеру можно включить обратно.
      expect(snap.videoCall, isTrue);
      expect(snap.videoEnabled, isFalse);
      expect(h.service.state, CallState.calling);

      await h.service.setVideoEnabled(true);
      expect(h.rtcs.single.lastVideoEnabled, isTrue);
      snap = h.service.snapshot;
      expect(snap.videoCall, isTrue);
      expect(snap.videoEnabled, isTrue);
    });

    test('setVideoEnabled в аудиозвонке — no-op', () async {
      final h = _harness();
      await h.service.startCall('bob');
      await h.service.setVideoEnabled(false);
      await h.service.setVideoEnabled(true);

      expect(h.rtcs.single.videoEnableCalls, 0);
      final snap = h.service.snapshot;
      expect(snap.videoCall, isFalse);
      expect(snap.videoEnabled, isFalse);
    });

    test('switchCamera: направление камеры меняется в снимке', () async {
      final h = _harness();
      await h.service.startCall('bob', video: true);

      await h.service.switchCamera();
      expect(h.rtcs.single.switchCameraCalls, 1);
      expect(h.service.snapshot.cameraFacing, kCameraEnvironment);
      expect(h.service.cameraFacing, kCameraEnvironment);

      await h.service.switchCamera();
      expect(h.rtcs.single.switchCameraCalls, 2);
      expect(h.service.snapshot.cameraFacing, kCameraUser);
    });

    test('switchCamera в аудиозвонке — no-op', () async {
      final h = _harness();
      await h.service.startCall('bob');
      await h.service.switchCamera();

      expect(h.rtcs.single.switchCameraCalls, 0);
      expect(h.service.snapshot.cameraFacing, kCameraUser);
    });

    test('удалённый видеотрек: remoteVideoActive в снимке', () async {
      final h = _harness();
      await h.service.startCall('bob', video: true);
      expect(h.service.snapshot.remoteVideoActive, isFalse);

      h.rtcs.single.emitRemoteVideo();

      expect(h.service.snapshot.remoteVideoActive, isTrue);
    });

    test('завершение звонка сбрасывает видео-флаги', () async {
      final h = _harness();
      await h.service.startCall('bob', video: true);
      h.rtcs.single.emitRemoteVideo();
      await h.service.switchCamera();
      await h.service.endCall();

      final snap = h.service.snapshot;
      expect(snap.videoCall, isFalse);
      expect(snap.videoEnabled, isFalse);
      expect(snap.localVideoActive, isFalse);
      expect(snap.remoteVideoActive, isFalse);
      expect(snap.cameraFacing, kCameraUser);
    });
  });

  group('parseVideoStats (счётчики кадров видео)', () {
    test('outbound/inbound video → кадры и байты; аудио игнорируется', () {
      final s = parseVideoStats(<webrtc.StatsReport>[
        _report('A1', 'outbound-rtp', {
          'kind': 'audio',
          'framesSent': 999,
          'bytesSent': 10,
        }),
        _report('V1', 'outbound-rtp', {
          'kind': 'video',
          'framesSent': 30,
          'framesEncoded': 29,
          'bytesSent': 5000,
        }),
        _report('A2', 'inbound-rtp', {'kind': 'audio', 'framesDecoded': 777}),
        _report('V2', 'inbound-rtp', {
          'kind': 'video',
          'framesReceived': 20,
          'framesDecoded': 18,
          'bytesReceived': 4000,
        }),
      ]);

      expect(s, isNotNull);
      expect(s!.framesSent, 30);
      expect(s.framesEncoded, 29);
      expect(s.framesReceived, 20);
      expect(s.framesDecoded, 18);
      expect(s.bytesSent, 5000);
      expect(s.bytesReceived, 4000);
      expect(s.outboundProgress, 30);
      expect(s.inboundProgress, 20);
    });

    test('только аудио-отчёты → null (судить о кадрах не по чему)', () {
      final s = parseVideoStats(<webrtc.StatsReport>[
        _report('A1', 'outbound-rtp', {'kind': 'audio', 'bytesSent': 100}),
        _report('A2', 'inbound-rtp', {'kind': 'audio', 'bytesReceived': 100}),
      ]);
      expect(s, isNull);
    });

    test('mediaType вместо kind тоже понимаем', () {
      final s = parseVideoStats(<webrtc.StatsReport>[
        _report('V1', 'outbound-rtp', {
          'mediaType': 'video',
          'framesEncoded': 7,
        }),
      ]);
      expect(s, isNotNull);
      expect(s!.framesEncoded, 7);
      expect(s.outboundProgress, 7);
      expect(s.inboundProgress, 0);
    });

    test('кадров платформа не считает — прогресс по байтам', () {
      const s = CallVideoStats(bytesSent: 123, bytesReceived: 456);
      expect(s.outboundProgress, 123);
      expect(s.inboundProgress, 456);
      expect(s.framesSent, isNull);
      expect(s.framesDecoded, isNull);
    });

    test('FlutterCallRtc.videoStats без соединения → null', () async {
      final rtc = FlutterCallRtc(<String, dynamic>{});
      expect(await rtc.videoStats(), isNull);
    });
  });

  group('детект «видео нет» (кадры не растут → деградация)', () {
    /// Довести видеозвонок до `connected` (исходящий, собеседник с видео).
    Future<void> connectVideo(_Harness h) async {
      await h.service.startCall('bob', video: true);
      await h.service.handleAnswer(<String, dynamic>{
        'type': 'call_answer',
        'call_id': h.service.callId,
        'sdp': _sdp,
        'video': true,
      });
      h.rtcs.single.emitState('connected');
    }

    test(
      'своя камера без кадров → видео выключено, звонок продолжается',
      () async {
        final lines = <String>[];
        final h = _harness(
          onStats: lines.add,
          videoWatchInterval: const Duration(milliseconds: 10),
          noVideoFramesTimeout: const Duration(milliseconds: 60),
        );
        await connectVideo(h);
        final rtc = h.rtcs.single;

        await Future<void>.delayed(const Duration(milliseconds: 160));

        final snap = h.service.snapshot;
        expect(snap.localVideoBlocked, isTrue);
        expect(snap.videoEnabled, isFalse);
        expect(snap.localVideoActive, isFalse);
        // Тип звонка не меняется: видеозвонок продолжается без своего видео.
        expect(snap.videoCall, isTrue);
        expect(snap.state, CallState.connected);
        // Свой видеотрек выключен платформой.
        expect(rtc.lastVideoEnabled, isFalse);
        expect(rtc.videoEnableCalls, 1);
        expect(
          lines.any(
            (String l) =>
                l.contains('[call][video]') &&
                l.contains('своя камера не даёт кадров'),
          ),
          isTrue,
        );
      },
    );

    test('своя камера даёт кадры → деградации нет', () async {
      final h = _harness(
        videoWatchInterval: const Duration(milliseconds: 10),
        noVideoFramesTimeout: const Duration(milliseconds: 60),
      );
      await connectVideo(h);
      final rtc = h.rtcs.single..growOwnVideoFrames = true;

      await Future<void>.delayed(const Duration(milliseconds: 160));

      final snap = h.service.snapshot;
      expect(snap.localVideoBlocked, isFalse);
      expect(snap.videoEnabled, isTrue);
      expect(snap.localVideoActive, isTrue);
      expect(rtc.videoEnableCalls, 0);
      expect(rtc.videoStatsPolls, greaterThan(0));
    });

    test('порог: пока таймаут не вышел, деградации нет', () async {
      final h = _harness(
        videoWatchInterval: const Duration(milliseconds: 10),
        noVideoFramesTimeout: const Duration(milliseconds: 250),
      );
      await connectVideo(h);

      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(h.service.snapshot.localVideoBlocked, isFalse);
      expect(h.service.snapshot.videoEnabled, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(h.service.snapshot.localVideoBlocked, isTrue);
      expect(h.service.snapshot.videoEnabled, isFalse);
    });

    test('видео собеседника без кадров → заглушка, звонок жив', () async {
      final lines = <String>[];
      final h = _harness(
        onStats: lines.add,
        videoWatchInterval: const Duration(milliseconds: 10),
        noVideoFramesTimeout: const Duration(milliseconds: 60),
      );
      await connectVideo(h);
      final rtc = h.rtcs.single..growOwnVideoFrames = true;
      rtc.emitRemoteVideo();
      expect(h.service.snapshot.remoteVideoActive, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 160));

      final snap = h.service.snapshot;
      expect(snap.remoteVideoBlocked, isTrue);
      expect(snap.remoteVideoActive, isFalse);
      // Своя камера работает, звонок продолжается.
      expect(snap.videoEnabled, isTrue);
      expect(snap.localVideoBlocked, isFalse);
      expect(snap.videoCall, isTrue);
      expect(snap.state, CallState.connected);
      expect(
        lines.any(
          (String l) =>
              l.contains('[call][video]') &&
              l.contains('видео собеседника не приходит'),
        ),
        isTrue,
      );
    });

    test('видео собеседника идёт кадрами → уведомления нет', () async {
      final h = _harness(
        videoWatchInterval: const Duration(milliseconds: 10),
        noVideoFramesTimeout: const Duration(milliseconds: 60),
      );
      await connectVideo(h);
      final rtc = h.rtcs.single
        ..growOwnVideoFrames = true
        ..growRemoteVideoFrames = true;
      rtc.emitRemoteVideo();

      await Future<void>.delayed(const Duration(milliseconds: 160));

      final snap = h.service.snapshot;
      expect(snap.remoteVideoBlocked, isFalse);
      expect(snap.remoteVideoActive, isTrue);
    });

    test('видео собеседника пропало, потом кадры пошли → возврат', () async {
      final h = _harness(
        videoWatchInterval: const Duration(milliseconds: 10),
        noVideoFramesTimeout: const Duration(milliseconds: 60),
      );
      await connectVideo(h);
      final rtc = h.rtcs.single..growOwnVideoFrames = true;
      rtc.emitRemoteVideo();

      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(h.service.snapshot.remoteVideoBlocked, isTrue);

      rtc.growRemoteVideoFrames = true;
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final snap = h.service.snapshot;
      expect(snap.remoteVideoBlocked, isFalse);
      expect(snap.remoteVideoActive, isTrue);
    });

    test('без удалённого видеотрека уведомления о видео нет', () async {
      final h = _harness(
        videoWatchInterval: const Duration(milliseconds: 10),
        noVideoFramesTimeout: const Duration(milliseconds: 60),
      );
      await connectVideo(h);
      h.rtcs.single.growOwnVideoFrames = true;

      await Future<void>.delayed(const Duration(milliseconds: 160));

      final snap = h.service.snapshot;
      expect(snap.remoteVideoBlocked, isFalse);
      expect(snap.remoteVideoActive, isFalse);
    });

    test('включение камеры снова снимает уведомление', () async {
      final h = _harness(
        videoWatchInterval: const Duration(milliseconds: 10),
        noVideoFramesTimeout: const Duration(milliseconds: 60),
      );
      await connectVideo(h);
      final rtc = h.rtcs.single;
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(h.service.snapshot.localVideoBlocked, isTrue);

      // Пользователь включает камеру снова: уведомление снимаем сразу.
      await h.service.setVideoEnabled(true);
      var snap = h.service.snapshot;
      expect(snap.localVideoBlocked, isFalse);
      expect(snap.videoEnabled, isTrue);
      expect(rtc.lastVideoEnabled, isTrue);

      // Кадров по-прежнему нет — детект срабатывает снова.
      await Future<void>.delayed(const Duration(milliseconds: 160));
      snap = h.service.snapshot;
      expect(snap.localVideoBlocked, isTrue);
      expect(snap.videoEnabled, isFalse);
    });

    test('камера выключена кнопкой — ложной деградации нет', () async {
      final h = _harness(
        videoWatchInterval: const Duration(milliseconds: 10),
        noVideoFramesTimeout: const Duration(milliseconds: 60),
      );
      await connectVideo(h);
      await h.service.setVideoEnabled(false);

      await Future<void>.delayed(const Duration(milliseconds: 160));

      final snap = h.service.snapshot;
      expect(snap.videoEnabled, isFalse);
      expect(snap.localVideoBlocked, isFalse);
      expect(snap.videoCall, isTrue);
    });

    test('ошибка платформы в videoStats не роняет звонок', () async {
      final h = _harness(
        videoWatchInterval: const Duration(milliseconds: 10),
        noVideoFramesTimeout: const Duration(milliseconds: 60),
      );
      await connectVideo(h);
      h.rtcs.single.throwOnVideoStats = true;

      await Future<void>.delayed(const Duration(milliseconds: 160));

      final snap = h.service.snapshot;
      expect(snap.state, CallState.connected);
      expect(snap.localVideoBlocked, isFalse);
      expect(snap.videoEnabled, isTrue);
    });

    test(
      'платформа не отдаёт статистику (null) → вывода о кадрах нет',
      () async {
        final h = _harness(
          videoWatchInterval: const Duration(milliseconds: 10),
          noVideoFramesTimeout: const Duration(milliseconds: 60),
        );
        await connectVideo(h);
        h.rtcs.single.videoStatsValue = null;

        await Future<void>.delayed(const Duration(milliseconds: 160));

        expect(h.service.snapshot.localVideoBlocked, isFalse);
        expect(h.service.snapshot.videoEnabled, isTrue);
        expect(h.rtcs.single.videoStatsPolls, greaterThan(0));
      },
    );

    test('аудиозвонок: счётчики кадров не опрашиваются', () async {
      final h = _harness(
        videoWatchInterval: const Duration(milliseconds: 10),
        noVideoFramesTimeout: const Duration(milliseconds: 60),
      );
      await h.service.startCall('bob');
      await h.service.handleAnswer(<String, dynamic>{
        'type': 'call_answer',
        'call_id': h.service.callId,
        'sdp': _sdp,
      });
      h.rtcs.single.emitState('connected');

      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(h.rtcs.single.videoStatsPolls, 0);
      expect(h.service.snapshot.localVideoBlocked, isFalse);
    });

    test('опрос прекращается после завершения звонка', () async {
      final h = _harness(
        videoWatchInterval: const Duration(milliseconds: 10),
        noVideoFramesTimeout: const Duration(minutes: 5),
      );
      await connectVideo(h);
      final rtc = h.rtcs.single;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(rtc.videoStatsPolls, greaterThan(0));

      await h.service.endCall();
      final after = rtc.videoStatsPolls;
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(rtc.videoStatsPolls, after);
    });

    test('завершение звонка сбрасывает флаги «видео нет»', () async {
      final h = _harness(
        videoWatchInterval: const Duration(milliseconds: 10),
        noVideoFramesTimeout: const Duration(milliseconds: 60),
      );
      await connectVideo(h);
      h.rtcs.single.emitRemoteVideo();
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(h.service.snapshot.localVideoBlocked, isTrue);
      expect(h.service.snapshot.remoteVideoBlocked, isTrue);

      await h.service.endCall();

      final snap = h.service.snapshot;
      expect(snap.localVideoBlocked, isFalse);
      expect(snap.remoteVideoBlocked, isFalse);
      expect(snap.videoCall, isFalse);
    });
  });
}
