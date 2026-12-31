import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/avatar_service.dart';

/// Каталог кэша аватарок (`<appSupport>/avatars`).
///
/// Вынесен в провайдер, чтобы экран полноэкранного просмотра аватарки можно
/// было тестировать без платформенного канала path_provider: в тестах путь
/// переопределяется через `overrideWith`.
final avatarCacheDirProvider = FutureProvider<String>((ref) async {
  final dir = await AvatarService(token: '').cacheDir();
  return dir.path;
});
