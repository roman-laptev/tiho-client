import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;

import '../data/database.dart';
import '../providers/call_provider.dart';
import '../providers/profiles_provider.dart';
import '../services/call_service.dart';
import '../services/system_notifications.dart';
import 'user_avatar.dart';

/// Уведомление видеозвонка: своя камера не даёт кадров (занята/сломана) —
/// видео выключено, звонок продолжается без него.
const String kLocalVideoBlockedNotice =
    'Камера недоступна — звонок продолжается без вашего видео';

/// Уведомление видеозвонка: видео собеседника не приходит (кадры не
/// декодируются) — вместо него заглушка.
const String kRemoteVideoBlockedNotice = 'Видео собеседника недоступно';

/// Экран звонка поверх всего приложения (Модуль 4, docs/calls/06).
///
/// Монтируется в `MaterialApp.builder` как `Stack` поверх навигатора: так
/// входящий/активный звонок виден на любом экране (список чатов, чат,
/// настройки), а `callProvider` живёт независимо от открытых роутов.
///
/// Состояния [CallSnapshot.state]:
/// - [CallState.ringing] (входящий) — «Алиса звонит» + Принять/Отклонить;
/// - [CallState.calling] (исходящий) — имя + Отменить;
/// - [CallState.connected] — имя, таймер, Микрофон / Динамик / Завершить;
/// - [CallState.ended] — плашка с причиной на 1.5 с, затем скрывается.
///
/// Видеозвонок ([CallSnapshot.videoCall]): удалённое видео на весь экран,
/// своё — плавающим окном (перетаскивается, прилипает к углу), кнопки
/// «Камера» (панель) и «Переключить камеру» (Android, в углу превью).
class CallOverlay extends ConsumerWidget {
  const CallOverlay({super.key});

  /// Сколько держим плашку «Звонок завершён» после окончания звонка.
  static const Duration endedVisible = Duration(milliseconds: 1500);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final snapshot = ref.watch(callProvider);
    // Рендереры живут в сервисе звонка; снимок меняется при каждом их
    // появлении, поэтому чтение без watch даёт актуальные значения.
    final notifier = ref.read(callProvider.notifier);
    return _CallFrame(
      snapshot: snapshot,
      localRenderer: notifier.localRenderer,
      remoteRenderer: notifier.remoteRenderer,
    );
  }
}

/// Форматирует длительность звонка: `mm:ss` (или `h:mm:ss` с часа).
String formatCallDuration(Duration d) {
  final total = d.isNegative ? Duration.zero : d;
  final h = total.inHours;
  final m = total.inMinutes.remainder(60);
  final s = total.inSeconds.remainder(60);
  String two(int v) => v.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

/// Текст причины завершения звонка (для плашки [CallState.ended]).
String callEndReasonText(CallEndReason? reason) {
  switch (reason) {
    case CallEndReason.reject:
      return 'Звонок отклонён';
    case CallEndReason.timeout:
      return 'Нет ответа';
    case CallEndReason.offline:
      return 'Собеседник не в сети';
    case CallEndReason.error:
      return 'Звонок прерван';
    case CallEndReason.hangup:
    case null:
      return 'Звонок завершён';
  }
}

/// Имя собеседника звонка из профилей (или «Неизвестный»).
String _peerDisplayName(WidgetRef ref, String? peerId) {
  final profiles =
      ref.watch(profilesProvider).value ?? const <String, Profile>{};
  final id = peerId ?? '';
  return id.isEmpty ? 'Неизвестный' : displayNameOf(profiles, id);
}

/// Каркас оверлея: решает, что показать, и гасит плашку `ended`.
class _CallFrame extends StatefulWidget {
  const _CallFrame({
    required this.snapshot,
    required this.localRenderer,
    required this.remoteRenderer,
  });

  final CallSnapshot snapshot;

  /// Рендерер своего видео (превью, PiP); null — превью ещё нет.
  final webrtc.RTCVideoRenderer? localRenderer;

  /// Рендерер видео собеседника; null — видеотрек ещё не приходил.
  final webrtc.RTCVideoRenderer? remoteRenderer;

  @override
  State<_CallFrame> createState() => _CallFrameState();
}

class _CallFrameState extends State<_CallFrame> {
  /// Звонок, плашку `ended` которого уже скрыли по таймеру.
  String? _dismissedCallId;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    // Оверлей смонтирован уже в состоянии ended (например, дерево
    // пересоздалось) — планируем скрытие плашки сразу, без didUpdateWidget.
    if (widget.snapshot.state == CallState.ended) {
      _scheduleHide(widget.snapshot.callId);
    }
  }

  @override
  void didUpdateWidget(covariant _CallFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    final prev = oldWidget.snapshot;
    final next = widget.snapshot;
    if (next.state == CallState.ended) {
      // Переход в ended (или новый звонок сразу ended) — показать плашку
      // и запустить таймер скрытия.
      if (prev.state != CallState.ended || prev.callId != next.callId) {
        _scheduleHide(next.callId);
      }
      return;
    }
    // Звонок снова активен — сбрасываем «скрыто» (новый звонок).
    _hideTimer?.cancel();
    _hideTimer = null;
    _dismissedCallId = null;
  }

  void _scheduleHide(String? callId) {
    _hideTimer?.cancel();
    _hideTimer = Timer(CallOverlay.endedVisible, () {
      if (!mounted) return;
      setState(() => _dismissedCallId = callId);
    });
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.snapshot;
    switch (s.state) {
      case CallState.idle:
        return const SizedBox.shrink();
      case CallState.ended:
        if (_dismissedCallId != null && _dismissedCallId == s.callId) {
          return const SizedBox.shrink();
        }
        return Positioned.fill(
          child: _CallBackdrop(child: _EndedView(reason: s.endReason)),
        );
      case CallState.ringing:
        return Positioned.fill(
          child: _CallBackdrop(child: _IncomingCallView(snapshot: s)),
        );
      case CallState.calling:
        if (s.videoCall) {
          return Positioned.fill(
            child: _CallBackdrop(
              fullBleed: true,
              child: _VideoCallView(
                snapshot: s,
                localRenderer: widget.localRenderer,
                remoteRenderer: widget.remoteRenderer,
              ),
            ),
          );
        }
        return Positioned.fill(
          child: _CallBackdrop(child: _OutgoingCallView(snapshot: s)),
        );
      case CallState.connected:
        if (s.videoCall) {
          return Positioned.fill(
            child: _CallBackdrop(
              fullBleed: true,
              // Бейдж пути медиа — слева, чтобы не перекрывать превью справа.
              badgeOnLeft: true,
              connectionPath: s.connectionPath,
              child: _VideoCallView(
                snapshot: s,
                localRenderer: widget.localRenderer,
                remoteRenderer: widget.remoteRenderer,
              ),
            ),
          );
        }
        return Positioned.fill(
          child: _CallBackdrop(
            // Путь медиа (P2P/Relay) известен только в соединённом звонке.
            connectionPath: s.connectionPath,
            child: _ActiveCallView(snapshot: s),
          ),
        );
    }
  }
}

/// Тёмный фон экрана звонка (не зависит от светлой/тёмной темы приложения).
class _CallBackdrop extends StatelessWidget {
  const _CallBackdrop({
    required this.child,
    this.connectionPath,
    this.fullBleed = false,
    this.badgeOnLeft = false,
  });

  final Widget child;

  /// Путь медиа звонка (P2P/Relay) — показывается в углу, когда известен.
  final CallConnectionPath? connectionPath;

  /// Видеозвонок: контент занимает весь экран (без центрирования и скролла).
  final bool fullBleed;

  /// Бейдж пути медиа — в левом нижнем углу (видеозвонок: справа превью).
  final bool badgeOnLeft;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFF101820),
      child: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFF1F2A37), Color(0xFF0D141B)],
          ),
        ),
        child: SafeArea(
          child: Stack(
            children: [
              // Прокрутка — страховка от переполнения при крупном шрифте.
              if (fullBleed)
                Positioned.fill(child: child)
              else
                Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 16,
                    ),
                    child: child,
                  ),
                ),
              // Путь медиа — мелко в нижнем углу (не мешает кнопкам).
              if (connectionPath != null)
                Positioned(
                  left: badgeOnLeft ? 12 : null,
                  right: badgeOnLeft ? null : 12,
                  bottom: 8,
                  child: _ConnectionPathBadge(path: connectionPath!),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Бейдж пути медиа в углу экрана звонка: иконка + `P2P (srflx↔srflx)` или
/// `Relay (relay↔srflx)`. Relay — трафик идёт через TURN-релей.
class _ConnectionPathBadge extends StatelessWidget {
  const _ConnectionPathBadge({required this.path});

  final CallConnectionPath path;

  @override
  Widget build(BuildContext context) {
    return Row(
      key: const Key('call-connection-path'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          path.isRelay ? Icons.cloud_queue : Icons.swap_horiz,
          size: 14,
          color: Colors.white38,
        ),
        const SizedBox(width: 4),
        Text(
          path.label,
          style: const TextStyle(fontSize: 11, color: Colors.white38),
        ),
      ],
    );
  }
}

/// Общее тело: аватар, подпись, имя, статус/таймер и ряд кнопок.
class _CallBody extends ConsumerWidget {
  const _CallBody({
    required this.peerId,
    required this.caption,
    required this.status,
    required this.buttons,
    this.captionIcon,
  });

  final String? peerId;

  /// Мелкая подпись над именем («Входящий звонок» / «Исходящий звонок»).
  final String caption;

  /// Иконка перед подписью (видеозвонок — `Icons.videocam`).
  final IconData? captionIcon;

  /// Строка под именем: «звонит…», «вызов…» или таймер длительности.
  final Widget status;

  final List<Widget> buttons;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = peerId ?? '';
    final name = _peerDisplayName(ref, peerId);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (id.isNotEmpty)
          UserAvatar(clientId: id, radius: 56)
        else
          const Icon(Icons.person, size: 112, color: Colors.white38),
        const SizedBox(height: 20),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (captionIcon != null) ...[
              Icon(captionIcon, size: 16, color: Colors.white60),
              const SizedBox(width: 6),
            ],
            Text(
              caption,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 14, color: Colors.white60),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          name,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: 26,
            fontWeight: FontWeight.w600,
            color: Colors.white,
          ),
        ),
        const SizedBox(height: 10),
        status,
        const SizedBox(height: 36),
        Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < buttons.length; i++) ...[
              if (i > 0) const SizedBox(width: 28),
              buttons[i],
            ],
          ],
        ),
      ],
    );
  }
}

/// Входящий звонок: «Алиса звонит», кнопки «Отклонить» / «Принять».
class _IncomingCallView extends ConsumerWidget {
  const _IncomingCallView({required this.snapshot});

  final CallSnapshot snapshot;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(callProvider.notifier);
    return _CallBody(
      peerId: snapshot.peerId,
      // Входящий видеозвонок: подпись с иконкой камеры (docs/video/06).
      caption: snapshot.videoCall ? 'Входящий видеозвонок' : 'Входящий звонок',
      captionIcon: snapshot.videoCall ? Icons.videocam : null,
      status: const _CallStatusText('звонит…'),
      buttons: [
        _CallButton(
          key: const Key('call-decline'),
          icon: Icons.call_end,
          label: 'Отклонить',
          color: _red,
          onPressed: () => notifier.rejectCall(),
        ),
        _CallButton(
          key: const Key('call-accept'),
          icon: Icons.call,
          label: 'Принять',
          color: _green,
          onPressed: () => notifier.acceptCall(),
        ),
      ],
    );
  }
}

/// Исходящий звонок: «вызов…», кнопка «Отменить».
class _OutgoingCallView extends ConsumerWidget {
  const _OutgoingCallView({required this.snapshot});

  final CallSnapshot snapshot;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(callProvider.notifier);
    return _CallBody(
      peerId: snapshot.peerId,
      caption: 'Исходящий звонок',
      status: const _CallStatusText('вызов…'),
      buttons: [
        _CallButton(
          key: const Key('call-cancel'),
          icon: Icons.call_end,
          label: 'Отменить',
          color: _red,
          onPressed: () => notifier.endCall(),
        ),
      ],
    );
  }
}

/// Активный звонок: имя, таймер, «Микрофон», «Завершить», «Динамик» (Android).
class _ActiveCallView extends ConsumerWidget {
  const _ActiveCallView({required this.snapshot});

  final CallSnapshot snapshot;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(callProvider.notifier);
    final startedAt = snapshot.connectedAt;
    final muted = snapshot.muted;
    final speakerOn = snapshot.speakerOn;
    return _CallBody(
      peerId: snapshot.peerId,
      caption: 'Звонок',
      status: startedAt == null
          ? const _CallStatusText('соединение…')
          : CallTimerText(startedAt: startedAt),
      buttons: [
        _CallButton(
          key: const Key('call-mute'),
          icon: muted ? Icons.mic_off : Icons.mic,
          label: muted ? 'Включить звук' : 'Микрофон',
          color: muted ? Colors.white : _neutral,
          iconColor: muted ? _activeIcon : Colors.white,
          onPressed: () => notifier.setMicrophoneMuted(!muted),
        ),
        _CallButton(
          key: const Key('call-hangup'),
          icon: Icons.call_end,
          label: 'Завершить',
          color: _red,
          onPressed: () => notifier.endCall(),
        ),
        // Громкая связь есть только на мобильных (Android).
        if (SystemNotifications.isAndroid)
          _CallButton(
            key: const Key('call-speaker'),
            icon: speakerOn ? Icons.volume_up : Icons.volume_off,
            label: 'Динамик',
            color: speakerOn ? Colors.white : _neutral,
            iconColor: speakerOn ? _activeIcon : Colors.white,
            onPressed: () => notifier.setSpeakerphoneOn(!speakerOn),
          ),
      ],
    );
  }
}

/// Угол прилипания плавающего превью: левый верх.
const int _pipTopLeft = 0;

/// Угол прилипания плавающего превью: правый верх (по умолчанию).
const int _pipTopRight = 1;

/// Видеозвонок: удалённое видео на весь экран, своё — плавающим окном,
/// кнопки управления внизу по центру.
class _VideoCallView extends ConsumerWidget {
  const _VideoCallView({
    required this.snapshot,
    required this.localRenderer,
    required this.remoteRenderer,
  });

  final CallSnapshot snapshot;

  /// Рендерер своего видео (превью); null — превью ещё нет.
  final webrtc.RTCVideoRenderer? localRenderer;

  /// Рендерер видео собеседника; null — видеотрек ещё не приходил.
  final webrtc.RTCVideoRenderer? remoteRenderer;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(callProvider.notifier);
    final connected = snapshot.state == CallState.connected;
    final muted = snapshot.muted;
    final cameraOn = snapshot.videoEnabled;
    final speakerOn = snapshot.speakerOn;
    final hasRemote = snapshot.remoteVideoActive && remoteRenderer != null;
    return Stack(
      fit: StackFit.expand,
      children: [
        // Удалённое видео; пока трек не пришёл — заглушка (аватар + имя).
        if (hasRemote)
          webrtc.RTCVideoView(
            remoteRenderer!,
            key: const Key('call-remote-video'),
            objectFit: webrtc.RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
          )
        else
          _RemoteVideoPlaceholder(snapshot: snapshot),
        // Шапка: подпись, имя собеседника, статус/таймер.
        Positioned(
          top: 12,
          left: 16,
          right: 16,
          child: _VideoCallHeader(snapshot: snapshot),
        ),
        // Своё видео — плавающее окно: перетаскивается, липнет к углу.
        // На Android в углу превью — кнопка переключения камеры (на Linux
        // переключать нечего).
        if (cameraOn && localRenderer != null)
          _LocalVideoPip(
            key: const Key('call-local-video'),
            renderer: localRenderer!,
            mirror: snapshot.cameraFacing == kCameraUser,
            onSwitchCamera: SystemNotifications.isAndroid
                ? notifier.switchCamera
                : null,
          ),
        // Кнопки — по центру внизу (не на всю ширину: превью может быть
        // перетащено в нижний угол). На узких экранах отступы сжимаются,
        // чтобы четыре кнопки помещались целиком: «Переключить камеру» живёт
        // на превью.
        Positioned(
          left: 0,
          right: 0,
          bottom: 16,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final tight = constraints.maxWidth < 380;
              final gap = tight ? 8.0 : 16.0;
              return Center(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: EdgeInsets.symmetric(horizontal: tight ? 8 : 16),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _CallButton(
                        key: const Key('call-mute'),
                        icon: muted ? Icons.mic_off : Icons.mic,
                        label: muted ? 'Включить звук' : 'Микрофон',
                        color: muted ? Colors.white : _neutral,
                        iconColor: muted ? _activeIcon : Colors.white,
                        onPressed: () => notifier.setMicrophoneMuted(!muted),
                      ),
                      SizedBox(width: gap),
                      _CallButton(
                        key: const Key('call-video-toggle'),
                        icon: cameraOn ? Icons.videocam : Icons.videocam_off,
                        label: cameraOn ? 'Камера' : 'Камера выкл',
                        color: cameraOn ? Colors.white : _neutral,
                        iconColor: cameraOn ? _activeIcon : Colors.white,
                        onPressed: () => notifier.setVideoEnabled(!cameraOn),
                      ),
                      // Громкая связь — только Android.
                      if (SystemNotifications.isAndroid) ...[
                        SizedBox(width: gap),
                        _CallButton(
                          key: const Key('call-speaker'),
                          icon: speakerOn ? Icons.volume_up : Icons.volume_off,
                          label: 'Динамик',
                          color: speakerOn ? Colors.white : _neutral,
                          iconColor: speakerOn ? _activeIcon : Colors.white,
                          onPressed: () =>
                              notifier.setSpeakerphoneOn(!speakerOn),
                        ),
                      ],
                      SizedBox(width: gap),
                      if (connected)
                        _CallButton(
                          key: const Key('call-hangup'),
                          icon: Icons.call_end,
                          label: 'Завершить',
                          color: _red,
                          onPressed: () => notifier.endCall(),
                        )
                      else
                        _CallButton(
                          key: const Key('call-cancel'),
                          icon: Icons.call_end,
                          label: 'Отменить',
                          color: _red,
                          onPressed: () => notifier.endCall(),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Шапка видеозвонка: подпись, имя собеседника и статус/таймер.
class _VideoCallHeader extends ConsumerWidget {
  const _VideoCallHeader({required this.snapshot});

  final CallSnapshot snapshot;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final startedAt = snapshot.connectedAt;
    final Widget status;
    if (snapshot.state == CallState.connected) {
      status = startedAt == null
          ? const _CallStatusText('соединение…')
          : CallTimerText(startedAt: startedAt);
    } else {
      status = const _CallStatusText('вызов…');
    }
    return Column(
      key: const Key('call-video-header'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          snapshot.state == CallState.calling
              ? 'Исходящий видеозвонок'
              : 'Видеозвонок',
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 13, color: Colors.white70),
        ),
        const SizedBox(height: 4),
        Text(
          _peerDisplayName(ref, snapshot.peerId),
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w600,
            color: Colors.white,
            shadows: [Shadow(blurRadius: 4, color: Colors.black54)],
          ),
        ),
        const SizedBox(height: 4),
        status,
        // Уведомления «видео нет»: звонок при этом продолжается.
        if (snapshot.localVideoBlocked) ...[
          const SizedBox(height: 8),
          const _VideoNoticeBanner(
            key: Key('call-local-video-blocked'),
            text: kLocalVideoBlockedNotice,
          ),
        ],
        if (snapshot.remoteVideoBlocked) ...[
          const SizedBox(height: 8),
          const _VideoNoticeBanner(
            key: Key('call-remote-video-blocked'),
            text: kRemoteVideoBlockedNotice,
          ),
        ],
      ],
    );
  }
}

/// Плашка-уведомление в шапке видеозвонка (камера недоступна / видео
/// собеседника не приходит).
class _VideoNoticeBanner extends StatelessWidget {
  const _VideoNoticeBanner({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.videocam_off, size: 16, color: Colors.white70),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              text,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 12, color: Colors.white),
            ),
          ),
        ],
      ),
    );
  }
}

/// Заглушка вместо удалённого видео: аватар и имя, пока трек не пришёл.
class _RemoteVideoPlaceholder extends ConsumerWidget {
  const _RemoteVideoPlaceholder({required this.snapshot});

  final CallSnapshot snapshot;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = snapshot.peerId ?? '';
    return Center(
      key: const Key('call-remote-placeholder'),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (id.isNotEmpty)
              UserAvatar(clientId: id, radius: 56)
            else
              const Icon(Icons.person, size: 112, color: Colors.white38),
            const SizedBox(height: 16),
            Text(
              _peerDisplayName(ref, snapshot.peerId),
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Плавающее окно своего видео: перетаскивается, при отпускании прилипает
/// к ближайшему углу и не выходит за пределы экрана.
class _LocalVideoPip extends StatefulWidget {
  const _LocalVideoPip({
    super.key,
    required this.renderer,
    required this.mirror,
    this.onSwitchCamera,
  });

  final webrtc.RTCVideoRenderer renderer;

  /// Зеркалить превью (фронтальная камера — как в зеркале).
  final bool mirror;

  /// Кнопка «Переключить камеру» в углу превью; null — кнопки нет
  /// (Linux/десктоп: переключать нечего).
  final VoidCallback? onSwitchCamera;

  @override
  State<_LocalVideoPip> createState() => _LocalVideoPipState();
}

class _LocalVideoPipState extends State<_LocalVideoPip> {
  /// Угол прилипания: 0 — левый верх, 1 — правый верх, 2 — левый низ,
  /// 3 — правый низ. По умолчанию — правый верх (подальше от кнопок).
  int _corner = _pipTopRight;

  /// Смещение окна при перетаскивании; null — окно стоит в своём углу.
  Offset? _drag;

  /// Отступ окна от краёв безопасной зоны.
  static const double _margin = 12;

  @override
  Widget build(BuildContext context) {
    // `AnimatedPositioned` требует прямого родителя-Stack, поэтому окно живёт
    // в собственном Stack, растянутом на весь экран (`Positioned.fill`).
    return Positioned.fill(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = math.min(100.0, constraints.maxWidth * 0.32);
          final height = width * 1.5;
          final maxLeft = math.max(
            _margin,
            constraints.maxWidth - width - _margin,
          );
          final maxTop = math.max(
            _margin,
            constraints.maxHeight - height - _margin,
          );
          Offset cornerOffset(int corner) => Offset(
            corner.isOdd ? maxLeft : _margin,
            corner >= 2 ? maxTop : _margin,
          );
          final pos = _drag ?? cornerOffset(_corner);
          return Stack(
            children: [
              AnimatedPositioned(
                key: const Key('call-local-video-pip'),
                // При перетаскивании — без анимации, при прилипании — плавно.
                duration: _drag == null
                    ? const Duration(milliseconds: 180)
                    : Duration.zero,
                curve: Curves.easeOut,
                left: pos.dx.clamp(_margin, maxLeft),
                top: pos.dy.clamp(_margin, maxTop),
                width: width,
                height: height,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanStart: (_) =>
                      setState(() => _drag ??= cornerOffset(_corner)),
                  onPanUpdate: (details) => setState(() {
                    final cur = _drag ?? cornerOffset(_corner);
                    _drag = Offset(
                      (cur.dx + details.delta.dx).clamp(_margin, maxLeft),
                      (cur.dy + details.delta.dy).clamp(_margin, maxTop),
                    );
                  }),
                  onPanEnd: (_) => setState(() {
                    final cur = _drag ?? cornerOffset(_corner);
                    _corner = _nearestCorner(cur, maxLeft, maxTop);
                    _drag = null;
                  }),
                  child: Material(
                    color: Colors.black,
                    elevation: 6,
                    shadowColor: Colors.black54,
                    borderRadius: BorderRadius.circular(12),
                    clipBehavior: Clip.antiAlias,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        webrtc.RTCVideoView(
                          widget.renderer,
                          key: const Key('call-local-video-view'),
                          objectFit: webrtc
                              .RTCVideoViewObjectFit
                              .RTCVideoViewObjectFitCover,
                          mirror: widget.mirror,
                        ),
                        // Кнопка переключения камеры — поверх видео, соседом
                        // `RTCVideoView`: зеркало применяется внутри него,
                        // поэтому сама кнопка не зеркалируется. Угол — верхний
                        // правый превью: не закрывает лицо и не мешает нижней
                        // панели, даже когда окно прилипло к нижнему углу.
                        if (widget.onSwitchCamera != null)
                          Positioned(
                            top: 0,
                            right: 0,
                            child: _PipSwitchCameraButton(
                              onPressed: widget.onSwitchCamera!,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Ближайший угол для текущей позиции окна.
  int _nearestCorner(Offset pos, double maxLeft, double maxTop) {
    final right = pos.dx > (maxLeft + _margin) / 2;
    final bottom = pos.dy > (maxTop + _margin) / 2;
    return (right ? _pipTopRight : _pipTopLeft) + (bottom ? 2 : 0);
  }
}

/// Маленькая кнопка «Переключить камеру» в углу превью (только Android).
///
/// Живёт поверх `RTCVideoView` в `Stack`, вне зеркального `Transform`
/// превью. Тап по кнопке выигрывает у `GestureDetector` превью (pan требует
/// смещения), поэтому перетаскивание окна при нажатии не запускается.
class _PipSwitchCameraButton extends StatelessWidget {
  const _PipSwitchCameraButton({required this.onPressed});

  final VoidCallback onPressed;

  /// Диаметр кнопки: маленькая, чтобы не закрывать превью (28–32 dp).
  static const double _size = 30;

  @override
  Widget build(BuildContext context) {
    // Подпись — через `Semantics`, а не `Tooltip`: оверлей звонка живёт в
    // `MaterialApp.builder` рядом с навигатором, а не внутри него, и `Overlay`
    // для всплывающей подсказки там недоступен. Плюс long-press всё равно
    // занят перетаскиванием превью.
    return Padding(
      padding: const EdgeInsets.all(4),
      child: Semantics(
        button: true,
        label: 'Переключить камеру',
        child: SizedBox(
          key: const Key('call-pip-switch-camera'),
          width: _size,
          height: _size,
          child: Material(
            color: Colors.black54,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onPressed,
              child: const Icon(
                Icons.cameraswitch,
                size: 18,
                color: Colors.white,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Плашка после завершения звонка (причина — из `call_end`).
class _EndedView extends StatelessWidget {
  const _EndedView({required this.reason});

  final CallEndReason? reason;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.call_end, size: 48, color: Colors.white54),
        const SizedBox(height: 16),
        Text(
          callEndReasonText(reason),
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 22,
            fontWeight: FontWeight.w600,
            color: Colors.white,
          ),
        ),
      ],
    );
  }
}

/// Строка статуса звонка под именем («звонит…», «вызов…»).
class _CallStatusText extends StatelessWidget {
  const _CallStatusText(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      textAlign: TextAlign.center,
      style: const TextStyle(fontSize: 16, color: Colors.white70),
    );
  }
}

/// Таймер длительности звонка: считает от [startedAt] (момент connected).
class CallTimerText extends StatefulWidget {
  const CallTimerText({super.key, required this.startedAt});

  final DateTime startedAt;

  @override
  State<CallTimerText> createState() => _CallTimerTextState();
}

class _CallTimerTextState extends State<CallTimerText> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    // Раз в секунду перерисовываем: время считается от startedAt, а не
    // накоплением счётчика — переживает пересборки и смену экрана.
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final elapsed = DateTime.now().difference(widget.startedAt);
    return Text(
      formatCallDuration(elapsed),
      textAlign: TextAlign.center,
      style: const TextStyle(
        fontSize: 16,
        color: Colors.white70,
        // Моноширинные цифры: таймер не «прыгает» при смене секунд.
        fontFeatures: [FontFeature.tabularFigures()],
      ),
    );
  }
}

/// Круглая кнопка с подписью под ней.
class _CallButton extends StatelessWidget {
  const _CallButton({
    super.key,
    required this.icon,
    required this.label,
    required this.color,
    required this.onPressed,
    this.iconColor = Colors.white,
  });

  final IconData icon;
  final String label;
  final Color color;
  final Color iconColor;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 64,
          height: 64,
          child: Material(
            color: color,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onPressed,
              child: Icon(icon, size: 28, color: iconColor),
            ),
          ),
        ),
        const SizedBox(height: 8),
        // Подпись не шире кнопки: длинный текст («Включить звук») переносим.
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 88),
          child: Text(
            label,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13, color: Colors.white70),
          ),
        ),
      ],
    );
  }
}

/// Зелёный «Принять».
const Color _green = Color(0xFF2BB673);

/// Красный «Отклонить» / «Завершить».
const Color _red = Color(0xFFE53935);

/// Нейтральная кнопка (микрофон/динамик выключены).
const Color _neutral = Color(0x33FFFFFF);

/// Иконка активной кнопки (белый круг + тёмная иконка).
const Color _activeIcon = Color(0xFF101820);
