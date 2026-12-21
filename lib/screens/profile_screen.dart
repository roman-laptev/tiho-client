import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/avatar_versions.dart';
import '../providers/auth_provider.dart';
import '../providers/data_providers.dart';
import '../providers/server_config_provider.dart';
import '../providers/profiles_provider.dart';
import '../services/avatar_service.dart';
import '../widgets/avatar_cropper.dart';
import '../widgets/avatar_metrics.dart';
import '../widgets/user_avatar.dart';

/// Экран «Профиль»: аватарка, имя (client_id) и кнопки смены имени/аватарки.
class ProfileScreen extends ConsumerStatefulWidget {
  const ProfileScreen({super.key});

  @override
  ConsumerState<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends ConsumerState<ProfileScreen> {
  bool _uploading = false;

  /// Токен из защищённого хранилища (как в остальных экранах).
  Future<String?> _token() async {
    try {
      return await ref
          .read(secureStorageProvider)
          .read(key: 'token_$kClientSlot');
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final myId = ref.watch(clientIdProvider) ?? '';
    final profiles = ref.watch(profilesProvider).value ?? const {};
    final name = displayNameOf(profiles, myId);
    // Аватарка профиля растёт вместе со шрифтом, но умеренно: база 96 px,
    // потолок 150 px (см. avatar_metrics).
    final avatarDiameter = (96 * fontGrowth(context)).clamp(96.0, 150.0);

    return Scaffold(
      appBar: AppBar(title: const Text('Профиль')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Center(
            child: Stack(
              alignment: Alignment.bottomRight,
              children: [
                // Тап по аватарке — смена.
                GestureDetector(
                  onTap: _uploading ? null : _pickAndUploadAvatar,
                  child: UserAvatar(clientId: myId, radius: avatarDiameter / 2),
                ),
                // Индикатор загрузки поверх аватарки.
                if (_uploading)
                  const Positioned.fill(
                    child: Center(
                      child: SizedBox(
                        width: 32,
                        height: 32,
                        child: CircularProgressIndicator(strokeWidth: 3),
                      ),
                    ),
                  ),
                // Карандаш-подсказка, что аватарку можно менять.
                Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primary,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.edit,
                    size: 16,
                    color: Theme.of(context).colorScheme.onPrimary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Center(
            child: Text(
              '$name ($myId)',
              style: const TextStyle(fontSize: 22),
              textAlign: TextAlign.center,
            ),
          ),
          const SizedBox(height: 24),
          ListTile(
            leading: const Icon(Icons.edit),
            title: const Text('Изменить имя'),
            onTap: () => _editName(name),
          ),
          ListTile(
            leading: const Icon(Icons.photo_camera),
            title: const Text('Сменить аватарку'),
            onTap: _uploading ? null : _pickAndUploadAvatar,
          ),
        ],
      ),
    );
  }

  /// Выбрать картинку → кроп 512×512 → загрузить на сервер.
  Future<void> _pickAndUploadAvatar() async {
    if (_uploading) return;

    // 1. Выбор файла (file_selector — работает на всех платформах).
    XFile? picked;
    try {
      // На Linux фильтр по расширениям регистрозависимый, поэтому
      // перечисляем и нижний, и верхний регистр (JPG/JPEG/PNG).
      picked = await openFile(
        acceptedTypeGroups: const [
          XTypeGroup(
            label: 'Изображения',
            extensions: ['jpg', 'jpeg', 'png', 'JPG', 'JPEG', 'PNG'],
          ),
        ],
      );
    } catch (_) {
      return;
    }
    if (picked == null) return;
    // После await openFile проверяем, что экран ещё жив.
    if (!mounted) return;

    // 2. Кроп: пользователь двигает/масштабирует, получаем JPEG 512×512.
    final cropped = await Navigator.of(context).push<Uint8List>(
      MaterialPageRoute(
        builder: (_) => AvatarCropper(file: File(picked!.path)),
      ),
    );
    if (cropped == null || !mounted) return;

    // 3. Загрузка на сервер.
    final token = await _token();
    if (token == null) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Нет токена авторизации')));
      }
      return;
    }

    setState(() => _uploading = true);
    final version = await AvatarService(
      token: token,
      baseUrl: ref.read(httpBaseProvider),
    ).upload(cropped);
    if (!mounted) return;
    setState(() => _uploading = false);

    if (version == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Не удалось загрузить аватарку')),
      );
      return;
    }
    // Сразу пишем новую версию в локальную БД, не дожидаясь кадра profile:
    // так аватарка обновится мгновенно и не потеряется, если кадр не дойдёт.
    await _saveLocalProfile(avatarVersion: version);
  }

  /// Локально сохраняет профиль (имя + версия аватарки) в БД.
  /// [avatarVersion] == null — оставить текущую версию.
  /// [displayName] == null — оставить текущее имя.
  Future<void> _saveLocalProfile({
    String? avatarVersion,
    String? displayName,
  }) async {
    final db = ref.read(databaseProvider);
    final me = ref.read(clientIdProvider);
    if (db == null || me == null) return;
    final current = (ref.read(profilesProvider).value ?? const {})[me];
    // Версию пишем через слой: непустая версия обновит и «последнюю
    // известную», пустая — сохранит прежнюю (fallback при сбросе сервера).
    await setProfileVersion(
      db,
      clientId: me,
      displayName: displayName ?? current?.displayName ?? '',
      version: avatarVersion ?? current?.avatarVersion ?? '',
    );
  }

  /// Диалог смены имени. Валидация: 1–32 символа после trim.
  Future<void> _editName(String current) async {
    final controller = TextEditingController(text: current);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Имя'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 32,
          decoration: const InputDecoration(hintText: 'Ваше имя'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Отмена'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('Сохранить'),
          ),
        ],
      ),
    );
    if (result == null) return;
    // После await используем только State.mounted (context мог устареть).
    if (!mounted) return;

    if (result.isEmpty || result.length > 32) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Имя должно быть от 1 до 32 символов')),
      );
      return;
    }

    final ok = ref.read(wsClientProvider).sendProfileUpdate(result);
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Нет соединения с сервером')),
      );
      return;
    }
    // Сразу пишем новое имя в локальную БД, не дожидаясь кадра profile.
    await _saveLocalProfile(displayName: result);
  }
}
