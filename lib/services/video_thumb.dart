import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:video_thumbnail/video_thumbnail.dart';

/// Путь к кэшированному превью видео: рядом с файлом, суффикс `.thumb.jpg`.
String thumbPathFor(String videoPath) => '$videoPath.thumb.jpg';

/// Возвращает путь к JPEG-превью видео, генерируя его при первом вызове.
///
/// - Android/iOS — через пакет `video_thumbnail`;
/// - Linux/macOS — через системный `ffmpeg`, на macOS без `ffmpeg` —
///   через `qlmanage` + `sips` (Quick Look);
/// - прочие платформы — null.
///
/// Ошибки не пробрасываются: при неудаче возвращается null,
/// и UI показывает обычную иконку.
Future<String?> ensureVideoThumb(String videoPath) async {
  final thumb = thumbPathFor(videoPath);
  // Уже сгенерировано ранее — отдаём из кэша.
  if (File(thumb).existsSync()) return thumb;
  if (!File(videoPath).existsSync()) return null;

  try {
    if (Platform.isAndroid || Platform.isIOS) {
      final out = await VideoThumbnail.thumbnailFile(
        video: videoPath,
        thumbnailPath: p.dirname(videoPath),
        imageFormat: ImageFormat.JPEG,
        maxWidth: 128,
        quality: 70,
      );
      if (out == null) return null;
      // Пакет пишет во временный файл — переносим в кэш рядом с видео.
      final f = File(out);
      if (!f.existsSync()) return null;
      if (p.equals(out, thumb)) return thumb;
      await f.copy(thumb);
      return thumb;
    }

    if (Platform.isLinux || Platform.isMacOS) {
      if (await _ffmpegThumb(videoPath, thumb)) return thumb;
      if (Platform.isMacOS && await _quickLookThumb(videoPath, thumb)) {
        return thumb;
      }
    }
  } catch (e) {
    debugPrint('ensureVideoThumb error: $e');
  }
  return null;
}

/// Превью через системный `ffmpeg` (кадр на 1-й секунде, ширина 128 px).
Future<bool> _ffmpegThumb(String videoPath, String thumb) async {
  try {
    final r = await Process.run('ffmpeg', [
      '-y',
      '-ss',
      '1',
      '-i',
      videoPath,
      '-frames:v',
      '1',
      '-vf',
      'scale=128:-1',
      thumb,
    ]);
    if (r.exitCode == 0 && File(thumb).existsSync()) return true;
    debugPrint('ffmpeg thumb failed (${r.exitCode}): ${r.stderr}');
  } catch (e) {
    // ffmpeg не установлен — на macOS попробуем Quick Look.
    debugPrint('ffmpeg thumb error: $e');
  }
  return false;
}

/// Превью через Quick Look (`qlmanage`), затем конвертация PNG → JPEG (`sips`).
/// Встроенные утилиты macOS, внешние зависимости не нужны.
Future<bool> _quickLookThumb(String videoPath, String thumb) async {
  Directory? tmp;
  try {
    tmp = await Directory.systemTemp.createTemp('tiho_thumb_');
    final r = await Process.run('qlmanage', [
      '-t',
      '-s',
      '256',
      '-o',
      tmp.path,
      videoPath,
    ]);
    final png = File(p.join(tmp.path, '${p.basename(videoPath)}.png'));
    if (r.exitCode != 0 || !png.existsSync()) {
      debugPrint('qlmanage thumb failed (${r.exitCode}): ${r.stderr}');
      return false;
    }
    final s = await Process.run('sips', [
      '-s',
      'format',
      'jpeg',
      '-Z',
      '128',
      png.path,
      '--out',
      thumb,
    ]);
    if (s.exitCode == 0 && File(thumb).existsSync()) return true;
    // sips не сработал — PNG тоже декодируется Image.file, кладём как есть.
    await png.copy(thumb);
    return File(thumb).existsSync();
  } catch (e) {
    debugPrint('QuickLook thumb error: $e');
    return false;
  } finally {
    try {
      await tmp?.delete(recursive: true);
    } catch (_) {}
  }
}
