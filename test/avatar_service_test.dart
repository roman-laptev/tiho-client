import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:messenger_client/services/avatar_service.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// Фейковый PathProvider: возвращает временный каталог, чтобы `_cacheDir()`
/// работал в юнит-тестах без платформенного канала.
class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

/// 64 hex-символа — формат имени файла аватарки в кэше.
/// [seed] — любая строка; берём её hex-код, чтобы имя было валидным.
String _version(String seed) {
  final hex = seed.codeUnits.map((c) => c.toRadixString(16)).join();
  return hex.padRight(64, '0').substring(0, 64);
}

void main() {
  late Directory tmp;
  late Directory cacheDir;
  late AvatarService svc;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('avatar_test_');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    svc = AvatarService(token: 'test-token');
    // _cacheDir() создаёт <root>/avatars — получаем его же через сервис.
    cacheDir = await svc.cacheDir();
  });

  tearDown(() async {
    if (await tmp.exists()) {
      await tmp.delete(recursive: true);
    }
  });

  /// Создаёт файл в кэше с заданным именем и размером.
  Future<File> writeCacheFile(String name, int size) async {
    final f = File(p.join(cacheDir.path, name));
    await f.writeAsBytes(List<int>.filled(size, 0));
    return f;
  }

  group('cachedPath', () {
    test('пустая версия → null', () async {
      expect(await svc.cachedPath(''), isNull);
    });

    test('нет файла → null', () async {
      expect(await svc.cachedPath(_version('a')), isNull);
    });

    test('файл есть → путь', () async {
      final v = _version('b');
      final f = await writeCacheFile('$v.jpg', 10);
      expect(await svc.cachedPath(v), f.path);
    });
  });

  group('cacheSizeBytes', () {
    test('пустой кэш → 0', () async {
      expect(await svc.cacheSizeBytes(), 0);
    });

    test('суммирует только *.jpg', () async {
      await writeCacheFile('${_version('c')}.jpg', 100);
      await writeCacheFile('${_version('d')}.jpg', 50);
      // Не-jpg файл не должен учитываться.
      await writeCacheFile('notes.txt', 999);
      expect(await svc.cacheSizeBytes(), 150);
    });
  });

  group('clearUnused', () {
    test('удаляет мёртвые, сохраняет живые', () async {
      final live = _version('e');
      final dead = _version('f');
      final liveFile = await writeCacheFile('$live.jpg', 100);
      final deadFile = await writeCacheFile('$dead.jpg', 40);

      final res = await svc.clearUnused({live});

      expect(res.deleted, 1);
      expect(res.freedBytes, 40);
      expect(await liveFile.exists(), isTrue);
      expect(await deadFile.exists(), isFalse);
    });

    test('не трогает файлы с «неправильными» именами', () async {
      // Не 64 hex — чужой/непонятный файл, удалять нельзя.
      final odd = await writeCacheFile('avatar.jpg', 10);
      final short = await writeCacheFile('abc.jpg', 10);
      final upper = await writeCacheFile('${'A' * 64}.jpg', 10);

      final res = await svc.clearUnused(<String>{});

      expect(res.deleted, 0);
      expect(res.freedBytes, 0);
      expect(await odd.exists(), isTrue);
      expect(await short.exists(), isTrue);
      expect(await upper.exists(), isTrue);
    });

    test('пустой liveVersions удаляет все валидные файлы', () async {
      await writeCacheFile('${_version('g')}.jpg', 10);
      await writeCacheFile('${_version('h')}.jpg', 20);

      final res = await svc.clearUnused(<String>{});

      expect(res.deleted, 2);
      expect(res.freedBytes, 30);
    });

    test('все версии живые → ничего не удаляется', () async {
      final a = _version('i');
      final b = _version('j');
      await writeCacheFile('$a.jpg', 10);
      await writeCacheFile('$b.jpg', 10);

      final res = await svc.clearUnused({a, b});

      expect(res.deleted, 0);
      expect(res.freedBytes, 0);
    });
  });

  group('download', () {
    test('пустая версия → null', () async {
      expect(await svc.download(''), isNull);
    });

    test('файл уже в кэше → путь без сети', () async {
      final v = _version('k');
      final f = await writeCacheFile('$v.jpg', 10);
      // Если бы пошёл в сеть, тест упал бы по таймауту/ошибке.
      expect(await svc.download(v), f.path);
    });
  });

  group('compressToJpeg', () {
    test('неквадратная картинка → квадрат kAvatarSize×kAvatarSize', () {
      // Аватарка нужна крупной (1024) для полноэкранного показа.
      final src = img.Image(width: 800, height: 400);
      final out = AvatarService.compressToJpeg(img.encodeJpg(src, quality: 80));

      expect(out, isNotNull);
      final decoded = img.decodeImage(out!)!;
      expect(decoded.width, kAvatarSize);
      expect(decoded.height, kAvatarSize);
      expect(kAvatarSize, 1024);
      expect(out.length, lessThanOrEqualTo(kAvatarMaxBytes));
    });

    test('шумный кадр 1024² укладывается в лимит сервера', () {
      // Худший случай для JPEG (случайный шум): q85 не влезает в 512 КБ,
      // поэтому кодировщик снижает качество/сторону, но лимит соблюдает.
      final noisy = _noiseImage(kAvatarSize);
      final out = AvatarService.encodeAvatarJpeg(noisy);

      expect(out.length, lessThanOrEqualTo(kAvatarMaxBytes));
      final decoded = img.decodeImage(out)!;
      // Квадрат сохранён на любом шаге подбора.
      expect(decoded.width, decoded.height);
    });

    test('битые байты → null (не падаем)', () {
      expect(
        AvatarService.compressToJpeg(Uint8List.fromList(const [1, 2, 3])),
        isNull,
      );
    });
  });
}

/// Квадратная картинка из случайного шума — «худший случай» сжатия JPEG.
img.Image _noiseImage(int side) {
  final rnd = math.Random(42);
  final image = img.Image(width: side, height: side);
  for (var y = 0; y < side; y++) {
    for (var x = 0; x < side; x++) {
      image.setPixelRgb(
        x,
        y,
        rnd.nextInt(256),
        rnd.nextInt(256),
        rnd.nextInt(256),
      );
    }
  }
  return image;
}
