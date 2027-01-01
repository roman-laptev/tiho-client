import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:shared_preferences/shared_preferences.dart';

import '../services/call_service.dart';
import '../services/call_sounds.dart';
import '../services/call_wake_lock.dart';
import '../services/server_config.dart';
import '../services/system_notifications.dart';
import 'auth_provider.dart';
import 'data_providers.dart';
import 'last_call_provider.dart';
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

const String _kCallSoundsKey = 'call_sounds';

/// Включены ли звуковые сигналы звонков (гудок при `calling`, рингтон при
/// `ringing`) — переключатель в настройках. На Android дополнительно действует
/// системный silent mode: его проверяет нативная сторона (`AudioManager`).
class CallSoundsEnabledNotifier extends Notifier<bool> {
  @override
  bool build() {
    // Асинхронная загрузка из prefs — обновит state после.
    _load();
    return true;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      state = prefs.getBool(_kCallSoundsKey) ?? true;
    } catch (_) {}
  }

  Future<void> set(bool enabled) async {
    state = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kCallSoundsKey, enabled);
    } catch (_) {}
  }
}

final callSoundsEnabledProvider =
    NotifierProvider<CallSoundsEnabledNotifier, bool>(
      CallSoundsEnabledNotifier.new,
    );

/// Плеер звуковых сигналов звонка: Android — канал `tiho/call`, Linux —
/// audioplayers, остальные платформы — no-op. В тестах подменяется фейком.
final callSoundPlayerProvider = Provider<CallSoundPlayer>(
  (ref) => PlatformCallSoundPlayer(),
);

/// Удержание экрана включённым во время видеозвонка (`wakelock_plus`).
/// В тестах подменяется фейком.
final callWakeLockProvider = Provider<CallWakeLock>(
  (ref) => PlatformCallWakeLock(),
);

/// Звонки 1-на-1: связывает [CallService] с WebSocket (PROTOCOL.md §4.13).
///
/// Состояние для UI — [CallSnapshot] (`ref.watch(callProvider)`). Входящие
/// `call_*` кадры маршрутизируются в сервис; остальные типы игнорируются.
class CallNotifier extends Notifier<CallSnapshot> {
  CallService? _service;
  StreamSubscription<Map<String, dynamic>>? _framesSub;
  StreamSubscription<bool>? _connSub;

  /// Какой сигнал звонка играет сейчас (null — тишина): дедупликация
  /// снимков (смена muted/speakerOn звук не перезапускает).
  CallSound? _sound;

  /// Плеер сигналов (создаётся лениво: пока снимков звонка не было, он не
  /// нужен).
  CallSoundPlayer? _soundPlayer;

  /// Android: держим ли сейчас датчик приближения (экран гаснет у уха) —
  /// дедупликация вызовов канала `tiho/call`.
  bool _proximityLock = false;

  /// Держим ли сейчас экран включённым (видеозвонок) — дедупликация вызовов
  /// [CallWakeLock].
  bool _wakeLockActive = false;

  /// Android: звонок идёт и приложение может показываться поверх экрана
  /// блокировки (звонок на локскрине) — дедупликация сброса флагов.
  bool _callLockScreen = false;

  /// Удержание экрана (создаётся лениво: без видеозвонка не нужен).
  CallWakeLock? _wakeLock;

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
    // Тумблер «Звуки звонков» могут переключить прямо во время звонка.
    ref.listen<bool>(
      callSoundsEnabledProvider,
      (_, __) => _syncCallSound(state),
    );
    ref.onDispose(() {
      _framesSub?.cancel();
      _connSub?.cancel();
      unawaited(_service?.dispose());
      _service = null;
      // Провайдер умирает (выход из аккаунта и т.п.) — активного звонка быть
      // не может, foreground service звонка тоже не нужен.
      unawaited(SystemNotifications.stopCallForeground());
      // Датчик приближения тоже отпускаем (на случай, если снимок `ended` не
      // успел прийти).
      _proximityLock = false;
      unawaited(SystemNotifications.disableProximityLock());
      // Экран больше не удерживаем (снимок `ended` мог не успеть прийти).
      _wakeLockActive = false;
      unawaited(_wakeLock?.disable());
      // Показ поверх экрана блокировки тоже снимаем (звонок не может идти
      // без провайдера).
      _callLockScreen = false;
      unawaited(SystemNotifications.clearCallLockScreen());
      final player = _soundPlayer;
      _soundPlayer = null;
      _sound = null;
      if (player != null) unawaited(player.dispose());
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
      // Диагностика звука (Linux↔Android): в debug-сборке раз в 2 с пишем
      // `[call][stats] ...` в консоль (flutter run / logcat).
      onStats: kDebugMode ? debugPrint : null,
      // Наушники/Bluetooth: видеозвонок включает громкую связь по умолчанию
      // только если их нет (канал `tiho/call`, см. SystemNotifications).
      hasHeadset: SystemNotifications.hasExternalAudioRoute,
    );
    svc.onChanged = _onSnapshot;
    _service = svc;
    return svc;
  }

  /// Новый снимок звонка: обновляем состояние UI, показываем/убираем
  /// системное уведомление о входящем звонке (Модуль 4), держим foreground
  /// service активного звонка (Модуль 5, Android) и звуковой сигнал
  /// (гудок/рингтон).
  void _onSnapshot(CallSnapshot snap) {
    final prev = state;
    state = snap;
    // Сигнал звонка: гудок при calling, рингтон при ringing, тишина в
    // connected/ended.
    _syncCallSound(snap);
    // Активный звонок: FGS типа microphone, пока идёт разговор.
    _syncCallForeground(prev, snap);
    // Датчик приближения: экран гаснет у уха, пока идёт разговор с телефона
    // (не на громкой связи и не в видеозвонке — инвариант 6).
    _syncProximityLock(snap);
    // Видеозвонок: экран не должен гаснуть по системному таймауту.
    _syncWakeLock(snap);
    // Звонок на заблокированном экране: после завершения звонка снимаем
    // показ приложения поверх keyguard.
    _syncCallLockScreen(snap);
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
    await SystemNotifications.showCall(
      callId: callId,
      peerName: name,
      // Видеозвонок: «Входящий видеозвонок» (docs/video/06, Модуль 4).
      video: snap.videoCall,
    );
  }

  /// Android: foreground service «Активный звонок» (тип `microphone`) живёт
  /// ровно столько, сколько длится соединение (`connected`). Поднимаем при
  /// входе в connected, опускаем при любом уходе из него (завершение, отбой,
  /// отказ, обрыв связи). На других платформах — no-op.
  void _syncCallForeground(CallSnapshot prev, CallSnapshot snap) {
    if (!SystemNotifications.isAndroid) return;
    final connected = snap.state == CallState.connected;
    final wasConnected = prev.state == CallState.connected;
    if (connected && (!wasConnected || prev.callId != snap.callId)) {
      unawaited(_startCallForeground(snap));
    } else if (!connected && wasConnected) {
      unawaited(SystemNotifications.stopCallForeground());
    }
  }

  /// Поднимает FGS активного звонка с именем собеседника в уведомлении
  /// («Активный звонок · X»).
  Future<void> _startCallForeground(CallSnapshot snap) async {
    final callId = snap.callId;
    if (callId == null) return;
    final peerId = snap.peerId;
    final profiles = ref.read(profilesProvider).value;
    final name = peerId == null || profiles == null
        ? ''
        : displayNameOf(profiles, peerId);
    await SystemNotifications.startCallForeground(
      callId: callId,
      peerName: name,
      // Видеозвонок: FGS-тип `camera|microphone` (docs/video/07, Модуль 5).
      video: snap.videoCall,
    );
  }

  /// Android: датчик приближения (`PROXIMITY_SCREEN_OFF_WAKE_LOCK`) держим,
  /// только пока идёт набор (`calling`) или звонок соединён (`connected`), не
  /// включена громкая связь и это не видеозвонок (инвариант 6: в видеозвонке
  /// пользователь смотрит на экран — гасить его нельзя). Телефон у уха —
  /// экран гаснет; убрали от уха — возвращается. Во входящем (`ringing`)
  /// датчик НЕ берём: экран должен оставаться активным, чтобы было видно, кто
  /// звонит, и можно было нажать «Принять»/«Отклонить». Наушники/Bluetooth
  /// нативная сторона проверяет сама (`TihoProximityLock`), поэтому здесь
  /// достаточно состояния снимка.
  void _syncProximityLock(CallSnapshot snap) {
    if (!SystemNotifications.isAndroid) return;
    final active =
        snap.state == CallState.calling || snap.state == CallState.connected;
    final want = active && !snap.speakerOn && !snap.videoCall;
    if (want == _proximityLock) return;
    _proximityLock = want;
    if (want) {
      unawaited(SystemNotifications.enableProximityLock());
    } else {
      unawaited(SystemNotifications.disableProximityLock());
    }
  }

  /// Удержание экрана включённым: только для видеозвонка и только пока идёт
  /// набор (`calling`) или разговор (`connected`). Аудиозвонок экран не
  /// удерживает — гаснет по системному таймауту как обычно. Выключенная
  /// камера ([CallSnapshot.videoEnabled] = false) тип звонка не меняет:
  /// пользователь может смотреть на видео собеседника, поэтому удержание
  /// остаётся. Во входящем (`ringing`) не берём — как и датчик приближения:
  /// экран должен оставаться активным для «Принять»/«Отклонить». Повторные
  /// снимки (смена muted/динамика) удержание не дёргают.
  void _syncWakeLock(CallSnapshot snap) {
    final active =
        snap.state == CallState.calling || snap.state == CallState.connected;
    final want = active && snap.videoCall;
    if (want == _wakeLockActive) return;
    _wakeLockActive = want;
    final CallWakeLock lock = _wakeLock ?? ref.read(callWakeLockProvider);
    _wakeLock = lock;
    if (want) {
      unawaited(lock.enable());
    } else {
      unawaited(lock.disable());
    }
  }

  /// Android: звонок на заблокированном экране. Флаги «показывать поверх
  /// keyguard» ставит сама MainActivity, когда её поднимает полноэкранное
  /// уведомление о входящем звонке (или кнопка «Принять»); здесь только
  /// сбрасываем их, когда звонок завершился, — иначе приложение потом
  /// открывалось бы поверх экрана блокировки без разблокировки.
  void _syncCallLockScreen(CallSnapshot snap) {
    if (!SystemNotifications.isAndroid) return;
    final want =
        snap.state == CallState.ringing ||
        snap.state == CallState.calling ||
        snap.state == CallState.connected;
    if (want == _callLockScreen) return;
    _callLockScreen = want;
    if (!want) unawaited(SystemNotifications.clearCallLockScreen());
  }

  /// Звук по состоянию звонка: `calling` → гудок, `ringing` → рингтон,
  /// `connected`/`ended`/`idle` → тишина. Сравниваем с текущим сигналом,
  /// чтобы повторные снимки (смена muted/speakerOn) звук не перезапускали, а
  /// также чтобы учесть настройку «Звуки звонков».
  void _syncCallSound(CallSnapshot snap) {
    final wanted = switch (snap.state) {
      CallState.calling => CallSound.dial,
      CallState.ringing => snap.incoming ? CallSound.ring : null,
      _ => null,
    };
    final enabled = ref.read(callSoundsEnabledProvider);
    final desired = enabled ? wanted : null;
    if (desired == _sound) return;
    _sound = desired;
    final CallSoundPlayer player =
        _soundPlayer ?? ref.read(callSoundPlayerProvider);
    _soundPlayer = player;
    if (desired == null) {
      unawaited(player.stop());
    } else {
      unawaited(player.play(desired));
    }
  }

  /// Немедленно погасить сигнал (принятие входящего: рингтон не должен
  /// играть, пока поднимается соединение — состояние ещё `ringing`).
  void _stopSound() {
    if (_sound == null) return;
    _sound = null;
    final player = _soundPlayer;
    if (player != null) unawaited(player.stop());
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

  /// Рендерер локального превью камеры текущего звонка (для `RTCVideoView`);
  /// null — видеозвонка нет или превью ещё не создано.
  webrtc.RTCVideoRenderer? get localRenderer => _service?.localRenderer;

  /// Рендерер видео собеседника (для `RTCVideoView`); null — видеотрек ещё не
  /// приходил.
  webrtc.RTCVideoRenderer? get remoteRenderer => _service?.remoteRenderer;

  /// Начать исходящий звонок [peerId] (1:1): [video] — видеозвонок.
  Future<void> startCall(String peerId, {bool video = false}) {
    // Запоминаем тип звонка: его подставит быстрая кнопка в шапке чата
    // (глобально на устройстве, см. lastCallKindProvider).
    unawaited(
      ref
          .read(lastCallKindProvider.notifier)
          .set(video ? CallKind.video : CallKind.audio),
    );
    return _svc.startCall(peerId, video: video);
  }

  /// Принять входящий звонок (кнопка «Принять»). Рингтон глохнет сразу:
  /// состояние ещё `ringing`, пока не поднято соединение (`connected`).
  Future<void> acceptCall() {
    _stopSound();
    return _svc.acceptCall();
  }

  /// Отклонить входящий звонок (кнопка «Отклонить»); рингтон глохнет.
  Future<void> rejectCall() {
    _stopSound();
    return _svc.rejectCall();
  }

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

  /// Кнопка «Камера» в UI: включить/выключить видео-трек (звонок не рвётся).
  Future<void> setVideoEnabled(bool enabled) async {
    final svc = _service;
    if (svc == null) return;
    await svc.setVideoEnabled(enabled);
  }

  /// Кнопка «Переключить камеру» в UI (Android): фронтальная ↔ тыловая.
  Future<void> switchCamera() async {
    final svc = _service;
    if (svc == null) return;
    await svc.switchCamera();
  }

  /// Подать снимок в обработчик так, как это делает [CallService] — только
  /// для тестов (без WebSocket и WebRTC).
  @visibleForTesting
  void debugEmitSnapshot(CallSnapshot snap) => _onSnapshot(snap);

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
