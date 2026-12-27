import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _kLastCallKindKey = 'last_call_kind';

/// Тип звонка 1:1: видеозвонок или голосовой.
///
/// Хранится как «последний тип звонка» — глобально на устройстве (не на чат):
/// его подставляет быстрая кнопка звонка в шапке чата. Позвонил аудио —
/// в шапке аудио, позвонил видео — в шапке видео.
enum CallKind { video, audio }

extension CallKindX on CallKind {
  /// Подпись для кнопки/пункта меню.
  String get label {
    switch (this) {
      case CallKind.video:
        return 'Видеозвонок';
      case CallKind.audio:
        return 'Звонок';
    }
  }

  /// Признак видеозвонка (флаг `video` у `startCall`).
  bool get isVideo => this == CallKind.video;
}

/// Последний тип звонка. По умолчанию — видеозвонок.
class LastCallKindNotifier extends Notifier<CallKind> {
  @override
  CallKind build() {
    // Асинхронная загрузка из prefs — обновит state после.
    _load();
    return CallKind.video;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final name = prefs.getString(_kLastCallKindKey);
      if (name != null) {
        state = CallKind.values.firstWhere(
          (e) => e.name == name,
          orElse: () => CallKind.video,
        );
      }
    } catch (_) {}
  }

  Future<void> set(CallKind kind) async {
    state = kind;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kLastCallKindKey, kind.name);
    } catch (_) {}
  }
}

final lastCallKindProvider = NotifierProvider<LastCallKindNotifier, CallKind>(
  LastCallKindNotifier.new,
);
