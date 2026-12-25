/// Голосовые звонки 1-на-1: WebRTC-клиент и signaling (PROTOCOL.md §4.13).
///
/// Модуль 3: сервис не знает про UI и про WebSocket — исходящие кадры уходят
/// через колбэк `send` (обычно `WsClient.send`), входящие передаются методами
/// `handle*`. Это позволяет тестировать логику звонка без реального WebRTC и
/// сети (фейковая реализация [CallRtc]).
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;

import 'system_notifications.dart';

/// Таймаут звонка без ответа. Совпадает с серверным (PROTOCOL.md §4.13.3
/// п.2): 30 с без `call_answer` — звонок завершается.
const Duration kCallTimeout = Duration(seconds: 30);

/// Таймаут установления ICE-соединения после `call_answer`. Страховка от
/// «зависшего» звонка, если платформа не прислала состояние connected.
const Duration kCallConnectTimeout = Duration(seconds: 30);

/// Порт TURN/STUN по умолчанию — для фолбэка, когда сервер не прислал
/// `ice_servers` в `auth_ok`.
const int kDefaultTurnPort = 3478;

/// Интервал опроса WebRTC-статистики звука в соединённом звонке
/// (диагностика «идёт ли звук» — см. `CallService.onStats`).
const Duration kCallStatsInterval = Duration(seconds: 2);

/// Состояния звонка.
///
/// `idle → calling → ringing → connected → ended`:
/// - [calling] — исходящий звонок: offer отправлен, ждём answer;
/// - [ringing] — входящий звонок: получили `call_offer`, ждём решения
///   пользователя («Принять» / «Отклонить»);
/// - [connected] — ICE-соединение установлено, звук идёт;
/// - [ended] — звонок завершён (причина — в [CallSnapshot.endReason]).
enum CallState { idle, calling, ringing, connected, ended }

/// Причина завершения звонка (значения `reason` в кадре `call_end`).
///
/// `timeout` и `offline` может прислать только сервер (PROTOCOL.md §4.13.1).
enum CallEndReason {
  hangup('hangup'),
  reject('reject'),
  timeout('timeout'),
  offline('offline'),
  error('error');

  const CallEndReason(this.wire);

  /// Значение `reason` в протоколе.
  final String wire;

  /// Разбор `reason` из кадра `call_end` (неизвестное → [hangup]).
  static CallEndReason parse(String? raw) {
    for (final r in CallEndReason.values) {
      if (r.wire == raw) return r;
    }
    return CallEndReason.hangup;
  }
}

/// Снимок состояния звонка (для провайдера и UI).
class CallSnapshot {
  const CallSnapshot({
    required this.state,
    this.callId,
    this.peerId,
    this.incoming = false,
    this.endReason,
    this.connectedAt,
    this.muted = false,
    this.speakerOn = false,
  });

  /// Нет звонка.
  static const CallSnapshot idle = CallSnapshot(state: CallState.idle);

  final CallState state;

  /// Идентификатор звонка (генерирует инициатор; сервер не меняет).
  final String? callId;

  /// Собеседник (clientId).
  final String? peerId;

  /// Входящий ли звонок (для UI входящего звонка).
  final bool incoming;

  /// Причина завершения (только в состоянии [CallState.ended]).
  final CallEndReason? endReason;

  /// Момент установления соединения (для таймера длительности в UI).
  /// null, пока звонок не в [CallState.connected].
  final DateTime? connectedAt;

  /// Микрофон выключен кнопкой в UI.
  final bool muted;

  /// Включена громкая связь (только Android/iOS).
  final bool speakerOn;

  /// Звонок идёт (идёт вызов, звенит или уже соединён).
  bool get isActive =>
      state == CallState.calling ||
      state == CallState.ringing ||
      state == CallState.connected;

  @override
  bool operator ==(Object other) =>
      other is CallSnapshot &&
      other.state == state &&
      other.callId == callId &&
      other.peerId == peerId &&
      other.incoming == incoming &&
      other.endReason == endReason &&
      other.connectedAt == connectedAt &&
      other.muted == muted &&
      other.speakerOn == speakerOn;

  @override
  int get hashCode => Object.hash(
    state,
    callId,
    peerId,
    incoming,
    endReason,
    connectedAt,
    muted,
    speakerOn,
  );

  @override
  String toString() =>
      'CallSnapshot($state, call=$callId, peer=$peerId, '
      'incoming=$incoming, reason=$endReason, muted=$muted, '
      'speaker=$speakerOn)';
}

/// Конфигурация RTCPeerConnection из URL, присланных сервером в
/// `auth_ok.ice_servers` (PROTOCOL.md §4.2).
///
/// Сервер отдаёт адреса TURN/STUN **без credentials** — их клиент подставляет
/// сам: `username = clientId`, `credential = bearer-токен` (инвариант 2: TURN
/// проверяет тот же токен, что и WebSocket). Если сервер список не прислал
/// (старая версия) — фолбэк на `stun/turn:<host>:3478` из адреса подключения.
Map<String, dynamic> buildIceConfiguration({
  required List<String> urls,
  required String clientId,
  required String token,
  required String fallbackHost,
  int fallbackPort = kDefaultTurnPort,
}) {
  var source = urls
      .map((u) => u.trim())
      .where((u) => u.isNotEmpty)
      .toList(growable: false);
  if (source.isEmpty) {
    source = <String>[
      'stun:$fallbackHost:$fallbackPort',
      'turn:$fallbackHost:$fallbackPort?transport=udp',
    ];
  }
  final stun = <String>[];
  final turn = <String>[];
  for (final u in source) {
    final l = u.toLowerCase();
    if (l.startsWith('stun:') || l.startsWith('stuns:')) {
      stun.add(u);
    } else if (l.startsWith('turn:') || l.startsWith('turns:')) {
      turn.add(u);
    }
  }
  return <String, dynamic>{
    'iceServers': <Map<String, dynamic>>[
      // STUN без авторизации.
      if (stun.isNotEmpty) <String, dynamic>{'urls': stun},
      // TURN: один набор credentials на все URL (они с одного сервера).
      if (turn.isNotEmpty)
        <String, dynamic>{
          'urls': turn,
          'username': clientId,
          'credential': token,
        },
    ],
    // Сначала P2P, TURN — фолбэк (docs/calls/01-architecture.md, «Модель ICE»).
    'iceTransportPolicy': 'all',
    'sdpSemantics': 'unified-plan',
  };
}

/// Снимок WebRTC-статистики звука звонка (диагностика: идут ли пакеты и
/// есть ли уровень голоса собеседника). Источник — `getStats()`
/// (`inbound-rtp`/`outbound-rtp` + выбранная `candidate-pair`).
class CallAudioStats {
  const CallAudioStats({
    this.packetsSent = 0,
    this.bytesSent = 0,
    this.packetsReceived = 0,
    this.bytesReceived = 0,
    this.packetsLost = 0,
    this.jitter,
    this.audioLevel,
    this.totalAudioEnergy,
    this.rttMs,
    this.candidatePair,
  });

  /// Отправлено в сторону собеседника (наш микрофон).
  final int packetsSent;
  final int bytesSent;

  /// Получено от собеседника (его голос).
  final int packetsReceived;
  final int bytesReceived;
  final int packetsLost;

  /// Дрожание (джиттер) входящего потока, секунды.
  final double? jitter;

  /// Уровень громкости входящего звука (0..1); null — платформа не отдала.
  final double? audioLevel;

  /// Накопленная энергия входящего звука (растёт, пока собеседник говорит).
  final double? totalAudioEnergy;

  /// Round-trip time выбранной пары кандидатов, миллисекунды.
  final double? rttMs;

  /// Типы кандидатов выбранной пары: `host→srflx`, `relay→host`, ...
  final String? candidatePair;

  /// От собеседника уже пришли аудиоданные (без этого звука нет).
  bool get hasIncoming => packetsReceived > 0 || bytesReceived > 0;

  /// Строка для лога: `in(pkts=.. bytes=.. lost=.. jitter=.. level=..
  /// energy=..) out(pkts=.. bytes=..) rtt=..ms pair=..`.
  String toLogLine() {
    String opt(num? v, {int digits = 3}) =>
        v == null ? '-' : v.toStringAsFixed(digits);
    final rtt = rttMs == null ? '-' : '${rttMs!.toStringAsFixed(0)}ms';
    return 'in(pkts=$packetsReceived bytes=$bytesReceived '
        'lost=$packetsLost jitter=${opt(jitter, digits: 4)} '
        'level=${opt(audioLevel)} energy=${opt(totalAudioEnergy)}) '
        'out(pkts=$packetsSent bytes=$bytesSent) '
        'rtt=$rtt pair=${candidatePair ?? '-'}';
  }

  @override
  String toString() => 'CallAudioStats(${toLogLine()})';
}

/// Разбор отчётов `RTCPeerConnection.getStats()` в [CallAudioStats].
///
/// Звонки только голосовые, поэтому `inbound-rtp`/`outbound-rtp` без
/// `kind`/`mediaType` тоже считаем звуком. По выбранной `candidate-pair`
/// видно, идёт ли соединение напрямую (host/srflx) или через TURN (relay).
/// null — отчётов по звуку ещё нет.
CallAudioStats? parseAudioStats(Iterable<webrtc.StatsReport> reports) {
  num? packetsSent, bytesSent, packetsReceived, bytesReceived, packetsLost;
  num? jitter, audioLevel, audioEnergy, rtt;
  String? selectedLocal, selectedRemote;
  final candidateTypes = <String, String>{};

  for (final r in reports) {
    // Кандидаты: в libwebrtc (flutter_webrtc) — local-candidate и
    // remote-candidate, в браузерном API — candidate.
    if (r.type == 'candidate' ||
        r.type == 'local-candidate' ||
        r.type == 'remote-candidate') {
      final t = r.values['candidateType'];
      if (t is String) candidateTypes[r.id] = t;
    }
  }

  for (final r in reports) {
    final v = r.values;
    if (r.type == 'inbound-rtp' && _isAudioReport(v)) {
      bytesReceived = _num(v['bytesReceived']) ?? bytesReceived;
      packetsReceived = _num(v['packetsReceived']) ?? packetsReceived;
      packetsLost = _num(v['packetsLost']) ?? packetsLost;
      jitter = _num(v['jitter']) ?? jitter;
      audioLevel = _num(v['audioLevel']) ?? audioLevel;
      audioEnergy = _num(v['totalAudioEnergy']) ?? audioEnergy;
    } else if (r.type == 'outbound-rtp' && _isAudioReport(v)) {
      bytesSent = _num(v['bytesSent']) ?? bytesSent;
      packetsSent = _num(v['packetsSent']) ?? packetsSent;
    } else if (r.type == 'candidate-pair') {
      // Выбранная пара: nominated в libwebrtc, selected в части реализаций.
      final chosen =
          v['nominated'] == true ||
          v['selected'] == true ||
          v['state'] == 'succeeded';
      if (chosen) {
        rtt = _num(v['currentRoundTripTime']) ?? rtt;
        selectedLocal = v['localCandidateId'] as String? ?? selectedLocal;
        selectedRemote = v['remoteCandidateId'] as String? ?? selectedRemote;
      }
    }
  }

  if (bytesReceived == null &&
      packetsReceived == null &&
      bytesSent == null &&
      packetsSent == null) {
    return null;
  }

  String? pair;
  if (selectedLocal != null && selectedRemote != null) {
    final local = candidateTypes[selectedLocal];
    final remote = candidateTypes[selectedRemote];
    if (local != null && remote != null) pair = '$local→$remote';
  }

  return CallAudioStats(
    packetsSent: (packetsSent ?? 0).toInt(),
    bytesSent: (bytesSent ?? 0).toInt(),
    packetsReceived: (packetsReceived ?? 0).toInt(),
    bytesReceived: (bytesReceived ?? 0).toInt(),
    packetsLost: (packetsLost ?? 0).toInt(),
    jitter: jitter?.toDouble(),
    audioLevel: audioLevel?.toDouble(),
    totalAudioEnergy: audioEnergy?.toDouble(),
    // currentRoundTripTime в отчётах — в секундах.
    rttMs: rtt == null ? null : rtt * 1000.0,
    candidatePair: pair,
  );
}

/// Звуковой ли это отчёт (у голосовых звонков других типов медиа нет).
bool _isAudioReport(Map<dynamic, dynamic> values) {
  final kind = values['kind'] ?? values['mediaType'];
  return kind == null || kind == 'audio';
}

/// Число из значения отчёта (строки тоже встречаются в части платформ).
num? _num(Object? v) {
  if (v is num) return v;
  if (v is String) return num.tryParse(v);
  return null;
}

/// Фасад над WebRTC (RTCPeerConnection + микрофон).
///
/// Реализация по умолчанию — [FlutterCallRtc] поверх flutter_webrtc; в
/// unit-тестах подменяется фейком, чтобы проверять логику звонка без плагина.
abstract class CallRtc {
  /// Колбэк: локальный ICE-кандидат для отправки собеседнику (trickle).
  void Function(Map<String, dynamic> candidate)? onIceCandidate;

  /// Колбэк: удалённый медиапоток (голос собеседника).
  void Function(webrtc.MediaStream stream)? onRemoteStream;

  /// Колбэк: состояние соединения: `connected`/`failed`/`closed`/...
  void Function(String state)? onConnectionState;

  /// Открывает микрофон и добавляет аудиотрек в peer connection.
  Future<void> startLocalAudio();

  /// Создаёт SDP offer (unified-plan).
  Future<String> createOffer();

  /// Создаёт SDP answer на принятый offer.
  Future<String> createAnswer();

  /// Устанавливает локальное описание ([type] — `offer` или `answer`).
  Future<void> setLocalDescription(String sdp, String type);

  /// Устанавливает удалённое описание ([type] — `offer` или `answer`).
  Future<void> setRemoteDescription(String sdp, String type);

  /// Добавляет удалённый ICE-кандидат (RTCIceCandidateInit как JSON).
  Future<void> addIceCandidate(Map<String, dynamic> candidate);

  /// Выключает/включает микрофон (кнопка «Микрофон» в UI).
  Future<void> setMicrophoneMuted(bool muted);

  /// Включает/выключает громкую связь (только Android/iOS; на десктопе no-op).
  Future<void> setSpeakerphoneOn(bool enabled);

  /// «Закрепляет» аудио-менеджер платформы за текущим звонком (Android:
  /// переактивация `AudioSwitchManager` + повторное применение маршрута).
  /// По умолчанию — no-op (десктоп, iOS, фейки в тестах).
  Future<void> pinAudio() async {}

  /// Закрывает peer connection и останавливает микрофон (идемпотентно).
  Future<void> close();

  /// Статистика звука (`getStats()`) — для диагностики «идёт ли звук»
  /// (`CallService.onStats`). null — соединения нет или платформа
  /// статистику не отдала; ошибки платформы наружу не выпускаем.
  Future<CallAudioStats?> audioStats();
}

/// Реализация [CallRtc] поверх flutter_webrtc.
class FlutterCallRtc implements CallRtc {
  FlutterCallRtc(this._configuration);

  /// Конфигурация RTCPeerConnection (iceServers + политика ICE) — см.
  /// [buildIceConfiguration].
  final Map<String, dynamic> _configuration;

  webrtc.RTCPeerConnection? _pc;
  webrtc.MediaStream? _local;

  /// Громкая связь (кнопка «Динамик» в UI): false — гарнитура/ухо.
  /// Держим здесь, чтобы «пин» аудио применял актуальный маршрут.
  bool _speakerOn = false;

  /// Android: «звонковая» аудио-конфигурация закреплена (один раз на процесс).
  static bool _audioConfigured = false;

  @override
  void Function(Map<String, dynamic> candidate)? onIceCandidate;

  @override
  void Function(webrtc.MediaStream stream)? onRemoteStream;

  @override
  void Function(String state)? onConnectionState;

  /// Android: одноразово фиксируем «звонковую» конфигурацию плагина
  /// (`MODE_IN_COMMUNICATION`, `USAGE_VOICE_COMMUNICATION` — дефолт
  /// flutter_webrtc, но пусть будет явно, чтобы её не сбил другой режим).
  Future<void> _ensureCallAudioConfiguration() async {
    if (!Platform.isAndroid || _audioConfigured) return;
    try {
      await webrtc.Helper.setAndroidAudioConfiguration(
        webrtc.AndroidAudioConfiguration.communication,
      );
      _audioConfigured = true;
    } catch (_) {
      // Платформа не дала применить конфигурацию — остаются дефолты плагина.
    }
  }

  /// Закрепляет аудио-менеджер flutter_webrtc за звонком (Android):
  /// переактивация `AudioSwitchManager` + маршрут по [_speakerOn].
  Future<void> _pinAudio() =>
      SystemNotifications.pinCallAudio(speakerOn: _speakerOn);

  @override
  Future<void> pinAudio() => _pinAudio();

  /// Peer connection создаётся лениво и один раз на звонок.
  Future<webrtc.RTCPeerConnection> _ensurePc() async {
    final existing = _pc;
    if (existing != null) return existing;
    final pc = await webrtc.createPeerConnection(_configuration);
    pc.onIceCandidate = (c) {
      // Пустой candidate — сигнал «сбор кандидатов завершён», отправлять нечего.
      final raw = c.candidate;
      if (raw == null || raw.isEmpty) return;
      onIceCandidate?.call(<String, dynamic>{
        'candidate': raw,
        'sdpMid': c.sdpMid,
        'sdpMLineIndex': c.sdpMLineIndex,
      });
    };
    pc.onTrack = (event) {
      final streams = event.streams;
      if (streams.isEmpty) return;
      // Пришёл голос собеседника: аудио-менеджер точно должен быть активен
      // (плагин мог отпустить его в dispose прошлого PeerConnection).
      unawaited(_pinAudio());
      onRemoteStream?.call(streams.first);
    };
    pc.onConnectionState = (st) => onConnectionState?.call(_pcStateName(st));
    // libwebrtc (в частности Linux) не всегда поднимает onConnectionState —
    // дублируем ключевые состояния ICE-соединения.
    pc.onIceConnectionState = (st) {
      if (st == webrtc.RTCIceConnectionState.RTCIceConnectionStateConnected ||
          st == webrtc.RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        onConnectionState?.call('connected');
      } else if (st ==
          webrtc.RTCIceConnectionState.RTCIceConnectionStateFailed) {
        onConnectionState?.call('failed');
      }
    };
    _pc = pc;
    return pc;
  }

  @override
  Future<void> startLocalAudio() async {
    // Порядок важен: разрешения → getUserMedia → PeerConnection.
    // `createPeerConnection` — первый вызов flutter_webrtc, а он тянет за
    // собой нативный `initialize()` (PeerConnectionFactory + ADM
    // JavaAudioDeviceModule). Если ADM поднимется до гранта RECORD_AUDIO,
    // звук может «умереть» — поэтому сначала разрешения, затем микрофон, и
    // только потом PeerConnection.
    if (!await SystemNotifications.requestCallPermissions()) {
      throw StateError('RECORD_AUDIO не разрешён');
    }
    await _ensureCallAudioConfiguration();
    await _pinAudio();
    // Только голос: видео не запрашиваем (модель продукта — только звонки).
    final stream = await webrtc.navigator.mediaDevices.getUserMedia(
      <String, dynamic>{'audio': true, 'video': false},
    );
    _local = stream;
    // Микрофон открыт — закрепляем аудио-менеджер ещё раз (до и после PC).
    await _pinAudio();
    final pc = await _ensurePc();
    for (final track in stream.getAudioTracks()) {
      await pc.addTrack(track, stream);
    }
    await _pinAudio();
  }

  @override
  Future<String> createOffer() async {
    final pc = await _ensurePc();
    final desc = await pc.createOffer(<String, dynamic>{});
    return desc.sdp ?? '';
  }

  @override
  Future<String> createAnswer() async {
    final pc = await _ensurePc();
    final desc = await pc.createAnswer(<String, dynamic>{});
    return desc.sdp ?? '';
  }

  @override
  Future<void> setLocalDescription(String sdp, String type) async {
    final pc = await _ensurePc();
    await pc.setLocalDescription(webrtc.RTCSessionDescription(sdp, type));
  }

  @override
  Future<void> setRemoteDescription(String sdp, String type) async {
    final pc = await _ensurePc();
    await pc.setRemoteDescription(webrtc.RTCSessionDescription(sdp, type));
    // Удалённый поток пришёл — закрепляем маршрут/фокус за этим звонком.
    await _pinAudio();
  }

  @override
  Future<void> addIceCandidate(Map<String, dynamic> candidate) async {
    final pc = await _ensurePc();
    await pc.addCandidate(
      webrtc.RTCIceCandidate(
        candidate['candidate'] as String?,
        candidate['sdpMid'] as String?,
        (candidate['sdpMLineIndex'] as num?)?.toInt(),
      ),
    );
  }

  @override
  Future<CallAudioStats?> audioStats() async {
    final pc = _pc;
    if (pc == null) return null;
    try {
      final reports = await pc.getStats();
      return parseAudioStats(reports);
    } catch (_) {
      // Платформа не умеет getStats — диагностика просто молчит.
      return null;
    }
  }

  @override
  Future<void> setMicrophoneMuted(bool muted) async {
    // Трек: `enabled=false` прекращает отправку голоса на всех платформах
    // (включая Linux, где микшер устройства плагин не умеет глушить).
    final local = _local;
    if (local != null) {
      for (final track in local.getAudioTracks()) {
        try {
          track.enabled = !muted;
        } catch (_) {}
      }
    }
    // Аудио-менеджер плагина мог быть отпущен (stop() прошлого звонка) —
    // закрепляем его перед и после вызова Helper.
    await _pinAudio();
    // Уровень аудиоустройства: Android/iOS/macOS (на остальных — no-op).
    try {
      await webrtc.Helper.setMicrophoneMuted(muted);
    } catch (_) {}
    await _pinAudio();
  }

  @override
  Future<void> setSpeakerphoneOn(bool enabled) async {
    // Громкая связь есть только на мобильных; на десктопе — no-op.
    if (!Platform.isAndroid && !Platform.isIOS) return;
    _speakerOn = enabled;
    // Маршрут вывода применяем и через pin (Android: AudioSwitchManager
    // выбирает Bluetooth/проводные наушники → ухо при speakerOn=false).
    await _pinAudio();
    try {
      await webrtc.Helper.setSpeakerphoneOn(enabled);
    } catch (_) {}
    await _pinAudio();
  }

  @override
  Future<void> close() async {
    final pc = _pc;
    _pc = null;
    final local = _local;
    _local = null;
    _speakerOn = false;
    if (pc != null) {
      try {
        await pc.close();
      } catch (_) {}
      try {
        await pc.dispose();
      } catch (_) {}
    }
    if (local != null) {
      // Останавливает микрофон (иначе индикатор записи остаётся в системе).
      try {
        await local.dispose();
      } catch (_) {}
    }
    // Отпускаем аудио-менеджер плагина: звонок завершён. Нужно и для случая,
    // когда PeerConnection не успел создаться (не выдан RECORD_AUDIO) — иначе
    // аудиорежим/фокус остались бы «звонковыми».
    await SystemNotifications.releaseCallAudio();
  }

  /// Состояние peer connection в терминах [CallRtc.onConnectionState].
  static String _pcStateName(webrtc.RTCPeerConnectionState st) {
    switch (st) {
      case webrtc.RTCPeerConnectionState.RTCPeerConnectionStateConnected:
        return 'connected';
      case webrtc.RTCPeerConnectionState.RTCPeerConnectionStateFailed:
        return 'failed';
      case webrtc.RTCPeerConnectionState.RTCPeerConnectionStateClosed:
        return 'closed';
      case webrtc.RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
        return 'disconnected';
      case webrtc.RTCPeerConnectionState.RTCPeerConnectionStateConnecting:
        return 'connecting';
      case webrtc.RTCPeerConnectionState.RTCPeerConnectionStateNew:
        return 'new';
    }
  }
}

/// Отправка signaling-кадра на сервер (обычно `WsClient.send`).
/// `false` — соединения нет, кадр не ушёл.
typedef CallSignaler = bool Function(Map<String, dynamic> frame);

/// Фабрика WebRTC-соединения: в тестах подменяется фейком [CallRtc].
typedef CallRtcFactory = CallRtc Function(Map<String, dynamic> configuration);

/// Голосовой звонок 1-на-1: WebRTC + signaling (PROTOCOL.md §4.13).
///
/// Сервис не знает про WebSocket: исходящие кадры уходят через [send],
/// входящие передаются в [handleIncomingOffer], [handleAnswer], [handleIce],
/// [handleEnd], [handleReject]. Состояния: idle → calling → ringing →
/// connected → ended.
class CallService {
  CallService({
    required CallSignaler send,
    required CallRtcFactory createRtc,
    required Map<String, dynamic> Function() iceConfiguration,
    this.timeout = kCallTimeout,
    this.connectTimeout = kCallConnectTimeout,
    this.statsInterval = kCallStatsInterval,
    this.onStats,
  }) : _send = send,
       _createRtc = createRtc,
       _iceConfiguration = iceConfiguration;

  /// Таймаут ожидания ответа (calling/ringing) — 30 с, как на сервере.
  final Duration timeout;

  /// Таймаут ICE-соединения после answer (страховка от «зависшего» звонка).
  final Duration connectTimeout;

  /// Интервал опроса статистики звука (`getStats()`) в соединённом звонке.
  final Duration statsInterval;

  /// Колбэк диагностики звука: строка `[call][stats] ...` раз в
  /// [statsInterval], пока звонок в `connected`. Задаётся только в
  /// debug-сборке (`kDebugMode`); null — статистику не опрашиваем вовсе.
  final void Function(String line)? onStats;

  final CallSignaler _send;
  final CallRtcFactory _createRtc;
  final Map<String, dynamic> Function() _iceConfiguration;

  /// Колбэк для провайдера/UI: вызывается на каждое изменение состояния.
  void Function(CallSnapshot snapshot)? onChanged;

  CallState _state = CallState.idle;
  String? _callId;
  String? _peerId;
  bool _incoming = false;
  CallEndReason? _endReason;
  DateTime? _connectedAt;
  bool _muted = false;
  bool _speakerOn = false;

  /// SDP входящего offer — до принятия соединение и микрофон не поднимаем.
  String? _pendingOfferSdp;

  CallRtc? _rtc;
  webrtc.MediaStream? _remoteStream;
  Timer? _timeoutTimer;
  Timer? _connectTimer;

  /// Таймер опроса статистики звука (только в `connected` и только когда
  /// задан [onStats]).
  Timer? _statsTimer;

  /// Удалённое описание установлено — можно применять ICE-кандидаты.
  bool _remoteDescriptionSet = false;

  /// Разрешено отправлять локальные кандидаты (после ушедшего offer/answer).
  bool _canSendIce = false;

  /// Локальные кандидаты, собранные до отправки offer/answer.
  final List<Map<String, dynamic>> _outCandidates = [];

  /// Входящие кандидаты, пришедшие раньше SDP (trickle).
  final List<Map<String, dynamic>> _remoteCandidates = [];

  final Random _random = Random();

  /// Удалённый медиапоток (голос собеседника); null, пока трек не пришёл.
  /// Пригодится UI (Модуль 4): громкость/приглушение воспроизведения.
  webrtc.MediaStream? get remoteStream => _remoteStream;

  CallState get state => _state;
  String? get callId => _callId;
  String? get peerId => _peerId;
  CallEndReason? get endReason => _endReason;
  bool get isIncoming => _incoming;
  DateTime? get connectedAt => _connectedAt;
  bool get muted => _muted;
  bool get speakerOn => _speakerOn;

  /// Текущий снимок состояния (для UI/провайдера).
  CallSnapshot get snapshot => CallSnapshot(
    state: _state,
    callId: _callId,
    peerId: _peerId,
    incoming: _incoming,
    endReason: _endReason,
    connectedAt: _connectedAt,
    muted: _muted,
    speakerOn: _speakerOn,
  );

  /// Звонок идёт: вызов, входящий ringing или уже соединён.
  bool get _isBusy =>
      _state == CallState.calling ||
      _state == CallState.ringing ||
      _state == CallState.connected;

  /// Начать исходящий звонок: микрофон → offer → `call_offer` (calling).
  Future<void> startCall(String to) async {
    // Второй звонок во время активного игнорируем (только 1:1, без удержания).
    if (_isBusy) return;
    _reset();
    _callId = _newCallId();
    _peerId = to;
    _incoming = false;
    _set(CallState.calling);
    _armTimeout();
    try {
      final rtc = _openRtc();
      await rtc.startLocalAudio();
      // Аудио-менеджер мог быть отпущен прошлым звонком — закрепляем.
      await rtc.pinAudio();
      final sdp = await rtc.createOffer();
      await rtc.setLocalDescription(sdp, 'offer');
      _send(<String, dynamic>{
        'type': 'call_offer',
        'call_id': _callId,
        'to': to,
        'sdp': sdp,
      });
      _flushOutCandidates();
    } catch (_) {
      await _finish(CallEndReason.error, notifyPeer: true);
    }
  }

  /// Входящий `call_offer` (сервер добавил `from`): запоминаем SDP и
  /// переходим в ringing. Соединение и микрофон — только после [handleOffer].
  void handleIncomingOffer(Map<String, dynamic> frame) {
    final callId = frame['call_id'] as String?;
    final from = frame['from'] as String?;
    final sdp = frame['sdp'] as String?;
    if (callId == null || callId.isEmpty) return;
    if (from == null || from.isEmpty) return;
    if (sdp == null || sdp.isEmpty) return;
    if (_isBusy) return;
    _reset();
    _callId = callId;
    _peerId = from;
    _incoming = true;
    _pendingOfferSdp = sdp;
    _set(CallState.ringing);
    _armTimeout();
  }

  /// Принять входящий звонок: setRemoteDescription → answer → `call_answer`.
  ///
  /// [sdp] — SDP из `call_offer`; без аргумента берётся сохранённый в
  /// [handleIncomingOffer].
  Future<void> handleOffer([String? sdp]) async {
    final offerSdp = sdp ?? _pendingOfferSdp;
    final callId = _callId;
    if (_state != CallState.ringing || offerSdp == null || callId == null) {
      return;
    }
    _cancelTimeout();
    try {
      final rtc = _openRtc();
      await rtc.startLocalAudio();
      // Аудио-менеджер мог быть отпущен прошлым звонком — закрепляем.
      await rtc.pinAudio();
      await rtc.setRemoteDescription(offerSdp, 'offer');
      _remoteDescriptionSet = true;
      await _flushRemoteCandidates();
      final answer = await rtc.createAnswer();
      await rtc.setLocalDescription(answer, 'answer');
      _send(<String, dynamic>{
        'type': 'call_answer',
        'call_id': callId,
        'sdp': answer,
      });
      _flushOutCandidates();
      _armConnectTimeout();
    } catch (_) {
      await _finish(CallEndReason.error, notifyPeer: true);
    }
  }

  /// Псевдоним [handleOffer] для UI («Принять»).
  Future<void> acceptCall() => handleOffer();

  /// Входящий `call_answer` (звонящий): setRemoteDescription(answer).
  Future<void> handleAnswer(Map<String, dynamic> frame) async {
    final frameCallId = frame['call_id'] as String?;
    final sdp = frame['sdp'] as String?;
    if (frameCallId == null || frameCallId != _callId) return;
    if (sdp == null || sdp.isEmpty) return;
    // Ответ ждёт только инициатор в состоянии calling.
    if (_incoming || _state != CallState.calling) return;
    final rtc = _rtc;
    if (rtc == null) return;
    _cancelTimeout();
    _armConnectTimeout();
    try {
      await rtc.setRemoteDescription(sdp, 'answer');
      _remoteDescriptionSet = true;
      await _flushRemoteCandidates();
    } catch (_) {
      await _finish(CallEndReason.error, notifyPeer: true);
    }
  }

  /// Входящий `call_ice` (trickle-кандидат от собеседника).
  Future<void> handleIce(Map<String, dynamic> frame) async {
    final frameCallId = frame['call_id'] as String?;
    if (frameCallId == null || frameCallId != _callId) return;
    if (!_isBusy) return;
    final raw = frame['candidate'];
    if (raw is! Map) return;
    final candidate = Map<String, dynamic>.from(raw);
    if (!_remoteDescriptionSet) {
      // Кандидат пришёл раньше SDP — применим сразу после описания.
      _remoteCandidates.add(candidate);
      return;
    }
    await _applyRemoteCandidate(candidate);
  }

  /// Завершить звонок (кнопка «Завершить»/«Отмена»): `call_end` + close.
  ///
  /// [reason] — `hangup` (по умолчанию) или `error`; остальные значения
  /// протокол от клиента не принимает (PROTOCOL.md §4.13.1).
  Future<void> endCall({String reason = 'hangup'}) async {
    if (!_isBusy) return;
    final wire = reason == 'error' ? CallEndReason.error : CallEndReason.hangup;
    await _finish(wire, notifyPeer: true);
  }

  /// Отклонить входящий звонок (`call_reject`): соединение не поднималось.
  Future<void> rejectCall() async {
    final callId = _callId;
    if (_state != CallState.ringing || callId == null) return;
    _cancelTimers();
    _send(<String, dynamic>{'type': 'call_reject', 'call_id': callId});
    await _closeRtc();
    _set(CallState.ended, reason: CallEndReason.reject);
  }

  /// Кнопка «Микрофон»: выключить/включить захват голоса.
  ///
  /// Только во время звонка; состояние — в [CallSnapshot.muted]. Ошибки
  /// платформы не роняют звонок (звук просто останется как был).
  Future<void> setMicrophoneMuted(bool muted) async {
    if (!_isBusy) return;
    _muted = muted;
    _emit();
    final rtc = _rtc;
    if (rtc == null) return;
    try {
      await rtc.setMicrophoneMuted(muted);
    } catch (_) {}
  }

  /// Кнопка «Динамик» (Android/iOS): громкая связь вкл/выкл.
  Future<void> setSpeakerphoneOn(bool enabled) async {
    if (!_isBusy) return;
    _speakerOn = enabled;
    _emit();
    final rtc = _rtc;
    if (rtc == null) return;
    try {
      await rtc.setSpeakerphoneOn(enabled);
    } catch (_) {}
  }

  /// Входящий `call_end` от собеседника или сервера (`hangup`/`error`/
  /// `timeout`/`offline`). Ответный `call_end` не отправляем.
  Future<void> handleEnd(Map<String, dynamic> frame) async {
    final frameCallId = frame['call_id'] as String?;
    if (frameCallId == null || frameCallId != _callId) return;
    if (!_isBusy) return;
    final reason = CallEndReason.parse(frame['reason'] as String?);
    await _finish(reason, notifyPeer: false);
  }

  /// Входящий `call_reject` (вызываемый отклонил звонок).
  Future<void> handleReject(Map<String, dynamic> frame) async {
    final frameCallId = frame['call_id'] as String?;
    if (frameCallId == null || frameCallId != _callId) return;
    if (!_isBusy) return;
    await _finish(CallEndReason.reject, notifyPeer: false);
  }

  /// Обрыв WebSocket: звонок рвём локально (сервер сам пришлёт собеседнику
  /// `call_end error`, PROTOCOL.md §4.13.3 п.6).
  Future<void> handleDisconnected() async {
    if (!_isBusy) return;
    await _finish(CallEndReason.error, notifyPeer: false);
  }

  /// Освобождение ресурсов (выход из приложения / dispose провайдера).
  Future<void> dispose() async {
    _cancelTimers();
    await _closeRtc();
    _remoteStream = null;
    _state = CallState.idle;
    _callId = null;
    _peerId = null;
    _incoming = false;
    _endReason = null;
    _connectedAt = null;
    _muted = false;
    _speakerOn = false;
    _pendingOfferSdp = null;
    onChanged = null;
  }

  void _emit() => onChanged?.call(snapshot);

  void _set(CallState next, {CallEndReason? reason}) {
    _state = next;
    _endReason = reason;
    _emit();
  }

  /// Сброс полей сессии перед новым звонком (без уведомления слушателей).
  void _reset() {
    _cancelTimers();
    _callId = null;
    _peerId = null;
    _incoming = false;
    _endReason = null;
    _connectedAt = null;
    _muted = false;
    _speakerOn = false;
    _pendingOfferSdp = null;
    _remoteDescriptionSet = false;
    _canSendIce = false;
    _outCandidates.clear();
    _remoteCandidates.clear();
    _rtc = null;
    _state = CallState.idle;
  }

  /// Создаёт соединение и подписывается на его события.
  CallRtc _openRtc() {
    final rtc = _createRtc(_iceConfiguration());
    rtc.onIceCandidate = _onLocalCandidate;
    rtc.onConnectionState = _onConnectionState;
    rtc.onRemoteStream = _onRemoteStream;
    _rtc = rtc;
    return rtc;
  }

  void _onLocalCandidate(Map<String, dynamic> candidate) {
    // Кандидаты копим, пока не ушёл offer/answer: сервер пересылает `call_ice`
    // только участникам уже созданного звонка (PROTOCOL.md §4.13.3 п.3).
    if (!_canSendIce) {
      _outCandidates.add(candidate);
      return;
    }
    _sendIce(candidate);
  }

  void _sendIce(Map<String, dynamic> candidate) {
    final callId = _callId;
    if (callId == null) return;
    _send(<String, dynamic>{
      'type': 'call_ice',
      'call_id': callId,
      'candidate': candidate,
    });
  }

  void _flushOutCandidates() {
    _canSendIce = true;
    if (_outCandidates.isEmpty) return;
    final pending = List<Map<String, dynamic>>.from(_outCandidates);
    _outCandidates.clear();
    for (final c in pending) {
      _sendIce(c);
    }
  }

  Future<void> _flushRemoteCandidates() async {
    if (_remoteCandidates.isEmpty) return;
    final pending = List<Map<String, dynamic>>.from(_remoteCandidates);
    _remoteCandidates.clear();
    for (final c in pending) {
      await _applyRemoteCandidate(c);
    }
  }

  Future<void> _applyRemoteCandidate(Map<String, dynamic> candidate) async {
    final rtc = _rtc;
    if (rtc == null) return;
    try {
      await rtc.addIceCandidate(candidate);
    } catch (_) {
      // Бит/устаревший кандидат не должен ронять звонок.
    }
  }

  void _onConnectionState(String connState) {
    if (!_isBusy) return;
    if (connState == 'connected') {
      if (_state == CallState.connected) return;
      _cancelTimers();
      _connectedAt = DateTime.now();
      _set(CallState.connected);
      // Плагин мог «отпустить» аудио-менеджер (stop() в dispose прошлого
      // PeerConnection) — закрепляем аудио за этим звонком ещё раз.
      final rtc = _rtc;
      if (rtc != null) unawaited(rtc.pinAudio());
      // Диагностика звука: опрос getStats(), пока звонок соединён.
      _armStats();
      return;
    }
    // failed/closed — соединения больше нет, звонок завершаем.
    if (connState == 'failed' || connState == 'closed') {
      unawaited(_finish(CallEndReason.error, notifyPeer: true));
    }
  }

  void _onRemoteStream(webrtc.MediaStream stream) {
    // Воспроизведение удалённого голоса выполняет платформа (flutter_webrtc
    // подхватывает аудиотрек при onTrack); поток держим, пока живёт звонок.
    _remoteStream = stream;
  }

  /// Таймер 30 с: ответа нет — завершаем локально.
  void _armTimeout() {
    _cancelTimeout();
    _timeoutTimer = Timer(timeout, () {
      // `timeout` от клиента протокол не принимает, поэтому собеседнику
      // уходит `call_end error` (сервер к этому моменту сам рассылает
      // `call_end timeout`, PROTOCOL.md §4.13.3 п.2).
      unawaited(_finish(CallEndReason.timeout, notifyPeer: true));
    });
  }

  /// Таймер установления ICE-соединения после answer.
  void _armConnectTimeout() {
    _connectTimer?.cancel();
    _connectTimer = Timer(connectTimeout, () {
      if (_state == CallState.connected) return;
      unawaited(_finish(CallEndReason.error, notifyPeer: true));
    });
  }

  void _cancelTimeout() {
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
  }

  void _cancelTimers() {
    _cancelTimeout();
    _connectTimer?.cancel();
    _connectTimer = null;
    _statsTimer?.cancel();
    _statsTimer = null;
  }

  /// Запуск опроса статистики звука (только в `connected` и только в
  /// debug-диагностике: без [onStats] таймер не заводим).
  void _armStats() {
    if (onStats == null || _statsTimer != null) return;
    _statsTimer = Timer.periodic(statsInterval, (_) {
      unawaited(_pollStats());
    });
  }

  /// Один опрос `getStats()` с выводом строки диагностики в [onStats].
  Future<void> _pollStats() async {
    final log = onStats;
    if (log == null) return;
    final rtc = _rtc;
    if (rtc == null || _state != CallState.connected) return;
    CallAudioStats? stats;
    try {
      stats = await rtc.audioStats();
    } catch (_) {
      stats = null;
    }
    if (stats == null) {
      log('[call][stats] call=$_callId getStats: нет данных');
      return;
    }
    log('[call][stats] call=$_callId ${stats.toLogLine()}');
  }

  /// Завершение звонка: (опционально) `call_end`, close, состояние ended.
  Future<void> _finish(CallEndReason reason, {required bool notifyPeer}) async {
    final callId = _callId;
    _cancelTimers();
    if (notifyPeer && callId != null) {
      // `timeout`/`offline` клиент подделать не может — шлём `error`.
      final wire = reason == CallEndReason.hangup ? 'hangup' : 'error';
      _send(<String, dynamic>{
        'type': 'call_end',
        'call_id': callId,
        'reason': wire,
      });
    }
    await _closeRtc();
    _remoteStream = null;
    _pendingOfferSdp = null;
    // Микрофон/динамик — в исходное состояние (поток уже закрыт).
    _muted = false;
    _speakerOn = false;
    _set(CallState.ended, reason: reason);
  }

  Future<void> _closeRtc() async {
    final rtc = _rtc;
    _rtc = null;
    _canSendIce = false;
    _remoteDescriptionSet = false;
    _outCandidates.clear();
    _remoteCandidates.clear();
    if (rtc == null) return;
    try {
      await rtc.close();
    } catch (_) {}
  }

  /// Идентификатор звонка: генерирует инициатор (PROTOCOL.md §4.13.1).
  String _newCallId() {
    final rnd = _random.nextInt(0x7fffffff).toRadixString(16);
    return 'c-${DateTime.now().millisecondsSinceEpoch}-$rnd';
  }
}
