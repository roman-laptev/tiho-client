import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/database.dart';
import '../providers/call_provider.dart';
import '../providers/profiles_provider.dart';
import '../services/call_service.dart';
import '../services/system_notifications.dart';
import 'user_avatar.dart';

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
class CallOverlay extends ConsumerWidget {
  const CallOverlay({super.key});

  /// Сколько держим плашку «Звонок завершён» после окончания звонка.
  static const Duration endedVisible = Duration(milliseconds: 1500);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final snapshot = ref.watch(callProvider);
    return _CallFrame(snapshot: snapshot);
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

/// Каркас оверлея: решает, что показать, и гасит плашку `ended`.
class _CallFrame extends StatefulWidget {
  const _CallFrame({required this.snapshot});

  final CallSnapshot snapshot;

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
        return Positioned.fill(
          child: _CallBackdrop(child: _OutgoingCallView(snapshot: s)),
        );
      case CallState.connected:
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
  const _CallBackdrop({required this.child, this.connectionPath});

  final Widget child;

  /// Путь медиа звонка (P2P/Relay) — показывается в углу, когда известен.
  final CallConnectionPath? connectionPath;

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
              Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 16,
                  ),
                  child: child,
                ),
              ),
              // Путь медиа — мелко в правом нижнем углу (не мешает кнопкам).
              if (connectionPath != null)
                Positioned(
                  right: 12,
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
  });

  final String? peerId;

  /// Мелкая подпись над именем («Входящий звонок» / «Исходящий звонок»).
  final String caption;

  /// Строка под именем: «звонит…», «вызов…» или таймер длительности.
  final Widget status;

  final List<Widget> buttons;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final profiles =
        ref.watch(profilesProvider).value ?? const <String, Profile>{};
    final id = peerId ?? '';
    final name = id.isEmpty ? 'Неизвестный' : displayNameOf(profiles, id);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (id.isNotEmpty)
          UserAvatar(clientId: id, radius: 56)
        else
          const Icon(Icons.person, size: 112, color: Colors.white38),
        const SizedBox(height: 20),
        Text(
          caption,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 14, color: Colors.white60),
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
      caption: 'Входящий звонок',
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
