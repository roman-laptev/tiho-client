import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../data/avatar_versions.dart';
import '../providers/auth_provider.dart';
import '../providers/data_providers.dart';
import '../providers/server_config_provider.dart';
import '../providers/profiles_provider.dart';
import '../services/avatar_service.dart';
import 'avatar_colors.dart';

/// Круглая аватарка пользователя.
///
/// Логика (см. PROJECT_MEMORY, «Аватарки»):
/// - путь к файлу вычисляется синхронно из `avatar_version` прямо в build —
///   поэтому смена версии сразу отражается в UI (без гонок с async-загрузкой);
/// - если файла по версии нет в кэше — качаем в фоне и перерисовываемся;
/// - если версии нет — заглушка (первая буква имени).
class UserAvatar extends ConsumerStatefulWidget {
  const UserAvatar({super.key, required this.clientId, this.radius = 20});

  final String clientId;
  final double radius;

  @override
  ConsumerState<UserAvatar> createState() => _UserAvatarState();
}

class _UserAvatarState extends ConsumerState<UserAvatar> {
  /// Каталог кэша аватарок (получаем один раз, он не меняется).
  String? _cacheDirPath;

  /// Версия, для которой уже запущено скачивание (защита от дублей).
  String? _downloadingVersion;

  @override
  void initState() {
    super.initState();
    // Каталог кэша нужен для синхронной проверки файла в build. Ошибку
    // платформенного канала (например, в тестах) глотаем — останется заглушка.
    AvatarService(token: '')
        .cacheDir()
        .then((d) {
          if (mounted) setState(() => _cacheDirPath = d.path);
        })
        .catchError((_) {});
  }

  Future<String?> _token() async {
    try {
      return await ref
          .read(secureStorageProvider)
          .read(key: 'token_$kClientSlot');
    } catch (_) {
      return null;
    }
  }

  /// Синхронный путь к закэшированной аватарке по версии (или null).
  String? _cachedPathSync(String version) {
    final dir = _cacheDirPath;
    if (dir == null || version.isEmpty) return null;
    final f = File(p.join(dir, '$version.jpg'));
    return f.existsSync() ? f.path : null;
  }

  /// Скачать аватарку в кэш (если её там нет). После скачивания
  /// вызываем setState — build пересчитает путь и покажет картинку.
  Future<void> _downloadIfNeeded(String version) async {
    if (version.isEmpty || _downloadingVersion == version) return;
    _downloadingVersion = version;
    final token = await _token();
    if (token == null) return;
    final svc = AvatarService(
      token: token,
      baseUrl: ref.read(httpBaseProvider),
    );
    final cached = await svc.cachedPath(version);
    if (cached == null) {
      await svc.download(version);
    }
    if (!mounted) return;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final profiles = ref.watch(profilesProvider).value ?? const {};
    final name = displayNameOf(profiles, widget.clientId);
    final letter = name.isEmpty ? '?' : name.characters.first.toUpperCase();
    // Версия для показа: текущая, а если сервер прислал пустую (потеря
    // данных) — последняя известная, чтобы не терять картинку из кэша.
    final profile = profiles[widget.clientId];
    final version = profile == null
        ? ''
        : displayVersion(profile.avatarVersion, profile.lastKnownAvatarVersion);

    // Путь вычисляем синхронно из версии — без локального состояния,
    // чтобы смена версии сразу отражалась в UI.
    final path = _cachedPathSync(version);
    if (path == null && version.isNotEmpty) {
      // Файла нет — качаем в фоне (после кадра, чтобы не трогать
      // провайдеры во время build).
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _downloadIfNeeded(version);
      });
    }

    final size = widget.radius * 2;

    return ClipOval(
      child: SizedBox(
        width: size,
        height: size,
        child: path != null
            ? Image.file(
                File(path),
                width: size,
                height: size,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => _placeholder(letter, size),
              )
            : _placeholder(letter, size),
      ),
    );
  }

  /// Заглушка: буква на цвете по `client_id` (цвет детерминированный,
  /// буква белая — палитра подобрана под белый текст, см. avatar_colors).
  Widget _placeholder(String letter, double size) {
    return Container(
      width: size,
      height: size,
      color: avatarColorFor(widget.clientId),
      alignment: Alignment.center,
      child: Text(
        letter,
        // Аватарка уже масштабируется вместе со шрифтом, поэтому букву
        // дополнительно не масштабируем (иначе она растёт «в квадрате»).
        textScaler: TextScaler.noScaling,
        style: TextStyle(
          fontSize: size * 0.45,
          fontWeight: FontWeight.w600,
          color: Colors.white,
        ),
      ),
    );
  }
}
