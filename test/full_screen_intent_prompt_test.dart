import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/providers/full_screen_intent_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Тесты диалога «разрешите звонки на заблокированном экране» (Android 14+).
///
/// `FullScreenIntentPromptNotifier` предлагает разрешить полноэкранные
/// уведомления один раз: только на Android, только если разрешения нет и мы
/// ещё не спрашивали (флаг в prefs). Нативный канал `tiho/notifications`
/// подменяется моком, платформа — через `debugDefaultTargetPlatformOverride`.

const _channel = MethodChannel('tiho/notifications');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;

  /// Делает вид, что тест запущен на Android.
  void useAndroid() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
  }

  /// Делает вид, что тест запущен на Linux (не Android).
  void useLinux() {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
  }

  /// Ставит мок канала `tiho/notifications`: [allowed] — ответ на
  /// `canUseFullScreenIntent`.
  void mockChannel({bool allowed = false}) {
    calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      if (call.method == 'requestPermission') return true;
      if (call.method == 'canUseFullScreenIntent') return allowed;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  }

  /// Контейнер для тестов notifier'а.
  ProviderContainer container() {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    return c;
  }

  group('FullScreenIntentPromptNotifier', () {
    setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

    test('разрешение не выдано → диалог один раз, флаг в prefs', () async {
      useAndroid();
      mockChannel(allowed: false);
      final c = container();
      final notifier = c.read(fullScreenIntentPromptProvider.notifier);

      await notifier.maybePrompt();

      expect(c.read(fullScreenIntentPromptProvider), isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(kFullScreenIntentPromptedKey), isTrue);
      expect(
        calls.where((call) => call.method == 'canUseFullScreenIntent'),
        hasLength(1),
      );

      // Диалог обработан («Позже»/«Разрешить») — флаг состояния сброшен.
      notifier.dismiss();
      expect(c.read(fullScreenIntentPromptProvider), isFalse);

      // Повторно не предлагаем и канал больше не опрашиваем.
      await notifier.maybePrompt();
      expect(c.read(fullScreenIntentPromptProvider), isFalse);
      expect(
        calls.where((call) => call.method == 'canUseFullScreenIntent'),
        hasLength(1),
      );
    });

    test('разрешение уже выдано → диалога нет, флаг не ставится', () async {
      useAndroid();
      mockChannel(allowed: true);
      final c = container();
      final notifier = c.read(fullScreenIntentPromptProvider.notifier);

      await notifier.maybePrompt();

      expect(c.read(fullScreenIntentPromptProvider), isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(kFullScreenIntentPromptedKey), isNull);
    });

    test('не Android → диалога нет, канал не вызывается', () async {
      useLinux();
      mockChannel(allowed: false);
      final c = container();
      final notifier = c.read(fullScreenIntentPromptProvider.notifier);

      await notifier.maybePrompt();

      expect(c.read(fullScreenIntentPromptProvider), isFalse);
      expect(calls, isEmpty);
    });

    test('флаг уже стоит (спрашивали раньше) → диалога нет', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kFullScreenIntentPromptedKey: true,
      });
      useAndroid();
      mockChannel(allowed: false);
      final c = container();
      final notifier = c.read(fullScreenIntentPromptProvider.notifier);

      await notifier.maybePrompt();

      expect(c.read(fullScreenIntentPromptProvider), isFalse);
      expect(calls, isEmpty);
    });
  });
}
