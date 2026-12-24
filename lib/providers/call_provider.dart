import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/call_service.dart';
import '../services/server_config.dart';
import '../services/system_notifications.dart';
import 'auth_provider.dart';
import 'data_providers.dart';
import 'notifications_provider.dart';
import 'presence_provider.dart';
import 'profiles_provider.dart';
import 'server_config_provider.dart';

/// URL ICE-серверов (STUN/TURN) из `auth_ok.ice_servers` (PROTOCOL.md §4.2).
///
/// Сервер присылает адреса без credentials; TURN-логин/пароль клиент
/// подставляет сам (`clientId` + bearer-токен). Обновляется при каждом входе,
/// поэтому хранится в памяти, а не в prefs.
class IceServersNotifier extends Notifier<List<String>> {
  @override
  List<String> build() => const <String>[];

  void set(List<String> urls) {
    state = List<String>.unmodifiable(urls);
  }

  void clear() {
    if (state.isEmpty) return;
    state = const <String>[];
  }
}

final iceServersProvider = NotifierProvider<IceServersNotifier, List<String>>(
  IceServersNotifier.new,
);

/// Звонки 1-на-1: связывает [CallService] с WebSocket (PROTOCOL.md §4.13).
///
/// Состояние для UI — [CallSnapshot] (`ref.watch(callProvider)`). Входящие
/// `call_*` кадры маршрутизируются в сервис; остальные типы игнорируются.
class CallNotifier extends Notifier<CallSnapshot> {
  CallService? _service;
  StreamSubscription<Map<String, dynamic>>? _framesSub;
  StreamSubscription<bool>? _connSub;

  @override
  CallSnapshot build() {
    final ws = ref.read(wsClientProvider);
    _framesSub = ws.frames.listen(_onFrame);
    // Обрыв связи рвёт звонок: медиа через WebSocket не идёт, а signaling
    // без сокета невозможен. Сервер сам пришлёт собеседнику `call_end error`.
    _connSub = ws.connected.listen((ok) {
      if (!ok) unawaited(_service?.handleDisconnected());
    });
    // Звонок должен обрабатываться и без открытого экрана чата.
    ref.keepAlive();
    ref.onDispose(() {
      _framesSub?.cancel();
      _connSub?.cancel();
      unawaited(_service?.dispose());
      _service = null;
    });
    return CallSnapshot.idle;
  }

  /// Сервис создаётся лениво (первый звонок или первый `call_*` кадр).
  CallService get _svc {
    final existing = _service;
    if (existing != null) return existing;
    final svc = CallService(
      send: (frame) => ref.read(wsClientProvider).send(frame),
      createRtc: (cfg) => FlutterCallRtc(cfg),
      iceConfiguration: _iceConfiguration,
    );
    svc.onChanged = _onSnapshot;
    _service = svc;
    return svc;
  }

  /// Новый снимок звонка: обновляем состояние UI и показываем/убираем
  /// системное уведомление о входящем звонке (Модуль 4).
  void _onSnapshot(CallSnapshot snap) {
    final prev = state;
    state = snap;
    if (snap.state == CallState.ringing && snap.incoming) {
      // Уведомление — только когда приложение не на переднем плане
      // (в приложении экран звонка и так виден поверх всех экранов).
      if (prev.state != CallState.ringing || prev.callId != snap.callId) {
        unawaited(_notifyIncoming(snap));
      }
      return;
    }
    // Звонок принят/отклонён/завершился/истёк — уведомление больше не нужно.
    final ringCallId = prev.callId;
    if (prev.state == CallState.ringing && ringCallId != null) {
      unawaited(SystemNotifications.cancelCall(ringCallId));
    }
  }

  /// Системное уведомление «Входящий звонок: X звонит».
  Future<void> _notifyIncoming(CallSnapshot snap) async {
    final callId = snap.callId;
    final peerId = snap.peerId;
    if (callId == null || peerId == null) return;
    if (!SystemNotifications.isSupported) return;
    if (!_isBackground()) return;
    final profiles = ref.read(profilesProvider).value;
    final name = profiles == null ? peerId : displayNameOf(profiles, peerId);
    await SystemNotifications.showCall(callId: callId, peerName: name);
  }

  /// Приложение в фоне / окно не в фокусе? Критерии те же, что для
  /// уведомлений о сообщениях (`notifications_provider`: Android —
  /// lifecycle `inactive`/`hidden`/`paused`, десктоп — `windowFocusedProvider`).
  bool _isBackground() {
    if (!ref.read(appForegroundProvider)) return true;
    if (SystemNotifications.isAndroid) {
      return WidgetsBinding.instance.lifecycleState ==
          AppLifecycleState.inactive;
    }
    return !ref.read(windowFocusedProvider);
  }

  /// Конфигурация RTCPeerConnection: URL из `auth_ok.ice_servers`, TURN
  /// credentials — текущий clientId и bearer-токен (инвариант 2).
  Map<String, dynamic> _iceConfiguration() {
    final cfg = ref.read(serverConfigProvider).value ?? ServerConfig.fallback;
    return buildIceConfiguration(
      urls: ref.read(iceServersProvider),
      clientId: ref.read(clientIdProvider) ?? '',
      token: ref.read(authTokenProvider) ?? '',
      fallbackHost: cfg.host,
      fallbackPort: kDefaultTurnPort,
    );
  }

  /// Начать исходящий звонок [peerId] (1:1, только голос).
  Future<void> startCall(String peerId) => _svc.startCall(peerId);

  /// Принять входящий звонок (кнопка «Принять»).
  Future<void> acceptCall() => _svc.acceptCall();

  /// Отклонить входящий звонок (кнопка «Отклонить»).
  Future<void> rejectCall() => _svc.rejectCall();

  /// Завершить/отменить текущий звонок (`hangup` или `error`).
  Future<void> endCall({String reason = 'hangup'}) =>
      _svc.endCall(reason: reason);

  /// Кнопка «Микрофон» в UI: выключить/включить захват голоса.
  /// Сервиса ещё нет (звонка не было) — не создаём его ради no-op.
  Future<void> setMicrophoneMuted(bool muted) async {
    final svc = _service;
    if (svc == null) return;
    await svc.setMicrophoneMuted(muted);
  }

  /// Кнопка «Динамик» в UI (Android/iOS): громкая связь вкл/выкл.
  Future<void> setSpeakerphoneOn(bool enabled) async {
    final svc = _service;
    if (svc == null) return;
    await svc.setSpeakerphoneOn(enabled);
  }

  /// Входящие signaling-кадры звонка; прочие типы игнорируем.
  void _onFrame(Map<String, dynamic> frame) {
    switch (frame['type'] as String?) {
      case 'call_offer':
        _svc.handleIncomingOffer(frame);
        break;
      case 'call_answer':
        unawaited(_svc.handleAnswer(frame));
        break;
      case 'call_ice':
        unawaited(_svc.handleIce(frame));
        break;
      case 'call_end':
        unawaited(_svc.handleEnd(frame));
        break;
      case 'call_reject':
        unawaited(_svc.handleReject(frame));
        break;
      default:
        break;
    }
  }
}

final callProvider = NotifierProvider<CallNotifier, CallSnapshot>(
  CallNotifier.new,
);
