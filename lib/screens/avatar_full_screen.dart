import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../data/avatar_versions.dart';
import '../data/database.dart';
import '../providers/auth_provider.dart';
import '../providers/avatar_cache_provider.dart';
import '../providers/data_providers.dart';
import '../providers/profiles_provider.dart';
import '../providers/server_config_provider.dart';
import '../services/avatar_service.dart';
import 'chat_list_screen.dart' show chatsProvider;

/// Чёрный экран с аватаркой и крестиком (без апскейла).
///
/// Картинка рисуется **1:1 в физических пикселях**: `scale` = devicePixelRatio,
/// поэтому intrinsic-размер = пиксели / dpr (логические dp). На телефоне
/// 1080 px аватарка 1024×1024 занимает почти всю ширину и остаётся чёткой,
/// на большом окне десктопа не растягивается. Если картинка не влезла в
/// экран — `BoxFit.contain` её уменьшит. Зума нет: он только увеличивал бы
/// (мылил) картинку.
class AvatarViewer extends StatelessWidget {
  const AvatarViewer({super.key, required this.path});

  /// Путь к файлу аватарки в кэше.
  final String path;

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // Тап по фону закрывает просмотр (как в Телеграме).
          Positioned.fill(
            child: GestureDetector(
              key: const Key('avatar-full-backdrop'),
              behavior: HitTestBehavior.opaque,
              onTap: () => Navigator.of(context).maybePop(),
              child: const ColoredBox(color: Colors.black),
            ),
          ),
          Center(
            child: Image.file(
              File(path),
              key: const Key('avatar-full-image'),
              // Масштаб = dpr → 1:1 в физических пикселях (без апскейла).
              scale: dpr,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => const Icon(
                Icons.broken_image_outlined,
                color: Colors.white54,
                size: 64,
              ),
            ),
          ),
          SafeArea(
            child: Align(
              alignment: Alignment.topRight,
              child: IconButton(
                key: const Key('avatar-full-close'),
                tooltip: 'Закрыть',
                icon: const Icon(Icons.close, color: Colors.white),
                onPressed: () => Navigator.of(context).maybePop(),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Полноэкранный просмотр аватарки пользователя или группы.
///
/// Открывается по тапу: аватарка отправителя в ленте группы или аватарка в
/// шапке чата (1:1 и группа). Версия берётся из локальной БД (та же логика,
/// что у `UserAvatar`/`GroupAvatar`), файл — из кэша аватарок; если файла
/// ещё нет, он докачивается (спиннер). Пустая версия — показывать нечего
/// (вызывающий не должен открывать экран).
class AvatarFullScreen extends ConsumerStatefulWidget {
  const AvatarFullScreen({super.key, this.clientId, this.chatId})
    : assert(
        (clientId == null) != (chatId == null),
        'нужно указать ровно одно: clientId или chatId',
      );

  /// Пользователь: аватарка из профиля.
  final String? clientId;

  /// Группа: аватарка из чата.
  final String? chatId;

  @override
  ConsumerState<AvatarFullScreen> createState() => _AvatarFullScreenState();
}

class _AvatarFullScreenState extends ConsumerState<AvatarFullScreen> {
  /// Версия, для которой уже запущено скачивание (защита от дублей).
  String? _downloadingVersion;

  Future<String?> _token() async {
    try {
      return await ref
          .read(secureStorageProvider)
          .read(key: 'token_$kClientSlot');
    } catch (_) {
      return null;
    }
  }

  /// Версия аватарки для показа ('' — аватарки нет).
  String _version() {
    final clientId = widget.clientId;
    if (clientId != null) {
      final profiles = ref.watch(profilesProvider).value ?? const {};
      final profile = profiles[clientId];
      if (profile == null) return '';
      return displayVersion(
        profile.avatarVersion,
        profile.lastKnownAvatarVersion,
      );
    }
    final chats = ref.watch(chatsProvider).value ?? const <Chat>[];
    for (final c in chats) {
      if (c.chatId == widget.chatId) {
        return displayVersion(c.avatarVersion, c.lastKnownAvatarVersion);
      }
    }
    return '';
  }

  /// Скачать аватарку в кэш (если её там нет) и перерисоваться.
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
    final version = _version();
    // Каталог кэша аватарок (провайдер — чтобы тесты могли его подменить).
    final dir = ref.watch(avatarCacheDirProvider).value;
    String? path;
    if (dir != null && version.isNotEmpty) {
      final f = File(p.join(dir, '$version.jpg'));
      if (f.existsSync()) path = f.path;
    }
    if (path == null && version.isNotEmpty) {
      // Файла нет — качаем в фоне (после кадра, чтобы не трогать провайдеры
      // во время build).
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _downloadIfNeeded(version);
      });
    }
    if (path != null) return AvatarViewer(path: path);

    // Файла ещё нет: спиннер ожидания. Пустая версия — заглушка (экран
    // обычно не открывают, но подстрахуемся от пустого чёрного экрана).
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Center(
            child: version.isEmpty
                ? const Text(
                    'Нет аватарки',
                    style: TextStyle(color: Colors.white70, fontSize: 18),
                  )
                : const CircularProgressIndicator(),
          ),
          SafeArea(
            child: Align(
              alignment: Alignment.topRight,
              child: IconButton(
                key: const Key('avatar-full-close'),
                tooltip: 'Закрыть',
                icon: const Icon(Icons.close, color: Colors.white),
                onPressed: () => Navigator.of(context).maybePop(),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
