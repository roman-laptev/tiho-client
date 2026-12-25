/// Звуковые сигналы звонка: гудок при `calling` и рингтон при `ringing`.
///
/// Сигнал не должен конфликтовать с аудиофокусом WebRTC:
/// - Android — нативный `MediaPlayer` через канал `tiho/call`
///   (`startCallSound`/`stopCallSound`, см. `TihoCallSounds.kt`): входящий —
///   системный рингтон (`RingtoneManager.TYPE_RINGTONE`), исходящий — гудок из
///   `res/raw/dialtone.wav`; `requestAudioFocus` не зовём (фокус остаётся у
///   `AudioSwitchManager` плагина), silent mode проверяется нативно по
///   `AudioManager.ringerMode`.
/// - Linux — `audioplayers` с ассетами `assets/sounds/*.wav` (loop через
///   `ReleaseMode.loop`): отдельный поток PulseAudio/PipeWire, с голосом
///   WebRTC микшируется системой; фокус не запрашиваем (`mixWithOthers`).
/// - macOS/Windows — no-op.
library;

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';

import 'system_notifications.dart';

/// Какой сигнал играть.
enum CallSound {
  /// Гудок исходящего звонка (`calling`), loop.
  dial('dial', 'sounds/dialtone.wav'),

  /// Рингтон входящего звонка (`ringing`), loop.
  ring('ring', 'sounds/ringtone.wav');

  const CallSound(this.wire, this.asset);

  /// Значение `kind` для нативного канала `tiho/call`.
  final String wire;

  /// Путь ассета относительно `assets/` (Linux: audioplayers).
  final String asset;
}

/// Плеер сигналов звонка. В тестах подменяется фейком (см.
/// `callSoundPlayerProvider` в `call_provider.dart`).
abstract class CallSoundPlayer {
  /// Запустить сигнал (loop). Идемпотентно: тот же сигнал не перезапускается.
  Future<void> play(CallSound sound);

  /// Остановить сигнал (звонок соединён, завершён, отклонён).
  Future<void> stop();

  /// Освободить ресурсы (dispose провайдера звонков, выход из аккаунта).
  Future<void> dispose() async {}
}

/// Платформенный плеер: Android — канал `tiho/call`, Linux — audioplayers.
class PlatformCallSoundPlayer implements CallSoundPlayer {
  /// Какой сигнал играет сейчас (null — тишина): идемпотентность play/stop
  /// и защита от повторного запуска на каждый снимок звонка.
  CallSound? _playing;

  /// Плеер Linux (лениво, один на приложение).
  AudioPlayer? _player;

  @override
  Future<void> play(CallSound sound) async {
    if (_playing == sound) return;
    _playing = sound;
    if (SystemNotifications.isAndroid) {
      // Нативный MediaPlayer: системный рингтон/гудок, silent mode — внутри.
      await SystemNotifications.startCallSound(sound.wire);
      return;
    }
    if (SystemNotifications.isLinux) await _playLinux(sound);
  }

  @override
  Future<void> stop() async {
    if (_playing == null) return;
    _playing = null;
    if (SystemNotifications.isAndroid) {
      await SystemNotifications.stopCallSound();
      return;
    }
    if (SystemNotifications.isLinux) await _stopLinux();
  }

  @override
  Future<void> dispose() async {
    _playing = null;
    if (SystemNotifications.isAndroid) {
      await SystemNotifications.stopCallSound();
      return;
    }
    if (SystemNotifications.isLinux) await _stopLinux();
    try {
      await _player?.dispose();
    } catch (_) {}
    _player = null;
  }

  /// Linux: короткий WAV из ассетов, зацикленный (ReleaseMode.loop).
  /// Фокус не запрашиваем (`mixWithOthers`) — звук WebRTC не приглушается.
  Future<void> _playLinux(CallSound sound) async {
    try {
      final player = _player ??= AudioPlayer();
      await player.setAudioContext(
        AudioContextConfig(
          focus: AudioContextConfigFocus.mixWithOthers,
        ).build(),
      );
      await player.setReleaseMode(ReleaseMode.loop);
      await player.play(AssetSource(sound.asset), volume: 1.0);
    } catch (e) {
      // Нет аудиоустройства/ошибка gstreamer — звонок не ломаем.
      debugPrint('CallSounds play(${sound.wire}) error: $e');
    }
  }

  Future<void> _stopLinux() async {
    final player = _player;
    if (player == null) return;
    _player = null;
    try {
      // stop + dispose: GStreamer-поток освобождается целиком (в микшере не
      // остаётся «висящего» sink-input'а); следующий сигнал создаст новый.
      await player.stop();
      await player.dispose();
    } catch (e) {
      debugPrint('CallSounds stop error: $e');
    }
  }
}
