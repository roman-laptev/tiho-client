import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

const String _kHttpBase = String.fromEnvironment(
  'HTTP_URL',
  defaultValue: 'http://127.0.0.1:8080',
);

/// Размер аватарки на клиенте (квадрат 1024×1024).
///
/// 512×512 хватало для UI (шапка/лента), но не для полноэкранного показа:
/// на телефоне 1080 px ширины это апскейл ×2, на десктопе — до ×3.75.
const int kAvatarSize = 1024;

/// Лимит размера файла аватарки на сервере (`media.MaxAvatarBytes`, 512 КБ).
/// Клиент подстраховывается: если JPEG больше — пережимает качество ниже,
/// чтобы не получить 413.
const int kAvatarMaxBytes = 512 * 1024;

/// Сервис аватарок: сжатие, загрузка на сервер и кэш на диске.
///
/// Кэш: `<appSupport>/avatars/<version>.jpg`, где version — sha256 содержимого
/// (его возвращает сервер в `avatar_version`). Файл в кэше показываем всегда,
/// даже если сервер обнулил версию (деградация, см. PROJECT_MEMORY).
class AvatarService {
  /// [baseUrl] — адрес сервера с экрана логина. Без него используется
  /// `_kHttpBase` (дефолт из `--dart-define`; нужен тестам и кэш-методам,
  /// которым сеть не требуется).
  AvatarService({required this.token, String? baseUrl})
    : _base = baseUrl ?? _kHttpBase;

  final String token;

  /// База HTTP-запросов (`PUT/GET /avatar`).
  final String _base;

  Map<String, String> get _headers => {'Authorization': 'Bearer $token'};

  /// Каталог кэша аватарок.
  Future<Directory> _cacheDir() async {
    final dir = await getApplicationSupportDirectory();
    final avatars = Directory(p.join(dir.path, 'avatars'));
    await avatars.create(recursive: true);
    return avatars;
  }

  /// Публичный доступ к каталогу кэша (для поиска «любой» аватарки).
  Future<Directory> cacheDir() => _cacheDir();

  /// Путь к закэшированной аватарке по версии (или null, если нет).
  Future<String?> cachedPath(String version) async {
    if (version.isEmpty) return null;
    final dir = await _cacheDir();
    final file = File(p.join(dir.path, '$version.jpg'));
    return await file.exists() ? file.path : null;
  }

  /// Сжать картинку до квадрата [kAvatarSize]×[kAvatarSize] JPEG.
  /// Возвращает байты JPEG или null при ошибке декодирования.
  static Uint8List? compressToJpeg(Uint8List bytes) {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return null;
    // Кроп по центру до квадрата, затем ресайз до kAvatarSize.
    final side = decoded.width < decoded.height
        ? decoded.width
        : decoded.height;
    final x = (decoded.width - side) ~/ 2;
    final y = (decoded.height - side) ~/ 2;
    final square = img.copyCrop(decoded, x: x, y: y, width: side, height: side);
    final resized = img.copyResize(
      square,
      width: kAvatarSize,
      height: kAvatarSize,
      interpolation: img.Interpolation.average,
    );
    return encodeAvatarJpeg(resized);
  }

  /// Кодирует квадратную картинку в JPEG, подбирая качество/размер так, чтобы
  /// результат уложился в лимит сервера [kAvatarMaxBytes] (иначе сервер вернёт
  /// 413).
  ///
  /// Сначала полный размер [kAvatarSize] с q85; если не влезло — ниже
  /// качество (q80, q75), затем меньше сторона (768, 640, 512). Типичное фото
  /// останавливается на первом шаге, а очень шумный кадр не ломает загрузку.
  /// Последний вариант отдаём как есть (вызывающий покажет ошибку загрузки,
  /// но пустоту не отдаём).
  static Uint8List encodeAvatarJpeg(img.Image square) {
    const steps = <({int side, int quality})>[
      (side: kAvatarSize, quality: 85),
      (side: kAvatarSize, quality: 80),
      (side: kAvatarSize, quality: 75),
      (side: 768, quality: 80),
      (side: 768, quality: 75),
      (side: 640, quality: 75),
      (side: 512, quality: 75),
    ];
    var out = Uint8List(0);
    for (final step in steps) {
      final image = square.width == step.side
          ? square
          : img.copyResize(
              square,
              width: step.side,
              height: step.side,
              interpolation: img.Interpolation.average,
            );
      out = Uint8List.fromList(img.encodeJpg(image, quality: step.quality));
      if (out.length <= kAvatarMaxBytes) return out;
    }
    return out;
  }

  /// Загрузить аватарку на сервер (`PUT /avatar`).
  /// [chatId] != null — аватарка группы (`PUT /avatar?chat_id=...`).
  /// Возвращает `avatar_version` (sha256) или null при ошибке.
  Future<String?> upload(Uint8List jpegBytes, {String? chatId}) async {
    try {
      final uri = chatId == null
          ? Uri.parse('$_base/avatar')
          : Uri.parse(
              '$_base/avatar',
            ).replace(queryParameters: {'chat_id': chatId});
      final resp = await http.put(
        uri,
        headers: {..._headers, 'Content-Type': 'image/jpeg'},
        body: jpegBytes,
      );
      if (resp.statusCode != 200) return null;
      // Ответ: {"avatar_version":"<sha256>"}.
      final body = resp.body;
      final match = RegExp(
        r'"avatar_version"\s*:\s*"([^"]+)"',
      ).firstMatch(body);
      final version = match?.group(1);
      if (version == null || version.isEmpty) return null;
      // Кладём в кэш сразу, чтобы не качать обратно.
      final dir = await _cacheDir();
      final file = File(p.join(dir.path, '$version.jpg'));
      await file.writeAsBytes(jpegBytes);
      return version;
    } catch (_) {
      return null;
    }
  }

  /// Суммарный размер всех файлов аватарок в кэше (в байтах).
  Future<int> cacheSizeBytes() async {
    try {
      final dir = await _cacheDir();
      var total = 0;
      await for (final e in dir.list()) {
        if (e is File && e.path.endsWith('.jpg')) {
          total += await e.length();
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// Удаляет из кэша «мёртвые» аватарки — файлы, чьей версии нет в
  /// [liveVersions]. Трогает только файлы вида `<sha256>.jpg`, остальное
  /// (чужие/непонятные файлы) не удаляет.
  ///
  /// Возвращает число удалённых файлов и освобождённые байты.
  Future<({int deleted, int freedBytes})> clearUnused(
    Set<String> liveVersions,
  ) async {
    var deleted = 0;
    var freed = 0;
    try {
      final dir = await _cacheDir();
      // Имя файла аватарки: 64 hex-символа + ".jpg".
      final nameRe = RegExp(r'^([0-9a-f]{64})\.jpg$');
      await for (final e in dir.list()) {
        if (e is! File) continue;
        final name = p.basename(e.path);
        final m = nameRe.firstMatch(name);
        if (m == null) continue;
        final version = m.group(1)!;
        if (liveVersions.contains(version)) continue;
        try {
          final size = await e.length();
          await e.delete();
          deleted++;
          freed += size;
        } catch (_) {
          // Не смогли удалить один файл — продолжаем с остальными.
        }
      }
    } catch (_) {
      // Каталог недоступен — возвращаем то, что успели.
    }
    return (deleted: deleted, freedBytes: freed);
  }

  /// Скачать аватарку по версии в кэш. Возвращает локальный путь или null.
  Future<String?> download(String version) async {
    if (version.isEmpty) return null;
    final cached = await cachedPath(version);
    if (cached != null) return cached;
    try {
      // Аватарки качаются отдельным эндпоинтом (доступ по общему чату),
      // а не через /media/ (там проверка по MemStore, аватарки не учтены).
      final resp = await http.get(
        Uri.parse('$_base/avatar/$version'),
        headers: _headers,
      );
      if (resp.statusCode != 200) return null;
      final dir = await _cacheDir();
      final file = File(p.join(dir.path, '$version.jpg'));
      await file.writeAsBytes(resp.bodyBytes);
      return file.path;
    } catch (_) {
      return null;
    }
  }
}
