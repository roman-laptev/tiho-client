import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:messenger_client/data/database.dart';
import 'package:messenger_client/providers/avatar_cache_provider.dart';
import 'package:messenger_client/providers/profiles_provider.dart';
import 'package:messenger_client/screens/avatar_full_screen.dart';
import 'package:messenger_client/screens/chat_list_screen.dart'
    show chatsProvider;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// Фейковый PathProvider: кэш аватарок живёт во временном каталоге, чтобы
/// `AvatarService.cacheDir()` работал в тестах без платформенного канала.
class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

/// Версия аватарки в формате кэша: 64 hex-символа.
const _version =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

/// Пишет валидный квадратный JPEG со стороной [side] пикселей.
Future<void> _writeJpeg(File file, int side) async {
  final image = img.Image(width: side, height: side);
  await file.writeAsBytes(img.encodeJpg(image, quality: 80));
}

/// Обёртка: ProviderScope с подменёнными профилями/чатами + MaterialApp.
Widget _wrap({
  required Widget child,
  required String avatarCacheDir,
  Map<String, Profile> profiles = const {},
  List<Chat> chats = const [],
}) {
  return ProviderScope(
    overrides: [
      profilesProvider.overrideWith((ref) => Stream.value(profiles)),
      chatsProvider.overrideWith((ref) => Stream.value(chats)),
      // Каталог кэша аватарок — temp-каталог теста (без path_provider).
      avatarCacheDirProvider.overrideWith((ref) async => avatarCacheDir),
    ],
    child: MaterialApp(home: child),
  );
}

/// Профиль с аватаркой [version] (или без неё, если пусто).
Profile _profile(String clientId, String avatarVersion) => Profile(
  clientId: clientId,
  displayName: 'Боб',
  avatarVersion: avatarVersion,
  lastKnownAvatarVersion: avatarVersion,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late Directory avatarsDir;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('avatar_full_test_');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    avatarsDir = Directory(p.join(tmp.path, 'avatars'));
    await avatarsDir.create(recursive: true);
  });

  tearDown(() async {
    if (await tmp.exists()) {
      await tmp.delete(recursive: true);
    }
  });

  /// Открывает экран просмотра вторым маршрутом (чтобы работал pop).
  Future<void> pushViewer(WidgetTester tester, String path) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => Navigator.of(ctx).push(
                  MaterialPageRoute<void>(
                    builder: (_) => AvatarViewer(path: path),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  group('AvatarViewer', () {
    testWidgets('крестик закрывает просмотр', (tester) async {
      late final File file;
      await tester.runAsync(() async {
        file = File(p.join(tmp.path, 'photo.jpg'));
        await _writeJpeg(file, 64);
      });
      await pushViewer(tester, file.path);
      expect(find.byKey(const Key('avatar-full-image')), findsOneWidget);

      await tester.tap(find.byKey(const Key('avatar-full-close')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('avatar-full-image')), findsNothing);
      expect(find.text('open'), findsOneWidget);
    });

    testWidgets('тап по фону закрывает просмотр', (tester) async {
      late final File file;
      await tester.runAsync(() async {
        file = File(p.join(tmp.path, 'photo.jpg'));
        await _writeJpeg(file, 64);
      });
      await pushViewer(tester, file.path);

      // Тап в угол (там нет картинки и нет крестика) — по чёрному фону.
      await tester.tapAt(const Offset(5, 300));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('avatar-full-image')), findsNothing);
      expect(find.text('open'), findsOneWidget);
    });

    testWidgets(
      'картинка рисуется 1:1: scale = devicePixelRatio (без апскейла)',
      (tester) async {
        // Экран 400×800 при dpr 2.0 — логически 200×400 dp.
        tester.view.physicalSize = const Size(400, 800);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.reset);

        late final File file;
        await tester.runAsync(() async {
          file = File(p.join(tmp.path, 'photo.jpg'));
          await _writeJpeg(file, 64);
        });
        await pushViewer(tester, file.path);

        final image = tester.widget<Image>(
          find.byKey(const Key('avatar-full-image')),
        );
        // Механизм «без апскейла»: провайдер получает scale = dpr, поэтому
        // intrinsic-размер картинки в dp = пиксели / dpr, т.е. ровно 1:1
        // в физических пикселях.
        expect((image.image as FileImage).scale, 2.0);
      },
    );

    testWidgets('картинка 100×100 на экране 200×400 dp — рисуется 50×50 dp', (
      tester,
    ) async {
      // Экран 400×800 физических px при dpr 2.0 — логически 200×400 dp.
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      late final File file;
      await tester.runAsync(() async {
        file = File(p.join(tmp.path, 'photo.jpg'));
        await _writeJpeg(file, 100);
      });
      await pushViewer(tester, file.path);

      // Декодирование картинки — реальный IO/движок: крутим кадры в зоне
      // настоящего времени, пока размер не станет ненулевым.
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        if (tester.getSize(find.byKey(const Key('avatar-full-image'))).width >
            0) {
          break;
        }
      }

      final size = tester.getSize(find.byKey(const Key('avatar-full-image')));
      // 100 px / dpr 2 = 50 dp; экран больше — растягивания нет (не 200 dp).
      expect(size, const Size(50, 50));
    });
  });

  group('AvatarFullScreen', () {
    testWidgets('нет версии аватарки — заглушка «Нет аватарки»', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          profiles: {'bob': _profile('bob', '')},
          avatarCacheDir: avatarsDir.path,
          child: const AvatarFullScreen(clientId: 'bob'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Нет аватарки'), findsOneWidget);
      expect(find.byKey(const Key('avatar-full-image')), findsNothing);
    });

    testWidgets('аватарка пользователя из кэша — показывается', (tester) async {
      await tester.runAsync(
        () => _writeJpeg(File(p.join(avatarsDir.path, '$_version.jpg')), 64),
      );

      await tester.pumpWidget(
        _wrap(
          profiles: {'bob': _profile('bob', _version)},
          avatarCacheDir: avatarsDir.path,
          child: const AvatarFullScreen(clientId: 'bob'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('avatar-full-image')), findsOneWidget);
      // Крестик закрывает и с этого экрана (общий AvatarViewer).
      expect(find.byKey(const Key('avatar-full-close')), findsOneWidget);
    });

    testWidgets('аватарка группы из кэша — показывается', (tester) async {
      await tester.runAsync(
        () => _writeJpeg(File(p.join(avatarsDir.path, '$_version.jpg')), 64),
      );
      const chat = Chat(
        chatId: 'grp:team',
        membersJson: 'a,b,c',
        lastSeq: 1,
        title: 'Команда',
        avatarVersion: _version,
        lastKnownAvatarVersion: _version,
      );

      await tester.pumpWidget(
        _wrap(
          chats: const [chat],
          avatarCacheDir: avatarsDir.path,
          child: const AvatarFullScreen(chatId: 'grp:team'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('avatar-full-image')), findsOneWidget);
    });

    testWidgets('сервер обнулил версию — берём последнюю известную', (
      tester,
    ) async {
      await tester.runAsync(
        () => _writeJpeg(File(p.join(avatarsDir.path, '$_version.jpg')), 64),
      );
      // avatarVersion пуст (данные потеряны), lastKnownAvatarVersion — старая
      // версия: картинка должна остаться (см. displayVersion).
      const profile = Profile(
        clientId: 'bob',
        displayName: 'Боб',
        avatarVersion: '',
        lastKnownAvatarVersion: _version,
      );

      await tester.pumpWidget(
        _wrap(
          profiles: {'bob': profile},
          avatarCacheDir: avatarsDir.path,
          child: const AvatarFullScreen(clientId: 'bob'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('avatar-full-image')), findsOneWidget);
    });
  });
}
