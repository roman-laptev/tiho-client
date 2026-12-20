import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/providers/battery_optimization_provider.dart';
import 'package:messenger_client/providers/notifications_provider.dart';
import 'package:messenger_client/services/battery_optimization.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Тесты управления оптимизацией батареи Android.
///
/// Нативный канал `tiho/battery` подменяется моком, платформа — через
/// `debugDefaultTargetPlatformOverride`.
/// - сервис `BatteryOptimization`: статус, системный диалог, OEM-автозапуск;
/// - notifier `BatteryOptimizationPromptNotifier`: диалог предлагается один
///   раз, только на Android, при включённой оптимизации и включённых
///   фоновых уведомлениях.

/// Фоновые уведомления выключены (переопределение провайдера в тестах).
class _FakeBackgroundEnabled extends BackgroundNotificationsEnabledNotifier {
  _FakeBackgroundEnabled(this._value);
  final bool _value;
  @override
  bool build() => _value;
}

const _channel = MethodChannel('tiho/battery');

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

  /// Ставит мок канала `tiho/battery`. [throwError] — канал бросает ошибку
  /// (например, нативного обработчика нет).
  void mockChannel({
    bool ignoring = false,
    bool requestOpened = true,
    bool autoStartOpened = true,
    bool throwError = false,
  }) {
    calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      if (throwError) {
        throw PlatformException(code: 'unavailable');
      }
      switch (call.method) {
        case 'isIgnoringBatteryOptimizations':
          return ignoring;
        case 'requestDisableBatteryOptimization':
          return requestOpened;
        case 'openAutoStartSettings':
          return autoStartOpened;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  }

  /// Контейнер для тестов notifier'а (фоновые уведомления — по умолчанию вкл).
  ProviderContainer container({bool backgroundEnabled = true}) {
    final c = ProviderContainer(
      overrides: [
        backgroundNotificationsEnabledProvider.overrideWith(
          () => _FakeBackgroundEnabled(backgroundEnabled),
        ),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  group('BatteryOptimization (канал tiho/battery)', () {
    test('не Android → no-op, канал не вызывается', () async {
      useLinux();
      mockChannel();

      expect(BatteryOptimization.isSupported, isFalse);
      expect(
        await BatteryOptimization.isIgnoringBatteryOptimizations(),
        isTrue,
      );
      expect(
        await BatteryOptimization.requestDisableBatteryOptimization(),
        isFalse,
      );
      expect(await BatteryOptimization.openAutoStartSettings(), isFalse);
      expect(calls, isEmpty);
    });

    test('Android: оптимизация включена → статус false', () async {
      useAndroid();
      mockChannel(ignoring: false);

      expect(BatteryOptimization.isSupported, isTrue);
      expect(
        await BatteryOptimization.isIgnoringBatteryOptimizations(),
        isFalse,
      );
      expect(
        calls.map((c) => c.method),
        contains('isIgnoringBatteryOptimizations'),
      );
    });

    test('Android: оптимизация отключена → статус true', () async {
      useAndroid();
      mockChannel(ignoring: true);

      expect(
        await BatteryOptimization.isIgnoringBatteryOptimizations(),
        isTrue,
      );
    });

    test(
      'Android: requestDisableBatteryOptimization возвращает ответ канала',
      () async {
        useAndroid();
        mockChannel(requestOpened: true);
        expect(
          await BatteryOptimization.requestDisableBatteryOptimization(),
          isTrue,
        );
        expect(calls.single.method, 'requestDisableBatteryOptimization');

        // Прошивка не дала открыть диалог — false.
        mockChannel(requestOpened: false);
        expect(
          await BatteryOptimization.requestDisableBatteryOptimization(),
          isFalse,
        );
      },
    );

    test('Android: openAutoStartSettings возвращает ответ канала', () async {
      useAndroid();
      mockChannel(autoStartOpened: true);
      expect(await BatteryOptimization.openAutoStartSettings(), isTrue);
      expect(calls.single.method, 'openAutoStartSettings');

      mockChannel(autoStartOpened: false);
      expect(await BatteryOptimization.openAutoStartSettings(), isFalse);
    });

    test('ошибка канала → безопасные значения по умолчанию', () async {
      useAndroid();
      mockChannel(throwError: true);

      // Не смогли узнать статус — считаем, что ограничений нет (не дёргаем
      // пользователя диалогом).
      expect(
        await BatteryOptimization.isIgnoringBatteryOptimizations(),
        isTrue,
      );
      expect(
        await BatteryOptimization.requestDisableBatteryOptimization(),
        isFalse,
      );
      expect(await BatteryOptimization.openAutoStartSettings(), isFalse);
    });
  });

  group('BatteryOptimizationPromptNotifier', () {
    setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

    test('оптимизация включена → диалог один раз, флаг в prefs', () async {
      useAndroid();
      mockChannel(ignoring: false);
      final c = container();
      final notifier = c.read(batteryOptimizationPromptProvider.notifier);

      await notifier.maybePrompt();

      expect(c.read(batteryOptimizationPromptProvider), isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(kBatteryOptimizationPromptedKey), isTrue);
      expect(
        calls.where((call) => call.method == 'isIgnoringBatteryOptimizations'),
        hasLength(1),
      );

      // Диалог обработан («Позже»/«Отключить») — флаг состояния сброшен.
      notifier.dismiss();
      expect(c.read(batteryOptimizationPromptProvider), isFalse);

      // Повторно не предлагаем и канал больше не опрашиваем.
      await notifier.maybePrompt();
      expect(c.read(batteryOptimizationPromptProvider), isFalse);
      expect(
        calls.where((call) => call.method == 'isIgnoringBatteryOptimizations'),
        hasLength(1),
      );
    });

    test('оптимизация уже отключена → диалога нет, флаг не ставится', () async {
      useAndroid();
      mockChannel(ignoring: true);
      final c = container();
      final notifier = c.read(batteryOptimizationPromptProvider.notifier);

      await notifier.maybePrompt();

      expect(c.read(batteryOptimizationPromptProvider), isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(kBatteryOptimizationPromptedKey), isNull);
    });

    test(
      'фоновые уведомления выключены → диалога нет, канал не вызывается',
      () async {
        useAndroid();
        mockChannel(ignoring: false);
        final c = container(backgroundEnabled: false);
        final notifier = c.read(batteryOptimizationPromptProvider.notifier);

        await notifier.maybePrompt();

        expect(c.read(batteryOptimizationPromptProvider), isFalse);
        expect(calls, isEmpty);
      },
    );

    test('не Android → диалога нет, канал не вызывается', () async {
      useLinux();
      mockChannel(ignoring: false);
      final c = container();
      final notifier = c.read(batteryOptimizationPromptProvider.notifier);

      await notifier.maybePrompt();

      expect(c.read(batteryOptimizationPromptProvider), isFalse);
      expect(calls, isEmpty);
    });

    test('флаг уже стоит (спрашивали раньше) → диалога нет', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kBatteryOptimizationPromptedKey: true,
      });
      useAndroid();
      mockChannel(ignoring: false);
      final c = container();
      final notifier = c.read(batteryOptimizationPromptProvider.notifier);

      await notifier.maybePrompt();

      expect(c.read(batteryOptimizationPromptProvider), isFalse);
      expect(calls, isEmpty);
    });
  });
}
