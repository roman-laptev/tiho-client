import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:messenger_client/providers/photo_quality_provider.dart';
import 'package:messenger_client/services/photo_compress_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Тесты подготовки фото к отправке (без сети и UI):
/// - HD/SD уменьшают длинную сторону и укладываются в лимит веса;
/// - «Без сжатия» пиксели не трогает;
/// - маленькие фото не перекодируются (быстрый путь);
/// - EXIF/метаданные вычищаются, поворот из EXIF запекается;
/// - PNG с прозрачностью остаётся PNG;
/// - настройки по умолчанию: HD + удаление EXIF.

/// Плавный градиент (хорошо сжимается) заданного размера в JPEG.
Uint8List _jpeg(
  int width,
  int height, {
  int? orientation,
  bool metadata = false,
  int quality = 90,
}) {
  final buf = Uint8List(width * height * 3);
  var i = 0;
  for (var y = 0; y < height; y++) {
    final g = (y * 255) ~/ height;
    for (var x = 0; x < width; x++) {
      buf[i++] = (x * 255) ~/ width;
      buf[i++] = g;
      buf[i++] = 128;
    }
  }
  final image = img.Image.fromBytes(
    width: width,
    height: height,
    bytes: buf.buffer,
    numChannels: 3,
    order: img.ChannelOrder.rgb,
  );
  if (orientation != null) {
    image.exif.imageIfd.orientation = orientation;
  }
  if (metadata) {
    image.exif.imageIfd
      ..make = 'Canon'
      ..model = 'EOS R5'
      ..software = 'firmware-1.2.3';
  }
  return img.encodeJpg(image, quality: quality);
}

/// Полупрозрачный PNG заданного размера (альфа = 128).
Uint8List _pngWithAlpha(int width, int height) {
  final buf = Uint8List(width * height * 4);
  var i = 0;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      buf[i++] = (x * 255) ~/ width;
      buf[i++] = (y * 255) ~/ height;
      buf[i++] = 64;
      buf[i++] = 128;
    }
  }
  final image = img.Image.fromBytes(
    width: width,
    height: height,
    bytes: buf.buffer,
    numChannels: 4,
    order: img.ChannelOrder.rgba,
  );
  return img.encodePng(image);
}

/// Есть ли в JPEG сегмент EXIF (сигнатура «Exif\0\0»).
///
/// Пакет `image` при декодировании JPEG запекает ориентацию в пиксели и
/// очищает тег, поэтому `image.exif.isEmpty` тут не годится — смотрим байты.
bool _hasExif(Uint8List bytes) {
  const sig = [0x45, 0x78, 0x69, 0x66, 0x00, 0x00];
  for (var i = 0; i + sig.length <= bytes.length; i++) {
    var ok = true;
    for (var k = 0; k < sig.length; k++) {
      if (bytes[i + k] != sig[k]) {
        ok = false;
        break;
      }
    }
    if (ok) return true;
  }
  return false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Тяжёлые исходники готовим один раз: 4000×3000 ~12 МП.
  late Uint8List bigJpeg;
  late Uint8List rotatedJpeg;

  setUpAll(() {
    bigJpeg = _jpeg(4000, 3000);
    // orientation=6 — поворот на 90°: камера сняла «портрет».
    rotatedJpeg = _jpeg(4000, 3000, orientation: 6);
  });

  group('сжатие HD/SD', () {
    test('HD: длинная сторона 3072, вес ≤ 3 МБ', () async {
      final p = await preparePhotoForSend(
        bytes: bigJpeg,
        mime: 'image/jpeg',
        quality: PhotoQuality.hd,
        stripExif: true,
      );

      expect(p, isNotNull);
      expect(p!.compressed, isTrue);
      expect(p.mime, 'image/jpeg');
      expect(p.ext, '.jpg');
      expect(p.bytes.length, lessThan(bigJpeg.length));
      expect(p.bytes.length, lessThanOrEqualTo(PhotoQuality.hd.maxBytes));

      final out = img.decodeImage(p.bytes)!;
      expect(out.width, 3072);
      expect(out.height, 2304);
      // Метаданные после перекодирования не переносятся.
      expect(_hasExif(p.bytes), isFalse);
    });

    test('SD: длинная сторона 1280, вес ≤ 400 КБ', () async {
      final p = await preparePhotoForSend(
        bytes: bigJpeg,
        mime: 'image/jpeg',
        quality: PhotoQuality.sd,
        stripExif: true,
      );

      expect(p, isNotNull);
      expect(p!.compressed, isTrue);
      expect(p.bytes.length, lessThanOrEqualTo(PhotoQuality.sd.maxBytes));

      final out = img.decodeImage(p.bytes)!;
      expect(out.width, 1280);
      expect(out.height, 960);
    });

    test('поворот из EXIF запекается в пиксели', () async {
      final p = await preparePhotoForSend(
        bytes: rotatedJpeg,
        mime: 'image/jpeg',
        quality: PhotoQuality.hd,
        stripExif: true,
      );

      final out = img.decodeImage(p!.bytes)!;
      // Исходник 4000×3000 + поворот 90° → портрет 2304×3072.
      expect(out.width, 2304);
      expect(out.height, 3072);
      expect(_hasExif(p.bytes), isFalse);
    });

    test('маленькое фото не перекодируется (быстрый путь)', () async {
      final small = _jpeg(800, 600);

      final p = await preparePhotoForSend(
        bytes: small,
        mime: 'image/jpeg',
        quality: PhotoQuality.hd,
        stripExif: false,
      );

      expect(p, isNotNull);
      expect(p!.compressed, isFalse);
      expect(p.bytes, same(small));
    });
  });

  group('режим «Без сжатия»', () {
    test('пиксели не трогаем при stripExif=false', () async {
      final src = _jpeg(900, 700);

      final p = await preparePhotoForSend(
        bytes: src,
        mime: 'image/jpeg',
        quality: PhotoQuality.none,
        stripExif: false,
      );

      expect(p, isNotNull);
      expect(p!.compressed, isFalse);
      expect(p.bytes, same(src));
    });

    test(
      'stripExif=true снимает метаданные, но сохраняет ориентацию',
      () async {
        final src = _jpeg(900, 700, orientation: 6, metadata: true);
        // В исходнике EXIF есть (ориентация + марка/модель).
        expect(_hasExif(src), isTrue);

        final p = await preparePhotoForSend(
          bytes: src,
          mime: 'image/jpeg',
          quality: PhotoQuality.none,
          stripExif: true,
        );

        expect(p!.compressed, isFalse);
        expect(p.bytes.length, lessThan(src.length));
        // Ориентация сохранена: декодер «запекает» её → портрет 700×900.
        // Потеряли бы тег — получили бы 900×700 и фото на боку.
        final out = img.decodeImage(p.bytes)!;
        expect(out.width, 700);
        expect(out.height, 900);
      },
    );

    test('stripExif=true без ориентации убирает EXIF полностью', () async {
      final src = _jpeg(900, 700, metadata: true);
      expect(_hasExif(src), isTrue);

      final p = await preparePhotoForSend(
        bytes: src,
        mime: 'image/jpeg',
        quality: PhotoQuality.none,
        stripExif: true,
      );

      expect(p!.bytes.length, lessThan(src.length));
      expect(_hasExif(p.bytes), isFalse);
      final out = img.decodeImage(p.bytes)!;
      expect(out.width, 900);
      expect(out.height, 700);
    });

    test(
      'stripExif=false при слишком большом фото всё равно сжимает',
      () async {
        final p = await preparePhotoForSend(
          bytes: bigJpeg,
          mime: 'image/jpeg',
          quality: PhotoQuality.hd,
          stripExif: false,
        );

        expect(p!.compressed, isTrue);
        expect(img.decodeImage(p.bytes)!.width, 3072);
      },
    );
  });

  group('запасной путь (нативный кодек)', () {
    test('уменьшает фото и кодирует JPEG без метаданных', () async {
      final src = _jpeg(2000, 1500, orientation: 6);

      final p = await compressWithFlutterCodec(
        bytes: src,
        maxSide: 1280,
        jpegQuality: 78,
        maxBytes: 400 * 1024,
      );

      expect(p, isNotNull);
      expect(p!.compressed, isTrue);
      expect(p.mime, 'image/jpeg');
      expect(_hasExif(p.bytes), isFalse);

      // Исходник 2000×1500 + поворот 90° → портрет 960×1280.
      final out = img.decodeImage(p.bytes)!;
      expect(out.width, 960);
      expect(out.height, 1280);
      expect(p.bytes.length, lessThanOrEqualTo(400 * 1024));
    });

    test('битые байты → null (вызывающий отправит оригинал)', () async {
      final p = await compressWithFlutterCodec(
        bytes: Uint8List.fromList([1, 2, 3, 4, 5]),
        maxSide: 1280,
        jpegQuality: 78,
        maxBytes: 400 * 1024,
      );
      expect(p, isNull);
    });
  });

  group('форматы и метаданные', () {
    test('PNG с прозрачностью остаётся PNG', () async {
      final src = _pngWithAlpha(1600, 1200);

      final p = await preparePhotoForSend(
        bytes: src,
        mime: 'image/png',
        quality: PhotoQuality.sd,
        stripExif: true,
      );

      expect(p, isNotNull);
      expect(p!.mime, 'image/png');
      expect(p.ext, '.png');
      final out = img.decodeImage(p.bytes)!;
      expect(out.hasAlpha, isTrue);
      expect(out.width, 1280);
      expect(out.height, 960);
    });

    test('PNG: текстовые чанки снимаются без перекодирования', () async {
      final base = img.decodeImage(_pngWithAlpha(300, 200))!;
      base.textData = {'Comment': 'secret'};
      final src = img.encodePng(base);

      final p = await preparePhotoForSend(
        bytes: src,
        mime: 'image/png',
        quality: PhotoQuality.none,
        stripExif: true,
      );

      expect(p!.compressed, isFalse);
      expect(p.bytes.length, lessThan(src.length));
      final out = img.decodeImage(p.bytes)!;
      expect(out.width, 300);
      expect(out.textData, anyOf(isNull, isEmpty));
    });

    test('GIF и видео не трогаем', () async {
      final gif = img.encodeGif(img.Image(width: 10, height: 10));
      final gifOut = await preparePhotoForSend(
        bytes: gif,
        mime: 'image/gif',
        quality: PhotoQuality.hd,
        stripExif: true,
      );
      expect(gifOut!.compressed, isFalse);
      expect(gifOut.bytes, same(gif));

      final video = await preparePhotoForSend(
        bytes: Uint8List.fromList([1, 2, 3]),
        mime: 'video/mp4',
        quality: PhotoQuality.hd,
        stripExif: true,
      );
      // Не изображение — сжимать нечего, отдаём null (отправим как файл).
      expect(video, isNull);
    });
  });

  group('настройки', () {
    test('по умолчанию SD и удаление EXIF', () async {
      SharedPreferences.setMockInitialValues({});
      final c = ProviderContainer();
      addTearDown(c.dispose);

      expect(c.read(photoQualityProvider), PhotoQuality.sd);
      expect(c.read(stripExifProvider), isTrue);
    });

    test('выбор режима и рубильник сохраняются в prefs', () async {
      SharedPreferences.setMockInitialValues({
        'photo_quality': 'sd',
        'strip_exif': false,
      });
      final c = ProviderContainer();
      addTearDown(c.dispose);

      // Значения из prefs читаются асинхронно — сначала создаём провайдеры,
      // затем даём отработать загрузке.
      c.read(photoQualityProvider);
      c.read(stripExifProvider);
      await pumpEventQueue();

      expect(c.read(photoQualityProvider), PhotoQuality.sd);
      expect(c.read(stripExifProvider), isFalse);

      await c.read(photoQualityProvider.notifier).set(PhotoQuality.none);
      await c.read(stripExifProvider.notifier).set(true);
      expect(c.read(photoQualityProvider), PhotoQuality.none);
      expect(c.read(stripExifProvider), isTrue);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('photo_quality'), 'none');
      expect(prefs.getBool('strip_exif'), isTrue);
    });

    test('подписи и лимиты режимов', () {
      expect(PhotoQuality.values.map((e) => e.label), [
        'Без сжатия',
        'SD',
        'HD',
      ]);
      expect(PhotoQuality.hd.longSide, 3072);
      expect(PhotoQuality.hd.maxBytes, 3 * 1024 * 1024);
      expect(PhotoQuality.sd.longSide, 1280);
      expect(PhotoQuality.sd.maxBytes, 400 * 1024);
      expect(PhotoQuality.none.maxBytes, 0);
    });
  });
}
