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

/// Задержка определения пути медиа (P2P/Relay) после входа в `connected`:
/// ICE-пара выбирается не мгновенно, поэтому первый `getStats()` делаем
/// чуть позже (диапазон 300–500 мс, см. `CallService.connectionPathDelay`).
const Duration kConnectionPathDelay = Duration(milliseconds: 400);

/// Интервал опроса счётчиков кадров видео в соединённом видеозвонке (детект
/// «камера не даёт кадров» / «видео собеседника не приходит»).
const Duration kVideoWatchInterval = Duration(seconds: 1);

/// Сколько счётчики кадров видео могут не расти, прежде чем считать, что
/// видео нет: своя камера → «Камера недоступна» (видео выключаем, звонок
/// продолжается без него), видео собеседника → заглушка «Видео собеседника
/// недоступно». Камера, занятая другим приложением (V4L2 эксклюзивен),
/// отдаёт трек без кадров — именно этот случай ловит таймаут.
const Duration kNoVideoFramesTimeout = Duration(seconds: 5);

/// Направление камеры: фронтальная (по умолчанию) —
/// `CallSnapshot.cameraFacing`.
const String kCameraUser = 'user';

/// Направление камеры: тыловая (после `switchCamera`, Android).
const String kCameraEnvironment = 'environment';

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
    this.videoCall = false,
    this.videoEnabled = false,
    this.cameraFacing = kCameraUser,
    this.localVideoActive = false,
    this.remoteVideoActive = false,
    this.localVideoBlocked = false,
    this.remoteVideoBlocked = false,
    this.connectionPath,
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

  /// Тип звонка: `true` — видеозвонок (видео-раскладка и кнопки в UI).
  /// Тумблер камеры ([videoEnabled]) его не меняет; сбрасывается в `false`
  /// только при деградации звонка до аудио (собеседник принял без видео или
  /// камера недоступна).
  final bool videoCall;

  /// Камера включена (кнопка «Камера»); имеет смысл только при [videoCall].
  final bool videoEnabled;

  /// Направление камеры: [kCameraUser] или [kCameraEnvironment] (Android).
  final String cameraFacing;

  /// Локальный видео-трек захвачен — есть превью камеры.
  final bool localVideoActive;

  /// Удалённый видео-трек получен — есть видео собеседника.
  final bool remoteVideoActive;

  /// Своя камера не даёт кадров (занята/сломана): видео выключено
  /// ([videoEnabled] = false), звонок продолжается, в UI — уведомление
  /// «Камера недоступна». Тип звонка ([videoCall]) не меняется.
  final bool localVideoBlocked;

  /// Видео собеседника не приходит (кадры не декодируются): в UI заглушка и
  /// уведомление «Видео собеседника недоступно», звонок продолжается.
  final bool remoteVideoBlocked;

  /// Путь медиа звонка (P2P или через TURN-релей) — определяется по
  /// `getStats()` после входа в `connected`; null — ещё неизвестен.
  final CallConnectionPath? connectionPath;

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
      other.speakerOn == speakerOn &&
      other.videoCall == videoCall &&
      other.videoEnabled == videoEnabled &&
      other.cameraFacing == cameraFacing &&
      other.localVideoActive == localVideoActive &&
      other.remoteVideoActive == remoteVideoActive &&
      other.localVideoBlocked == localVideoBlocked &&
      other.remoteVideoBlocked == remoteVideoBlocked &&
      other.connectionPath == connectionPath;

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
    videoCall,
    videoEnabled,
    cameraFacing,
    localVideoActive,
    remoteVideoActive,
    localVideoBlocked,
    remoteVideoBlocked,
    connectionPath,
  );

  @override
  String toString() =>
      'CallSnapshot($state, call=$callId, peer=$peerId, '
      'incoming=$incoming, reason=$endReason, muted=$muted, '
      'speaker=$speakerOn, video=$videoCall/$videoEnabled/$cameraFacing, '
      'videoActive=$localVideoActive/$remoteVideoActive, '
      'videoBlocked=$localVideoBlocked/$remoteVideoBlocked, '
      'path=${connectionPath?.label})';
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
/// Статистика только по звуку: отчёты видео (`kind == 'video'`) пропускаем,
/// а `inbound-rtp`/`outbound-rtp` без `kind`/`mediaType` считаем звуком. По
/// выбранной `candidate-pair` видно, идёт ли соединение напрямую
/// (host/srflx) или через TURN (relay).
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

/// Снимок WebRTC-статистики видео звонка: сколько кадров реально ушло в сеть
/// (своя камера) и сколько декодировано (видео собеседника). Источник —
/// `getStats()` (`outbound-rtp`/`inbound-rtp` с `kind == 'video'`).
///
/// Нужен для детекта «видео нет» ([CallService.noVideoFramesTimeout]): камера,
/// занятая другим приложением, отдаёт трек без кадров — счётчики стоят.
class CallVideoStats {
  const CallVideoStats({
    this.framesSent,
    this.framesEncoded,
    this.framesReceived,
    this.framesDecoded,
    this.bytesSent = 0,
    this.bytesReceived = 0,
  });

  /// Кадры своего видео: отправлено / закодировано. Платформы отдают разный
  /// набор счётчиков; null — счётчика нет.
  final int? framesSent;
  final int? framesEncoded;

  /// Кадры видео собеседника: получено / декодировано; null — счётчика нет.
  final int? framesReceived;
  final int? framesDecoded;

  /// Байты видео — фолбэк для платформ, которые не считают кадры.
  final int bytesSent;
  final int bytesReceived;

  /// Метрика «своё видео идёт»: кадры, а если платформа их не считает — байты.
  /// Растёт, пока камера даёт картинку; стоит на месте — кадров нет.
  int get outboundProgress => _maxOf(framesSent, framesEncoded) ?? bytesSent;

  /// Метрика «видео собеседника идёт»: кадры, иначе — байты.
  int get inboundProgress =>
      _maxOf(framesReceived, framesDecoded) ?? bytesReceived;

  @override
  String toString() =>
      'CallVideoStats(out(frames=${framesSent ?? framesEncoded ?? '-'} '
      'bytes=$bytesSent) in(frames=${framesReceived ?? framesDecoded ?? '-'} '
      'bytes=$bytesReceived))';
}

/// Максимум из двух необязательных счётчиков (null — счётчика нет).
int? _maxOf(int? a, int? b) {
  if (a == null) return b;
  if (b == null) return a;
  return a >= b ? a : b;
}

/// Разбор отчётов `getStats()` в [CallVideoStats] (только видео: аудио-отчёты
/// пропускаем). null — видео-отчётов нет (аудиозвонок или соединение ещё не
/// поднято).
CallVideoStats? parseVideoStats(Iterable<webrtc.StatsReport> reports) {
  num? framesSent, framesEncoded, framesReceived, framesDecoded;
  num? bytesSent, bytesReceived;
  var seen = false;
  for (final r in reports) {
    final v = r.values;
    if (!_isVideoReport(v)) continue;
    if (r.type == 'outbound-rtp') {
      seen = true;
      framesSent = _num(v['framesSent']) ?? framesSent;
      framesEncoded = _num(v['framesEncoded']) ?? framesEncoded;
      bytesSent = _num(v['bytesSent']) ?? bytesSent;
    } else if (r.type == 'inbound-rtp') {
      seen = true;
      framesReceived = _num(v['framesReceived']) ?? framesReceived;
      framesDecoded = _num(v['framesDecoded']) ?? framesDecoded;
      bytesReceived = _num(v['bytesReceived']) ?? bytesReceived;
    }
  }
  if (!seen) return null;
  return CallVideoStats(
    framesSent: framesSent?.toInt(),
    framesEncoded: framesEncoded?.toInt(),
    framesReceived: framesReceived?.toInt(),
    framesDecoded: framesDecoded?.toInt(),
    bytesSent: (bytesSent ?? 0).toInt(),
    bytesReceived: (bytesReceived ?? 0).toInt(),
  );
}

/// Видео-отчёт ли это (`kind`/`mediaType == 'video'`).
bool _isVideoReport(Map<dynamic, dynamic> values) {
  final kind = values['kind'] ?? values['mediaType'];
  return kind == 'video';
}

/// Путь медиа активного звонка по выбранной паре ICE-кандидатов: напрямую
/// (P2P) или через TURN-релей (`relay` хотя бы с одной стороны).
class CallConnectionPath {
  const CallConnectionPath({required this.localType, required this.remoteType});

  /// Тип локального кандидата выбранной пары: `host`, `srflx`, `prflx`, `relay`.
  final String localType;

  /// Тип удалённого кандидата выбранной пары.
  final String remoteType;

  /// Трафик идёт через TURN-релей (хотя бы один конец — `relay`).
  bool get isRelay => localType == 'relay' || remoteType == 'relay';

  /// Соединение напрямую (ни одного `relay`).
  bool get isP2P => !isRelay;

  /// Короткая метка для UI/иконки: `P2P` или `Relay`.
  String get kind => isRelay ? 'Relay' : 'P2P';

  /// Строка для лога и UI: `P2P (srflx↔srflx)`, `Relay (relay↔srflx)`.
  String get label => '$kind ($localType↔$remoteType)';

  @override
  bool operator ==(Object other) =>
      other is CallConnectionPath &&
      other.localType == localType &&
      other.remoteType == remoteType;

  @override
  int get hashCode => Object.hash(localType, remoteType);

  @override
  String toString() => 'CallConnectionPath($label)';
}

/// Разбор `getStats()` в [CallConnectionPath] — путь медиа (P2P или Relay).
///
/// Берём именно ВЫБРАННУЮ пару (`selected == true`): невыбранные пары тоже
/// бывают `succeeded`/`nominated`, но трафик через них не идёт. Если
/// платформа `selected` не отдаёт (libwebrtc), фолбэк — пара со
/// `state == 'succeeded'` и известным `currentRoundTripTime` (RTT считается
/// только по рабочей паре). По `localCandidateId`/`remoteCandidateId` ищем
/// типы кандидатов (`host`/`srflx`/`prflx`/`relay`).
/// null — выбранной пары ещё нет или типы кандидатов не пришли.
CallConnectionPath? parseConnectionPath(Iterable<webrtc.StatsReport> reports) {
  // Типы кандидатов: в libwebrtc — local-candidate/remote-candidate,
  // в браузерном API — candidate.
  final candidateTypes = <String, String>{};
  final pairs = <Map<dynamic, dynamic>>[];
  for (final r in reports) {
    if (r.type == 'candidate' ||
        r.type == 'local-candidate' ||
        r.type == 'remote-candidate') {
      final t = r.values['candidateType'];
      if (t is String) candidateTypes[r.id] = t;
    } else if (r.type == 'candidate-pair') {
      pairs.add(r.values);
    }
  }

  CallConnectionPath? fromPair(Map<dynamic, dynamic> v) {
    final local = candidateTypes[v['localCandidateId']];
    final remote = candidateTypes[v['remoteCandidateId']];
    if (local == null || remote == null) return null;
    return CallConnectionPath(localType: local, remoteType: remote);
  }

  // 1. Явно выбранная пара — только она несёт медиа.
  for (final v in pairs) {
    if (v['selected'] == true) {
      final path = fromPair(v);
      if (path != null) return path;
    }
  }
  // 2. Фолбэк для платформ без флага `selected`: succeeded + есть RTT.
  for (final v in pairs) {
    if (v['state'] == 'succeeded' && v['currentRoundTripTime'] != null) {
      final path = fromPair(v);
      if (path != null) return path;
    }
  }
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

  /// Колбэк: пришёл удалённый видеотрек (видео собеседника готово к показу).
  void Function()? onRemoteVideo;

  /// Колбэк: состояние соединения: `connected`/`failed`/`closed`/...
  void Function(String state)? onConnectionState;

  /// Открывает микрофон (и камеру при [video]) и добавляет треки в peer
  /// connection. Порядок: разрешения → getUserMedia → PeerConnection.
  Future<void> startLocalMedia({bool video = false});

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

  /// Есть захваченный локальный видеотрек (превью камеры).
  bool get hasLocalVideoTrack => false;

  /// Направление камеры: [kCameraUser] или [kCameraEnvironment].
  String get cameraFacing => kCameraUser;

  /// Включает/выключает камеру (трек `enabled`, поток не пересоздаём).
  Future<void> setVideoEnabled(bool enabled) async {}

  /// Переключает камеру (Android); возвращает новое направление камеры.
  Future<String> switchCamera() async => cameraFacing;

  /// Рендерер локального превью камеры; null — видео не запускалось/фейк.
  webrtc.RTCVideoRenderer? get localRenderer => null;

  /// Рендерер видео собеседника; null — видеотрек не приходил/фейк.
  webrtc.RTCVideoRenderer? get remoteRenderer => null;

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

  /// Путь медиа (`getStats()`) — напрямую (P2P) или через TURN-релей.
  /// null — соединения нет, выбранной пары ещё нет или платформа
  /// статистику не отдала; ошибки платформы наружу не выпускаем.
  Future<CallConnectionPath?> connectionPath();

  /// Счётчики кадров видео (`getStats()`) — для детекта «видео реально нет»
  /// (`CallService.noVideoFramesTimeout`). null — соединения нет, видео-отчётов
  /// нет или платформа статистику не отдала; ошибки платформы наружу не
  /// выпускаем.
  Future<CallVideoStats?> videoStats();
}

/// Реализация [CallRtc] поверх flutter_webrtc.
class FlutterCallRtc implements CallRtc {
  FlutterCallRtc(this._configuration);

  /// Конфигурация RTCPeerConnection (iceServers + политика ICE) — см.
  /// [buildIceConfiguration].
  final Map<String, dynamic> _configuration;

  webrtc.RTCPeerConnection? _pc;
  webrtc.MediaStream? _local;

  /// Рендереры видео: превью камеры и видео собеседника. Создаём лениво
  /// (только когда видео реально запущено), в `close()` освобождаем.
  webrtc.RTCVideoRenderer? _localRenderer;
  webrtc.RTCVideoRenderer? _remoteRenderer;

  /// Камера включена (трек `enabled`); выключается кнопкой «Камера».
  bool _videoEnabled = false;

  /// Направление камеры: [kCameraUser] / [kCameraEnvironment].
  String _cameraFacing = kCameraUser;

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
  void Function()? onRemoteVideo;

  @override
  void Function(String state)? onConnectionState;

  @override
  bool get hasLocalVideoTrack => _local?.getVideoTracks().isNotEmpty ?? false;

  @override
  String get cameraFacing => _cameraFacing;

  @override
  webrtc.RTCVideoRenderer? get localRenderer => _localRenderer;

  @override
  webrtc.RTCVideoRenderer? get remoteRenderer => _remoteRenderer;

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
      if (event.track.kind == 'video') {
        // Видео собеседника: привязываем поток к удалённому рендереру.
        unawaited(_attachRemoteVideo(streams.first));
        onRemoteVideo?.call();
        return;
      }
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

  /// Рендерер локального превью или видео собеседника: создаём и инициализируем
  /// один раз за звонок.
  Future<webrtc.RTCVideoRenderer> _ensureRenderer({
    required bool remote,
  }) async {
    final existing = remote ? _remoteRenderer : _localRenderer;
    if (existing != null) return existing;
    final renderer = webrtc.RTCVideoRenderer();
    await renderer.initialize();
    if (remote) {
      _remoteRenderer = renderer;
    } else {
      _localRenderer = renderer;
    }
    return renderer;
  }

  /// Пришёл видеотрек собеседника — показываем поток на удалённом рендерере.
  Future<void> _attachRemoteVideo(webrtc.MediaStream stream) async {
    try {
      final renderer = await _ensureRenderer(remote: true);
      renderer.srcObject = stream;
    } catch (_) {
      // Платформа не смогла создать рендерер — остаётся только звук.
    }
  }

  @override
  Future<void> startLocalMedia({bool video = false}) async {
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
    // Видео запрашиваем только для видеозвонка: камера — дополнительный
    // трек в том же потоке, звук тот же.
    final stream = await webrtc.navigator.mediaDevices.getUserMedia(
      <String, dynamic>{'audio': true, 'video': video},
    );
    _local = stream;
    _cameraFacing = kCameraUser;
    // Микрофон открыт — закрепляем аудио-менеджер ещё раз (до и после PC).
    await _pinAudio();
    final pc = await _ensurePc();
    for (final track in stream.getAudioTracks()) {
      await pc.addTrack(track, stream);
    }
    final videoTracks = stream.getVideoTracks();
    for (final track in videoTracks) {
      await pc.addTrack(track, stream);
    }
    _videoEnabled = video && videoTracks.isNotEmpty;
    if (_videoEnabled) {
      // Превью своего видео — на локальный рендерер.
      try {
        final renderer = await _ensureRenderer(remote: false);
        renderer.srcObject = stream;
      } catch (_) {
        // Платформа не смогла создать рендерер — остаётся только звук.
      }
    }
    await _pinAudio();
  }

  @override
  Future<void> setVideoEnabled(bool enabled) async {
    _videoEnabled = enabled;
    final local = _local;
    if (local == null) return;
    // Только видеотреки: `enabled=false` прекращает отправку кадров, поток и
    // микрофон не трогаем.
    for (final track in local.getVideoTracks()) {
      try {
        track.enabled = enabled;
      } catch (_) {}
    }
  }

  @override
  Future<String> switchCamera() async {
    // Переключение камеры есть только на Android (Helper.switchCamera).
    if (!SystemNotifications.isAndroid) return _cameraFacing;
    final local = _local;
    if (local == null) return _cameraFacing;
    final tracks = local.getVideoTracks();
    if (tracks.isEmpty) return _cameraFacing;
    try {
      final ok = await webrtc.Helper.switchCamera(tracks.first);
      if (ok) {
        _cameraFacing = _cameraFacing == kCameraUser
            ? kCameraEnvironment
            : kCameraUser;
      }
    } catch (_) {
      // Платформа не смогла переключить — направление остаётся прежним.
    }
    return _cameraFacing;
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
  Future<CallConnectionPath?> connectionPath() async {
    final pc = _pc;
    if (pc == null) return null;
    try {
      final reports = await pc.getStats();
      return parseConnectionPath(reports);
    } catch (_) {
      // Платформа не умеет getStats — путь медиа просто неизвестен.
      return null;
    }
  }

  @override
  Future<CallVideoStats?> videoStats() async {
    final pc = _pc;
    if (pc == null) return null;
    try {
      final reports = await pc.getStats();
      return parseVideoStats(reports);
    } catch (_) {
      // Платформа не умеет getStats — судить о кадрах не можем (детект
      // «видео нет» просто молчит).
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
    _videoEnabled = false;
    _cameraFacing = kCameraUser;
    // Рендереры видео освобождаем до dispose потока: иначе текстура держит
    // ссылку на уже удалённый поток.
    for (final renderer in <webrtc.RTCVideoRenderer?>[
      _localRenderer,
      _remoteRenderer,
    ]) {
      if (renderer == null) continue;
      try {
        renderer.srcObject = null;
      } catch (_) {}
      try {
        await renderer.dispose();
      } catch (_) {}
    }
    _localRenderer = null;
    _remoteRenderer = null;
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
    this.connectionPathDelay = kConnectionPathDelay,
    this.videoWatchInterval = kVideoWatchInterval,
    this.noVideoFramesTimeout = kNoVideoFramesTimeout,
    this.onStats,
    this.hasHeadset,
  }) : _send = send,
       _createRtc = createRtc,
       _iceConfiguration = iceConfiguration;

  /// Таймаут ожидания ответа (calling/ringing) — 30 с, как на сервере.
  final Duration timeout;

  /// Таймаут ICE-соединения после answer (страховка от «зависшего» звонка).
  final Duration connectTimeout;

  /// Интервал опроса статистики звука (`getStats()`) в соединённом звонке.
  final Duration statsInterval;

  /// Задержка определения пути медиа (P2P/Relay) после входа в `connected`.
  final Duration connectionPathDelay;

  /// Интервал опроса счётчиков кадров видео (детект «видео нет»); в тестах
  /// уменьшается, как и [connectionPathDelay].
  final Duration videoWatchInterval;

  /// Сколько счётчики кадров видео могут не расти, прежде чем считать, что
  /// видео нет: своя камера → [CallSnapshot.localVideoBlocked], видео
  /// собеседника → [CallSnapshot.remoteVideoBlocked].
  final Duration noVideoFramesTimeout;

  /// Колбэк диагностики звука: строка `[call][stats] ...` раз в
  /// [statsInterval], пока звонок в `connected`. Задаётся только в
  /// debug-сборке (`kDebugMode`); null — статистику не опрашиваем вовсе.
  final void Function(String line)? onStats;

  /// Подключены ли наушники/внешний маршрут вывода (Bluetooth и т.п.) —
  /// спрашиваем перед тем, как включить громкую связь по умолчанию в
  /// видеозвонке: наушники есть — маршрут не перебиваем. `null` или ошибка —
  /// считаем, что наушников нет (безопасный дефолт для видео: громкая связь).
  final Future<bool> Function()? hasHeadset;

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
  bool _videoCall = false;

  /// Для какого звонка дефолт громкой связи (видеозвонок) уже решён —
  /// дедупликация: повторно не форсим, ручное выключение не перебиваем.
  String? _speakerDefaultCallId;

  /// Пользователь трогал кнопку «Динамик» в этом звонке — его выбор важнее
  /// дефолта (громкую связь больше не форсим).
  bool _speakerManual = false;

  /// Громкая связь включена нами (дефолт видеозвонка), а не пользователем —
  /// при деградации видео до аудио возвращаем её в false.
  bool _speakerAuto = false;
  bool _videoEnabled = false;
  String _cameraFacing = kCameraUser;
  bool _localVideoActive = false;
  bool _remoteVideoActive = false;
  bool _localVideoBlocked = false;
  bool _remoteVideoBlocked = false;

  /// Путь медиа (P2P/Relay) активного звонка; null — ещё не определён
  /// (или звонка нет).
  CallConnectionPath? _connectionPath;

  /// SDP входящего offer — до принятия соединение и микрофон не поднимаем.
  String? _pendingOfferSdp;

  /// Входящий offer просит видео (`video: true`) — запоминаем до принятия.
  bool _pendingOfferVideo = false;

  CallRtc? _rtc;
  webrtc.MediaStream? _remoteStream;
  Timer? _timeoutTimer;
  Timer? _connectTimer;

  /// Таймер опроса статистики звука (только в `connected` и только когда
  /// задан [onStats]).
  Timer? _statsTimer;

  /// Таймер однократного определения пути медиа после входа в `connected`.
  Timer? _pathTimer;

  /// Таймер детекта «видео нет» (опрос счётчиков кадров видео).
  Timer? _videoWatchTimer;

  /// Последние увиденные метрики кадров: своё видео и видео собеседника.
  int _ownVideoProgress = 0;
  int _remoteVideoProgress = 0;

  /// Когда метрики кадров последний раз росли (или детект перезапускался).
  DateTime? _ownVideoProgressAt;
  DateTime? _remoteVideoProgressAt;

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

  /// Направление камеры видеозвонка: `user` (фронтальная) или
  /// `environment` (тыловая, после [switchCamera] на Android).
  String get cameraFacing => _cameraFacing;

  /// Путь медиа активного звонка (P2P/Relay); null — ещё не определён.
  CallConnectionPath? get connectionPath => _connectionPath;

  /// Своя камера не даёт кадров: видео выключено, звонок продолжается.
  bool get localVideoBlocked => _localVideoBlocked;

  /// Видео собеседника не приходит (в UI — заглушка и уведомление).
  bool get remoteVideoBlocked => _remoteVideoBlocked;

  /// Рендерер локального превью камеры (для `RTCVideoView` в UI); null —
  /// видео не запускалось.
  webrtc.RTCVideoRenderer? get localRenderer => _rtc?.localRenderer;

  /// Рендерер видео собеседника (для `RTCVideoView` в UI); null — видеотрек
  /// ещё не приходил.
  webrtc.RTCVideoRenderer? get remoteRenderer => _rtc?.remoteRenderer;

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
    videoCall: _videoCall,
    videoEnabled: _videoEnabled,
    cameraFacing: _cameraFacing,
    localVideoActive: _localVideoActive,
    remoteVideoActive: _remoteVideoActive,
    localVideoBlocked: _localVideoBlocked,
    remoteVideoBlocked: _remoteVideoBlocked,
    connectionPath: _connectionPath,
  );

  /// Звонок идёт: вызов, входящий ringing или уже соединён.
  bool get _isBusy =>
      _state == CallState.calling ||
      _state == CallState.ringing ||
      _state == CallState.connected;

  /// Начать исходящий звонок: микрофон (+ камера при [video]) → offer →
  /// `call_offer` (calling).
  Future<void> startCall(String to, {bool video = false}) async {
    // Второй звонок во время активного игнорируем (только 1:1, без удержания).
    if (_isBusy) return;
    _reset();
    _callId = _newCallId();
    _peerId = to;
    _incoming = false;
    _videoCall = video;
    _videoEnabled = video;
    _set(CallState.calling);
    _armTimeout();
    try {
      final rtc = _openRtc();
      await rtc.startLocalMedia(video: video);
      _cameraFacing = rtc.cameraFacing;
      _localVideoActive = rtc.hasLocalVideoTrack;
      if (video && !_localVideoActive) {
        // Камера не дала трек — звонок уходит как аудио (без флага video).
        _videoCall = false;
        _videoEnabled = false;
        _emit();
      }
      // Видеозвонок: громкая связь по умолчанию (если нет наушников) — уже
      // на этапе набора (`calling`), чтобы превью камеры шло со звуком.
      await _applyVideoSpeakerDefault();
      // Аудио-менеджер мог быть отпущен прошлым звонком — закрепляем.
      await rtc.pinAudio();
      final sdp = await rtc.createOffer();
      await rtc.setLocalDescription(sdp, 'offer');
      _send(<String, dynamic>{
        'type': 'call_offer',
        'call_id': _callId,
        'to': to,
        'sdp': sdp,
        if (_videoCall) 'video': true,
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
    _pendingOfferVideo = frame['video'] == true;
    _videoCall = _pendingOfferVideo;
    _set(CallState.ringing);
    _armTimeout();
  }

  /// Принять входящий звонок: setRemoteDescription → answer → `call_answer`.
  ///
  /// [sdp] — SDP из `call_offer`; без аргумента берётся сохранённый в
  /// [handleIncomingOffer]. Видео включается, если offer пришёл с
  /// `video: true`; камера недоступна — звонок принимается как аудио.
  Future<void> handleOffer([String? sdp]) async {
    final offerSdp = sdp ?? _pendingOfferSdp;
    final callId = _callId;
    if (_state != CallState.ringing || offerSdp == null || callId == null) {
      return;
    }
    _cancelTimeout();
    final wantVideo = _pendingOfferVideo;
    var videoActive = wantVideo;
    try {
      final rtc = _openRtc();
      if (wantVideo) {
        try {
          await rtc.startLocalMedia(video: true);
        } catch (_) {
          // Камера недоступна (нет разрешения/устройства) — принимаем как
          // аудио: поток без видео, answer уходит без флага video.
          videoActive = false;
          await rtc.startLocalMedia();
        }
      } else {
        await rtc.startLocalMedia();
      }
      // Камера могла не дать видеотрек — тогда звонок аудио.
      videoActive = videoActive && rtc.hasLocalVideoTrack;
      _videoCall = videoActive;
      _videoEnabled = videoActive;
      _cameraFacing = rtc.cameraFacing;
      _localVideoActive = rtc.hasLocalVideoTrack;
      _emit();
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
        if (_videoCall) 'video': true,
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
    // Собеседник принял звонок: `video: true` в answer — видео подтверждено,
    // без флага — видеозвонок деградирует до аудио.
    final peerVideo = frame['video'] == true;
    try {
      if (_videoCall && !peerVideo) {
        _videoCall = false;
        _videoEnabled = false;
        _emit();
        try {
          await rtc.setVideoEnabled(false);
        } catch (_) {}
        // Видео деградировало до аудио: если громкую связь включили мы сами
        // (дефолт видео), возвращаем её — аудиозвонок идёт «к уху».
        await _revertAutoSpeaker();
      }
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
    // Ручной выбор пользователя: дефолт видео больше не форсим, и при
    // деградации до аудио его выбор не перебиваем.
    _speakerManual = true;
    _speakerAuto = false;
    _speakerOn = enabled;
    _emit();
    final rtc = _rtc;
    if (rtc == null) return;
    try {
      await rtc.setSpeakerphoneOn(enabled);
    } catch (_) {}
  }

  /// Громкая связь по умолчанию для видеозвонка: включаем один раз на звонок,
  /// только если подключены наушники/Bluetooth —
  /// [hasHeadset] вернул false (или проверка недоступна) — и пользователь ещё
  /// не трогал кнопку «Динамик». Состояние [CallSnapshot.speakerOn] уходит в
  /// UI, маршрут применяет `CallRtc.setSpeakerphoneOn` (Android: через
  /// `pinCallAudio`/`AudioSwitchManager`).
  Future<void> _applyVideoSpeakerDefault() async {
    if (!_videoCall) return; // аудиозвонок — дефолт не трогаем
    final callId = _callId;
    if (callId == null) return;
    // По этому звонку уже решали (calling/connected/дедуп): ручное выключение
    // пользователем повторно не перебиваем.
    if (_speakerDefaultCallId == callId) return;
    _speakerDefaultCallId = callId;
    if (_speakerManual) return;
    var headset = false;
    try {
      headset = await hasHeadset?.call() ?? false;
    } catch (_) {
      // Проверка не удалась — безопасный дефолт для видео: громкая связь.
      headset = false;
    }
    if (headset) return; // наушники/BT — маршрут не перебиваем
    // Пока ждали ответ платформы, звонок мог завершиться/смениться, а
    // пользователь — успеть переключить «Динамик».
    if (_callId != callId || !_videoCall) return;
    if (_speakerManual || _speakerOn) return;
    _speakerOn = true;
    _speakerAuto = true;
    _emit();
    final rtc = _rtc;
    if (rtc == null) return;
    try {
      await rtc.setSpeakerphoneOn(true);
    } catch (_) {}
  }

  /// Видеозвонок деградировал до аудио: если громкую связь включили мы сами
  /// (дефолт видео), возвращаем её в false — аудиозвонок идёт «к уху».
  /// Ручной выбор пользователя не трогаем.
  Future<void> _revertAutoSpeaker() async {
    if (!_speakerAuto) return;
    _speakerAuto = false;
    if (!_speakerOn) return;
    _speakerOn = false;
    _emit();
    final rtc = _rtc;
    if (rtc == null) return;
    try {
      await rtc.setSpeakerphoneOn(false);
    } catch (_) {}
  }

  /// Кнопка «Камера»: включить/выключить видео-трек (звонок не завершается).
  /// Работает только в видеозвонке; тип звонка ([CallSnapshot.videoCall]) не
  /// меняется.
  Future<void> setVideoEnabled(bool enabled) async {
    if (!_isBusy || !_videoCall) return;
    _videoEnabled = enabled;
    if (enabled) {
      // Камеру включили заново (в т.ч. после «Камера недоступна»): снимаем
      // уведомление и даём детекту полный срок — пусть проверит, идут ли кадры.
      _localVideoBlocked = false;
      _ownVideoProgress = 0;
      _ownVideoProgressAt = DateTime.now();
    }
    _emit();
    final rtc = _rtc;
    if (rtc == null) return;
    try {
      await rtc.setVideoEnabled(enabled);
    } catch (_) {}
  }

  /// Кнопка «Переключить камеру» (Android): фронтальная ↔ тыловая.
  /// На остальных платформах — no-op (направление не меняется).
  Future<void> switchCamera() async {
    if (!_isBusy || !_videoCall || !_videoEnabled) return;
    final rtc = _rtc;
    if (rtc == null) return;
    try {
      final facing = await rtc.switchCamera();
      if (facing == _cameraFacing) return;
      _cameraFacing = facing;
      _emit();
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
    _speakerDefaultCallId = null;
    _speakerManual = false;
    _speakerAuto = false;
    _videoCall = false;
    _videoEnabled = false;
    _cameraFacing = kCameraUser;
    _localVideoActive = false;
    _remoteVideoActive = false;
    _localVideoBlocked = false;
    _remoteVideoBlocked = false;
    _connectionPath = null;
    _pendingOfferSdp = null;
    _pendingOfferVideo = false;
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
    _speakerDefaultCallId = null;
    _speakerManual = false;
    _speakerAuto = false;
    _videoCall = false;
    _videoEnabled = false;
    _cameraFacing = kCameraUser;
    _localVideoActive = false;
    _remoteVideoActive = false;
    _localVideoBlocked = false;
    _remoteVideoBlocked = false;
    _ownVideoProgress = 0;
    _remoteVideoProgress = 0;
    _ownVideoProgressAt = null;
    _remoteVideoProgressAt = null;
    _connectionPath = null;
    _pendingOfferSdp = null;
    _pendingOfferVideo = false;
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
    rtc.onRemoteVideo = _onRemoteVideo;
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
      // Видеозвонок: громкая связь по умолчанию, если нет наушников. Для
      // входящего это первый момент, когда звонок соединён (`ringing` не
      // трогаем — там рингтон); для исходящего дефолт уже применён в
      // `calling` — сработает дедупликация.
      unawaited(_applyVideoSpeakerDefault());
      // Диагностика звука: опрос getStats(), пока звонок соединён.
      _armStats();
      // Путь медиа (P2P/Relay): ICE-пара выбирается не мгновенно — спросим
      // getStats() с задержкой и покажем/залогируем результат.
      _armConnectionPath();
      // Детект «видео нет»: камера без кадров → выключаем своё видео, видео
      // собеседника без кадров → заглушка (звонок продолжается).
      _armVideoWatch();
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

  void _onRemoteVideo() {
    // Пришёл видеотрек собеседника — UI показывает удалённый рендерер.
    if (_remoteVideoActive) return;
    _remoteVideoActive = true;
    _emit();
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

  /// Запуск детекта «видео нет» (только для соединённого видеозвонка): раз в
  /// [videoWatchInterval] опрашиваем счётчики кадров видео.
  void _armVideoWatch() {
    _videoWatchTimer?.cancel();
    _videoWatchTimer = null;
    final now = DateTime.now();
    _ownVideoProgress = 0;
    _remoteVideoProgress = 0;
    _ownVideoProgressAt = now;
    _remoteVideoProgressAt = now;
    if (!_videoCall) return;
    _videoWatchTimer = Timer.periodic(videoWatchInterval, (_) {
      unawaited(_pollVideoStats());
    });
  }

  /// Один опрос счётчиков кадров видео: если они не растут дольше
  /// [noVideoFramesTimeout], своя камера считается недоступной (видео
  /// выключаем), а видео собеседника — отсутствующим (заглушка в UI).
  /// Звонок при этом не завершается.
  Future<void> _pollVideoStats() async {
    final rtc = _rtc;
    if (rtc == null || _state != CallState.connected) return;
    if (!_videoCall) {
      // Видеозвонок деградировал до аудио — детект больше не нужен.
      _videoWatchTimer?.cancel();
      _videoWatchTimer = null;
      return;
    }
    CallVideoStats? stats;
    try {
      stats = await rtc.videoStats();
    } catch (_) {
      stats = null;
    }
    // Пока ждали getStats(), звонок мог завершиться (или начаться новый).
    if (stats == null ||
        _state != CallState.connected ||
        !identical(rtc, _rtc)) {
      return;
    }
    final now = DateTime.now();

    // --- своя камера: кадры не растут → «Камера недоступна» ---
    if (_videoEnabled) {
      final progress = stats.outboundProgress;
      if (progress > _ownVideoProgress) {
        _ownVideoProgress = progress;
        _ownVideoProgressAt = now;
      } else if (now.difference(_ownVideoProgressAt ?? now) >=
          noVideoFramesTimeout) {
        await _blockLocalVideo(rtc);
        return; // снимок уже отправлен, собеседника оценим на следующем опросе
      }
    } else {
      // Камера выключена кнопкой (или уже деградировали) — не судим.
      _ownVideoProgressAt = now;
    }

    // --- видео собеседника: кадры не растут → «Видео собеседника
    // недоступно» ---
    if (_remoteVideoActive || _remoteVideoBlocked) {
      final progress = stats.inboundProgress;
      if (progress > _remoteVideoProgress) {
        _remoteVideoProgress = progress;
        _remoteVideoProgressAt = now;
        if (_remoteVideoBlocked) {
          // Кадры снова пошли — возвращаем видео собеседника.
          _remoteVideoBlocked = false;
          _remoteVideoActive = true;
          _emit();
        }
      } else if (!_remoteVideoBlocked &&
          now.difference(_remoteVideoProgressAt ?? now) >=
              noVideoFramesTimeout) {
        _remoteVideoBlocked = true;
        _remoteVideoActive = false;
        _remoteVideoProgressAt = now;
        _emit();
        onStats?.call(
          '[call][video] call=$_callId видео собеседника не приходит '
          '(${noVideoFramesTimeout.inSeconds} с без кадров) — заглушка',
        );
      }
    } else {
      // Видеотрек собеседника ещё не приходил — заглушка и так показана.
      _remoteVideoProgressAt = now;
    }
  }

  /// Своя камера не даёт кадров: выключаем своё видео и продолжаем звонок
  /// (тип звонка не меняем — собеседник может присылать видео), в UI —
  /// уведомление «Камера недоступна».
  Future<void> _blockLocalVideo(CallRtc rtc) async {
    _localVideoBlocked = true;
    _videoEnabled = false;
    _localVideoActive = false;
    _ownVideoProgressAt = DateTime.now();
    _emit();
    onStats?.call(
      '[call][video] call=$_callId своя камера не даёт кадров '
      '(${noVideoFramesTimeout.inSeconds} с) — видео выключено, '
      'звонок продолжается',
    );
    try {
      await rtc.setVideoEnabled(false);
    } catch (_) {
      // Платформа не дала выключить трек — в снимке видео уже выключено.
    }
  }

  void _cancelTimers() {
    _cancelTimeout();
    _connectTimer?.cancel();
    _connectTimer = null;
    _statsTimer?.cancel();
    _statsTimer = null;
    _pathTimer?.cancel();
    _pathTimer = null;
    _videoWatchTimer?.cancel();
    _videoWatchTimer = null;
  }

  /// Путь медиа активного звонка (`getStats()`): напрямую (P2P) или через
  /// TURN-релей. Строка вида `P2P (srflx↔srflx)` / `Relay (relay↔srflx)`;
  /// null — звонок не соединён, выбранной пары ещё нет или платформа
  /// статистику не отдала. Найденный путь попадает в снимок (`CallSnapshot`).
  Future<String?> getConnectionPath() async =>
      (await _probeConnectionPath())?.label;

  /// Через [connectionPathDelay] после входа в `connected` — определить путь
  /// медиа (ICE-пара выбирается не мгновенно) и записать его в лог.
  void _armConnectionPath() {
    _pathTimer?.cancel();
    _pathTimer = Timer(connectionPathDelay, () {
      _pathTimer = null;
      unawaited(_logConnectionPath());
    });
  }

  /// Опрос `getStats()` за путём медиа; результат — в снимок и в лог [onStats].
  Future<void> _logConnectionPath() async {
    final path = await _probeConnectionPath();
    final log = onStats;
    if (log == null) return;
    log('[call][path] call=$_callId ${path?.label ?? 'неизвестно'}');
  }

  /// Один опрос пути медиа. null — нет соединения/данных или ошибка
  /// платформы (звонок при этом не роняем).
  Future<CallConnectionPath?> _probeConnectionPath() async {
    final rtc = _rtc;
    if (rtc == null || _state != CallState.connected) return null;
    CallConnectionPath? path;
    try {
      path = await rtc.connectionPath();
    } catch (_) {
      path = null;
    }
    // Пока ждали getStats(), звонок мог завершиться (или начаться новый) —
    // тогда результат уже не актуален и снимок не трогаем.
    if (_state != CallState.connected || !identical(rtc, _rtc)) return path;
    if (path != _connectionPath) {
      _connectionPath = path;
      _emit();
    }
    return path;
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
    _speakerDefaultCallId = null;
    _speakerManual = false;
    _speakerAuto = false;
    // Путь медиа относился к завершённому соединению.
    _connectionPath = null;
    // Видео тоже относилось к завершённому соединению: рендереры освобождены
    // в close(), камера выключена — снимок не должен показывать видеослои.
    _videoCall = false;
    _videoEnabled = false;
    _cameraFacing = kCameraUser;
    _localVideoActive = false;
    _remoteVideoActive = false;
    _localVideoBlocked = false;
    _remoteVideoBlocked = false;
    _ownVideoProgress = 0;
    _remoteVideoProgress = 0;
    _ownVideoProgressAt = null;
    _remoteVideoProgressAt = null;
    _pendingOfferVideo = false;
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
