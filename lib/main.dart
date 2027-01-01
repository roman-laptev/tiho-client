import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:libsignal/libsignal.dart';
import 'package:window_manager/window_manager.dart';

import 'providers/auth_provider.dart';
import 'providers/battery_optimization_provider.dart';
import 'providers/call_provider.dart';
import 'providers/font_scale_provider.dart';
import 'providers/full_screen_intent_provider.dart';
import 'providers/notifications_provider.dart';
import 'providers/theme_provider.dart';
import 'screens/chat_list_screen.dart';
import 'screens/chat_screen.dart';
import 'screens/login_screen.dart';
import 'screens/superseded_screen.dart';
import 'services/battery_optimization.dart';
import 'services/system_notifications.dart';
import 'widgets/call_overlay.dart';
import 'widgets/in_app_banner.dart';
import 'window_state.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Инициализация libsignal (Signal Protocol) — до любого шифрования.
  // Повторные вызовы безопасны (no-op).
  await LibSignal.init();

  // Системные уведомления (macOS/Android/Linux): канал + обработчик нажатия.
  // На Android здесь же забирается chatId холодного старта по тапу.
  // Для входящих звонков — свои колбэки: тап по уведомлению и кнопки
  // «Принять»/«Отклонить» (Модуль 4).
  SystemNotifications.init(
    onTap: _openChatFromNotification,
    onCallTap: _openCallFromNotification,
    onCallAction: _handleCallNotificationAction,
  );
  unawaited(SystemNotifications.requestPermission());

  final window = WindowManager.instance.getCurrent();
  if (window != null) {
    final saved = await WindowStateManager.getSavedState();
    // Размер восстанавливаем как клиентскую область (setSize), позицию — как
    // frame-координаты окна. Асимметрия важна: см. комментарий в window_state.dart.
    window.setSize(saved.size.toNative(), false);
    final state = WindowStateManager(window);
    state.attach();
    // Позиция и maximize применяются только к показанному окну.
    unawaited(
      state.applyAfterShown(
        position: saved.position,
        maximized: saved.maximized,
      ),
    );
  }

  runApp(const ProviderScope(child: MessengerApp()));
}

class MessengerApp extends ConsumerWidget {
  const MessengerApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final auth = ref.watch(authProvider);
    final themeMode = ref.watch(themeProvider);
    final fontScale = ref.watch(fontScaleProvider);
    final clientId = switch (auth.value) {
      AuthAuthenticated(:final clientId) => clientId,
      _ => null,
    };
    final title = clientId != null ? 'Тихий — $clientId' : 'Тихий';

    WidgetsBinding.instance.addPostFrameCallback((_) {
      final window = WindowManager.instance.getCurrent();
      if (window != null) {
        window.title = title;
      }
    });

    return MaterialApp(
      title: title,
      // Ключ нужен, чтобы показывать баннер в Overlay поверх всех роутов.
      navigatorKey: navigatorKey,
      // Наблюдатель роутов: ChatScreen по нему понимает, виден он или перекрыт.
      navigatorObservers: [routeObserver],
      themeMode: themeMode,
      theme: _lightTheme(fontScale.factor),
      darkTheme: _darkTheme(fontScale.factor),
      builder: (context, child) {
        // Стиль системных панелей задаём здесь, поверх всего приложения:
        // AppBar перекрывает только свойства статус-бара, а свойства
        // навигационной панели Framework берёт из этой области
        // (RenderView._updateSystemChrome).
        final brightness = Theme.of(context).brightness;
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: _systemUiOverlayStyle(brightness),
          child: MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(fontScale.factor)),
            // Экран звонка — поверх всех роутов (навигатор = child).
            child: Stack(
              fit: StackFit.expand,
              children: [if (child != null) child, const CallOverlay()],
            ),
          ),
        );
      },
      home: const _Root(),
    );
  }

  ThemeData _lightTheme(double fontFactor) {
    return ThemeData(
      colorSchemeSeed: Colors.blue,
      useMaterial3: true,
      appBarTheme: _appBarTheme(fontFactor),
    );
  }

  ThemeData _darkTheme(double fontFactor) {
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      // Тёмная палитра «как в Telegram Night»: фон #212121 (см. также
      // _darkBg в chat_list_screen.dart).
      scaffoldBackgroundColor: const Color(0xFF212121),
      colorScheme: const ColorScheme.dark(
        surface: Color(0xFF212121),
        // Акцент тёмной темы (приглушённый бирюзовый #3D8E9A): кнопка
        // отправки, галочки статусов, ссылки и прочие элементы primary.
        primary: Color(0xFF3D8E9A),
        // Активные сегменты/чипы в настройках («Размер шрифта», «Качество
        // фото», «Хранение истории») M3 красит из secondaryContainer, а не
        // из primary. Без явного значения там остаётся дефолтный
        // secondary тёмной схемы #03dac6 (яркий бирюзовый).
        secondary: Color(0xFF3D8E9A),
        secondaryContainer: Color(0xFF3D8E9A),
        onSecondaryContainer: Colors.black,
      ),
      appBarTheme: _appBarTheme(fontFactor),
    );
  }

  /// Шапка растёт вместе со шрифтом: в заголовках с двумя строками (список
  /// чатов: имя + адрес сервера, чат: имя + статус) текст переполняет
  /// стандартные 56 px и даёт «bottom overflowed». Ниже 56 px не сжимаем —
  /// иначе перестают помещаться иконки.
  AppBarTheme _appBarTheme(double fontFactor) {
    return AppBarTheme(toolbarHeight: fontFactor > 1 ? 56 * fontFactor : 56);
  }
}

/// Стиль системных панелей Android. Навбар делаем полностью прозрачным
/// (как в Telegram): на Android 10+ система по умолчанию рисует за
/// 3-кнопочной навигацией серую полупрозрачную подложку контраста — её
/// отключает `systemNavigationBarContrastEnforced: false`. Иконки — по
/// яркости темы: тёмные на светлой, светлые на тёмной.
SystemUiOverlayStyle _systemUiOverlayStyle(Brightness brightness) {
  final isDark = brightness == Brightness.dark;
  return SystemUiOverlayStyle(
    // Статус-бар: прозрачный, иконки — как у AppBar по умолчанию.
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
    // iOS: яркость текста статус-бара задаётся «наоборот».
    statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
    // Навигационная панель (Домой/Назад/Обзор): без фона и разделителя.
    systemNavigationBarColor: Colors.transparent,
    systemNavigationBarDividerColor: Colors.transparent,
    systemNavigationBarIconBrightness: isDark
        ? Brightness.light
        : Brightness.dark,
    systemNavigationBarContrastEnforced: false,
  );
}

/// Чат, который нужно открыть после входа: тап по системному уведомлению
/// на холодном старте (приложение ещё не авторизовано). Открываем его, как
/// только придёт `AuthAuthenticated` (см. `_Root.build`).
String? _pendingChatId;

/// Действие кнопки уведомления о звонке, пришедшее до построения UI (холодный
/// старт по «Принять» уведомления о входящем): обрабатываем, когда появится
/// контекст и вход будет восстановлен (см. `_Root.build`).
String? _pendingCallAction;
String? _pendingCallCallId;

void _openChatFromNotification(String chatId) {
  final window = WindowManager.instance.getCurrent();
  if (window != null) {
    window.show();
    window.focus();
  }
  _BannerOverlay.instance.show(null);

  // Чат открываем только авторизованному пользователю: уведомление могло
  // прийти до выхода из аккаунта или вытеснения сессии другим устройством.
  final context = navigatorKey.currentContext;
  if (context == null) {
    // UI ещё не построен (холодный старт по тапу) — запомним чат и откроем
    // его после входа.
    _pendingChatId = chatId;
    return;
  }
  final container = ProviderScope.containerOf(context, listen: false);
  if (container.read(authProvider).value is! AuthAuthenticated) {
    // Приложение запущено по тапу до восстановления сессии — откроем чат,
    // когда вход завершится.
    _pendingChatId = chatId;
    return;
  }
  // Этот чат уже открыт на экране — не дублируем экран в стеке.
  if (container.read(activeChatIdProvider) == chatId) return;

  navigatorKey.currentState?.push(
    MaterialPageRoute<void>(builder: (_) => ChatScreen(chatId: chatId)),
  );
}

/// Тап по уведомлению о входящем звонке (Linux/Windows): показываем окно —
/// экран звонка уже нарисован оверлеем `CallOverlay` поверх приложения.
void _openCallFromNotification(String callId) {
  final window = WindowManager.instance.getCurrent();
  if (window != null) {
    window.show();
    window.focus();
  }
  _BannerOverlay.instance.show(null);
}

/// Кнопки уведомлений о звонке (Android/Linux): «Принять», «Отклонить» и
/// «Завершить» (у активного звонка — постоянное уведомление FGS, Модуль 5).
///
/// [action] — `accept`, `reject` или `hangup`; [callId] сверяем с текущим
/// звонком: уведомление могло остаться от прошлого звонка или он уже
/// завершился.
void _handleCallNotificationAction(String action, String callId) {
  final context = navigatorKey.currentContext;
  if (context == null) {
    // UI ещё не построен (холодный старт по кнопке «Принять» уведомления о
    // входящем) — запомним действие и применим после восстановления входа.
    _pendingCallAction = action;
    _pendingCallCallId = callId;
    return;
  }
  _applyCallNotificationAction(context, action, callId);
}

/// Применяет действие кнопки уведомления о звонке к текущему звонку.
void _applyCallNotificationAction(
  BuildContext context,
  String action,
  String callId,
) {
  final container = ProviderScope.containerOf(context, listen: false);
  if (container.read(callProvider).callId != callId) return;
  final notifier = container.read(callProvider.notifier);
  if (action == 'accept') {
    unawaited(notifier.acceptCall());
  } else if (action == 'reject') {
    unawaited(notifier.rejectCall());
  } else if (action == 'hangup') {
    unawaited(notifier.endCall(reason: 'hangup'));
  }
}

class _Root extends ConsumerStatefulWidget {
  const _Root();

  @override
  ConsumerState<_Root> createState() => _RootState();
}

class _RootState extends ConsumerState<_Root> {
  Window? _window;

  /// Id слушателя окна: `addListener` возвращает его, по нему и снимаем.
  ListenerId? _windowListener;

  @override
  void initState() {
    super.initState();
    // Следим за фокусом/видимостью окна: когда оно неактивно или свёрнуто,
    // показываем системные уведомления macOS (Notification Center).
    final window = WindowManager.instance.getCurrent();
    _window = window;
    if (window != null) {
      _windowListener = window.addListener(_onWindowEvent);
      WidgetsBinding.instance.addPostFrameCallback((_) => _updateWindowFocus());
    }
  }

  void _updateWindowFocus() {
    final window = _window;
    if (window == null || !mounted) return;
    final active = window.isFocused && window.isVisible && !window.isMinimized;
    ref.read(windowFocusedProvider.notifier).set(active);
  }

  void _onWindowEvent(WindowEvent event) {
    if (event is WindowFocusedEvent ||
        event is WindowBlurredEvent ||
        event is WindowMinimizedEvent ||
        event is WindowRestoredEvent ||
        event is WindowClosedEvent ||
        event is WindowOcclusionChangedEvent) {
      _updateWindowFocus();
    }
  }

  @override
  void dispose() {
    // Слушатель окна живёт дольше нашего State — обязательно снимаем.
    final listener = _windowListener;
    if (listener != null) _window?.removeListener(listener);
    super.dispose();
  }

  /// Диалог «разрешите звонки на заблокированном экране» (Android 14+, один
  /// раз за установку). Без разрешения на полноэкранные уведомления входящий
  /// звонок на локскрине показывается обычным уведомлением с кнопками, а не
  /// экраном звонка.
  Future<void> _showFullScreenIntentDialog() async {
    ref.read(fullScreenIntentPromptProvider.notifier).dismiss();
    final ctx = navigatorKey.currentContext;
    if (ctx == null || !mounted) return;
    final allow = await showDialog<bool>(
      context: ctx,
      builder: (dctx) => AlertDialog(
        title: const Text('Звонки на заблокированном экране'),
        content: const Text(
          'Чтобы входящий звонок показывался на заблокированном экране '
          '(и его можно было принять или отклонить без разблокировки), '
          'разрешите «Тихому» полноэкранные уведомления. На Xiaomi/HyperOS, '
          'Oppo и Vivo это может называться «Полноэкранные уведомления» '
          'или «Всплывающие уведомления».',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(false),
            child: const Text('Позже'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dctx).pop(true),
            child: const Text('Разрешить'),
          ),
        ],
      ),
    );
    if (allow != true) return;
    await SystemNotifications.openFullScreenIntentSettings();
    ref.invalidate(fullScreenIntentAllowedProvider);
  }

  /// Диалог «отключите оптимизацию батареи» (Android, один раз за установку).
  ///
  /// Сначала короткое объяснение, затем системный диалог; если прошивка его
  /// не открыла (часть OEM) — сразу OEM-страница «Автозапуск».
  Future<void> _showBatteryOptimizationDialog() async {
    ref.read(batteryOptimizationPromptProvider.notifier).dismiss();
    final ctx = navigatorKey.currentContext;
    if (ctx == null || !mounted) return;
    final disable = await showDialog<bool>(
      context: ctx,
      builder: (dctx) => AlertDialog(
        title: const Text('Сообщения в фоне'),
        content: const Text(
          'Чтобы сообщения приходили, когда приложение свёрнуто, разрешите '
          '«Тихому» работать в фоне — отключите для него оптимизацию '
          'батареи. На Xiaomi/HyperOS также включите «Автозапуск».',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(false),
            child: const Text('Позже'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dctx).pop(true),
            child: const Text('Отключить'),
          ),
        ],
      ),
    );
    if (disable != true) return;
    final opened =
        await BatteryOptimization.requestDisableBatteryOptimization();
    // Прошивка не открыла стандартный диалог — ведём на «Автозапуск».
    if (!opened) await BatteryOptimization.openAutoStartSettings();
    ref.invalidate(batteryOptimizationIgnoringProvider);
  }

  @override
  Widget build(BuildContext context) {
    final auth = ref.watch(authProvider);

    // Баннер рисуем в Overlay навигатора: `_Root` — это `home` MaterialApp,
    // а ChatScreen открывается через Navigator.push и перекрывает его целиком.
    // Поэтому Stack внутри `_Root` баннер поверх чата показать не может.
    ref.listen<BannerData?>(notificationProvider, (prev, next) {
      _BannerOverlay.instance.show(next);
    });

    // Android: один раз предлагаем отключить оптимизацию батареи (флаг
    // поднимает auth_provider при старте FGS, не из build — показываем после
    // кадра, чтобы не трогать дерево во время сборки).
    ref.listen<bool>(batteryOptimizationPromptProvider, (prev, next) {
      if (!next) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _showBatteryOptimizationDialog();
      });
    });

    // Android 14+: один раз предлагаем разрешить полноэкранные уведомления
    // (звонок на заблокированном экране). Флаг поднимает auth_provider при
    // старте FGS — показываем после кадра.
    ref.listen<bool>(fullScreenIntentPromptProvider, (prev, next) {
      if (!next) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _showFullScreenIntentDialog();
      });
    });

    // Холодный старт по тапу на системное уведомление: как только вход
    // завершён — открываем запомненный чат (один раз).
    final pendingChatId = _pendingChatId;
    if (auth.value is AuthAuthenticated && pendingChatId != null) {
      _pendingChatId = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _openChatFromNotification(pendingChatId);
      });
    }

    // Холодный старт по кнопке уведомления о звонке («Принять»): событие
    // пришло до построения UI — применяем, когда вход восстановлен.
    final pendingCallAction = _pendingCallAction;
    final pendingCallCallId = _pendingCallCallId;
    if (auth.value is AuthAuthenticated &&
        pendingCallAction != null &&
        pendingCallCallId != null) {
      _pendingCallAction = null;
      _pendingCallCallId = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final context = navigatorKey.currentContext;
        if (context != null) {
          _applyCallNotificationAction(
            context,
            pendingCallAction,
            pendingCallCallId,
          );
        }
      });
    }

    // Полноэкранные экраны «сессия завершена» (`_Root`: SupersededScreen,
    // LoginScreen при выходе или ошибке входа) — это `home` MaterialApp, а
    // чат и настройки открыты через Navigator.push поверх него. Поэтому при
    // переходе из AuthAuthenticated в такое состояние сначала возвращаем
    // стек к корню: экран вытеснения/логина перекрывает всё, включая
    // открытый чат (раньше вытеснение с другого устройства в открытом чате
    // никак не отображалось и в нём можно было продолжать писать).
    ref.listen<AsyncValue<AuthState>>(authProvider, (prev, next) {
      final wasAuthenticated = prev?.value is AuthAuthenticated;
      final value = next.value;
      final sessionEnded =
          value is AuthSuperseded ||
          value is AuthUnauthenticated ||
          next.hasError;
      if (!wasAuthenticated || !sessionEnded) return;
      // Навигатор перестраиваем после кадра, чтобы не трогать дерево из build.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        navigatorKey.currentState?.popUntil((r) => r.isFirst);
      });
    });

    return auth.when(
      loading: () =>
          const Scaffold(body: Center(child: CircularProgressIndicator())),
      error: (e, _) => const LoginScreen(),
      data: (state) => switch (state) {
        AuthAuthenticated() => const ChatListScreen(),
        AuthUnauthenticated() => const LoginScreen(),
        AuthSuperseded() => const SupersededScreen(),
      },
    );
  }
}

/// Показывает баннер в Overlay навигатора (поверх всех роутов).
class _BannerOverlay {
  _BannerOverlay._();

  static final _BannerOverlay instance = _BannerOverlay._();

  OverlayEntry? _entry;

  /// Актуальные данные баннера. `OverlayEntry.builder` замыкает это поле,
  /// поэтому при обновлении баннера (например, когда из БД подтянулось
  /// название группы) достаточно поменять `_data` и вызвать `markNeedsBuild`.
  BannerData? _data;

  void show(BannerData? data) {
    final overlay = navigatorKey.currentState?.overlay;
    if (overlay == null) return;

    // Баннер скрыли (таймер или тап) — убираем запись из Overlay.
    if (data == null) {
      _entry?.remove();
      _entry = null;
      _data = null;
      return;
    }

    // Баннер уже висит — обновляем данные и перестраиваем содержимое.
    if (_entry != null) {
      _data = data;
      _entry!.markNeedsBuild();
      return;
    }

    _data = data;
    _entry = OverlayEntry(
      builder: (_) {
        // Берём актуальные данные из поля, а не из замыкания: баннер может
        // обновиться (название группы из БД) уже после первого показа.
        final d = _data;
        if (d == null) return const SizedBox.shrink();
        return Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: SafeArea(
            bottom: false,
            child: InAppBanner(
              data: d,
              onTap: () {
                // Открываем чат поверх текущего экрана и скрываем баннер.
                _BannerOverlay.instance.show(null);
                navigatorKey.currentState?.push(
                  MaterialPageRoute<void>(
                    builder: (_) => ChatScreen(
                      chatId: d.chatId,
                      // Участники из баннера: для группы шапка покажет
                      // название и число участников.
                      membersJson: d.membersJson,
                      // Для личного чата — сразу имя собеседника в шапке.
                      opponentId: d.groupName == null ? d.from : null,
                    ),
                  ),
                );
              },
            ),
          ),
        );
      },
    );
    overlay.insert(_entry!);
  }
}
