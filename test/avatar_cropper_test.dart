import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:messenger_client/widgets/avatar_cropper.dart';
import 'package:path/path.dart' as p;

/// Регресс-тест красного экрана в кропе аватарки.
///
/// Окно шириной 606 px даёт рамку `_frameSize = 606 * 0.8 = 484.8`.
/// Картинка 101×101 → стартовый масштаб 484.8 / 101 = 4.8, а
/// `w = 101 * 4.8 = 484.79999999999995` — на 1 ulp меньше рамки.
/// До фикса `_clampOffset` считал `maxX = (w - _frameSize) / 2 < 0` и звал
/// `clamp(-maxX, maxX)` с lower > upper → `ArgumentError`
/// («Invalid argument(s): 2.842170943040401e-14») → красный экран.
void main() {
  testWidgets('кроп не падает, когда ширина картинки на 1 ulp меньше рамки', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(606, 822);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // Маленькая квадратная картинка 101×101 (как у пользователя).
    // Реальный IO (создание файла) — только в зоне настоящего времени,
    // иначе Future не завершится в fake-async зоне testWidgets.
    late final File file;
    await tester.runAsync(() async {
      final dir = Directory.systemTemp.createTempSync('avatar_cropper_test_');
      addTearDown(() => dir.deleteSync(recursive: true));
      file = File(p.join(dir.path, 'photo.jpg'));
      final image = img.Image(width: 101, height: 101);
      await file.writeAsBytes(img.encodeJpg(image, quality: 80));
    });

    await tester.pumpWidget(MaterialApp(home: AvatarCropper(file: file)));
    // Даём _load() дочитать файл: реальный IO завершается только в зоне
    // настоящего времени (runAsync), а setState применяем следующим pump.
    for (var i = 0; i < 5 && find.byType(Image).evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
    }

    expect(tester.takeException(), isNull);
    expect(find.text('Аватарка'), findsOneWidget);
    // Картинка загрузилась: вместо крутилки — сам кроп (Image.file).
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byType(Image), findsOneWidget);
  });
}
