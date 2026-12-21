import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'package:messenger_client/providers/app_version_provider.dart';
import 'package:messenger_client/services/app_version.dart';

/// Тесты подписи версии клиента (строка под «Настройками» в списке чатов).
void main() {
  test('полная подпись: версия, сборка и режим', () {
    expect(
      formatAppVersion(version: '1.2.1', buildNumber: '4', mode: 'release'),
      'ver. 1.2.1 (4) release',
    );
  });

  test('без номера сборки скобки не выводятся', () {
    expect(
      formatAppVersion(version: '1.2.1', buildNumber: '', mode: 'debug'),
      'ver. 1.2.1 debug',
    );
  });

  test('пустые значения заменяются прочерком', () {
    expect(
      formatAppVersion(version: '', buildNumber: '', mode: 'debug'),
      'ver. — debug',
    );
    expect(
      formatAppVersion(version: '  ', buildNumber: '4', mode: 'profile'),
      'ver. — (4) profile',
    );
  });

  test('режим сборки в тестах — debug', () {
    // flutter test запускает код в debug-режиме (не release/profile).
    expect(appBuildMode, 'debug');
  });

  test('провайдер берёт версию и сборку из PackageInfo', () async {
    final container = ProviderContainer(
      overrides: [
        packageInfoLoaderProvider.overrideWithValue(
          () async => PackageInfo(
            appName: 'messenger_client',
            packageName: 'com.example.messenger_client',
            version: '1.2.1',
            buildNumber: '4',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final label = await container.read(appVersionProvider.future);
    expect(label, 'ver. 1.2.1 (4) $appBuildMode');
  });

  test('ошибка загрузчика не ломает подпись', () async {
    final container = ProviderContainer(
      overrides: [
        packageInfoLoaderProvider.overrideWithValue(
          () async => throw StateError('нет канала'),
        ),
      ],
    );
    addTearDown(container.dispose);

    final label = await container.read(appVersionProvider.future);
    expect(label, 'ver. — $appBuildMode');
  });
}
