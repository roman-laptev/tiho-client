import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/providers/theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Тесты выбора темы (`ThemeNotifier`).
///
/// Тёмная тема — тема по умолчанию: без сохранённого выбора (чистая
/// установка) приложение стартует в тёмной теме, а явный выбор пользователя
/// в настройках (`dark_theme` в prefs) имеет приоритет.

/// Даёт завершиться асинхронной загрузке prefs в `ThemeNotifier`.
Future<void> _settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Контейнер с реальным `ThemeNotifier` (prefs подменены моком).
ProviderContainer _container() {
  final c = ProviderContainer();
  addTearDown(c.dispose);
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('без сохранённого выбора (первый запуск) — тёмная тема', () async {
    SharedPreferences.setMockInitialValues({});
    final c = _container();

    // Сразу после создания — уже тёмная (нет мигания светлой темой).
    expect(c.read(themeProvider), ThemeMode.dark);
    await _settle();
    // После чтения prefs дефолт тот же.
    expect(c.read(themeProvider), ThemeMode.dark);
  });

  test('сохранённый выбор «светлая» — светлая тема', () async {
    SharedPreferences.setMockInitialValues({'dark_theme': false});
    final c = _container();

    expect(c.read(themeProvider), ThemeMode.dark);
    await _settle();
    expect(c.read(themeProvider), ThemeMode.light);
  });

  test('сохранённый выбор «тёмная» — тёмная тема', () async {
    SharedPreferences.setMockInitialValues({'dark_theme': true});
    final c = _container();

    await _settle();
    expect(c.read(themeProvider), ThemeMode.dark);
  });

  test('setDark переключает тему и сохраняет выбор в prefs', () async {
    SharedPreferences.setMockInitialValues({});
    final c = _container();
    final notifier = c.read(themeProvider.notifier);
    await _settle();

    await notifier.setDark(false);
    expect(c.read(themeProvider), ThemeMode.light);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('dark_theme'), isFalse);

    await notifier.setDark(true);
    expect(c.read(themeProvider), ThemeMode.dark);
    expect(prefs.getBool('dark_theme'), isTrue);
  });

  test('toggle: тёмная → светлая → тёмная', () async {
    SharedPreferences.setMockInitialValues({});
    final c = _container();
    final notifier = c.read(themeProvider.notifier);
    await _settle();

    await notifier.toggle();
    expect(c.read(themeProvider), ThemeMode.light);

    await notifier.toggle();
    expect(c.read(themeProvider), ThemeMode.dark);
  });
}
