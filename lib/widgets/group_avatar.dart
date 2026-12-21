import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../data/avatar_versions.dart';
import '../data/database.dart';
import '../providers/auth_provider.dart';
import '../providers/data_providers.dart';
import '../providers/server_config_provider.dart';
import '../screens/chat_list_screen.dart' show chatsProvider;
import '../services/avatar_service.dart';
import 'avatar_colors.dart';

/// Круглая аватарка группы.
///
/// Логика та же, что у [UserAvatar], но версия берётся из таблицы `Chats`
/// (`avatarVersion`), а не из профилей: аватарка группы хранится в groups.json
/// на сервере и приходит кадром `group`.
/// - путь к файлу вычисляется синхронно из версии прямо в build;
/// - если файла по версии нет в кэше — качаем в фоне и перерисовываемся;
/// - если версии нет — заглушка (иконка группы).
class GroupAvatar extends ConsumerStatefulWidget {
  const GroupAvatar({super.key, required this.chatId, this.radius = 20});

  final String chatId;
  final double radius;

  @override
  ConsumerState<GroupAvatar> createState() => _GroupAvatarState();
}

class _GroupAvatarState extends ConsumerState<GroupAvatar> {
  /// Каталог кэша аватарок (получаем один раз, он не меняется).
  String? _cacheDirPath;

  /// Версия, для которой уже запущено скачивание (защита от дублей).
  String? _downloadingVersion;

  @override
  void initState() {
    super.initState();
    // Каталог кэша нужен для синхронной проверки файла в build.
    AvatarService(token: '').cacheDir().then((d) {
      if (mounted) setState(() => _cacheDirPath = d.path);
    });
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

  /// Скачать аватарку в кэш (если её там нет).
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
    // Версия аватарки группы из локальной БД (кадр `group`).
    final chats = ref.watch(chatsProvider).value ?? const <Chat>[];
    String version = '';
    for (final c in chats) {
      if (c.chatId == widget.chatId) {
        // Версия для показа: текущая, а если сервер прислал пустую (потеря
        // данных) — последняя известная, чтобы не терять картинку из кэша.
        version = displayVersion(c.avatarVersion, c.lastKnownAvatarVersion);
        break;
      }
    }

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
                errorBuilder: (_, __, ___) => _placeholder(size),
              )
            : _placeholder(size),
      ),
    );
  }

  /// Заглушка: иконка группы на цвете по `chat_id` (цвет детерминированный,
  /// иконка белая — палитра подобрана под белый цвет, см. avatar_colors).
  Widget _placeholder(double size) {
    return Container(
      width: size,
      height: size,
      color: avatarColorFor(widget.chatId),
      alignment: Alignment.center,
      child: Icon(Icons.group, size: size * 0.55, color: Colors.white),
    );
  }
}
