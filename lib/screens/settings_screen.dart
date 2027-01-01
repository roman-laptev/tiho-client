import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/avatar_versions.dart';
import '../providers/auth_provider.dart';
import '../providers/battery_optimization_provider.dart';
import '../providers/call_provider.dart';
import '../providers/data_providers.dart';
import '../providers/font_scale_provider.dart';
import '../providers/full_screen_intent_provider.dart';
import '../providers/history_provider.dart';
import '../providers/link_preview_provider.dart';
import '../providers/notifications_provider.dart';
import '../providers/photo_quality_provider.dart';
import '../providers/server_config_provider.dart';
import '../providers/smiley_provider.dart';
import '../providers/theme_provider.dart';
import '../services/avatar_service.dart';
import '../services/battery_optimization.dart';
import '../services/history_service.dart';
import '../services/link_preview_store.dart';
import '../services/server_config.dart';
import '../services/system_notifications.dart';

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = ref.watch(themeProvider);
    final isDark = theme == ThemeMode.dark;
    final fontScale = ref.watch(fontScaleProvider);
    final notificationsOn = ref.watch(notificationsEnabledProvider);
    final backgroundNotificationsOn = ref.watch(
      backgroundNotificationsEnabledProvider,
    );
    final smileysOn = ref.watch(smileysEnabledProvider);
    final callSoundsOn = ref.watch(callSoundsEnabledProvider);
    final photoQuality = ref.watch(photoQualityProvider);
    final stripExif = ref.watch(stripExifProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Настройки', style: TextStyle(fontSize: 28)),
      ),
      body: ListView(
        children: [
          SwitchListTile(
            title: const Text('Тёмная тема', style: TextStyle(fontSize: 28)),
            value: isDark,
            onChanged: (v) => ref.read(themeProvider.notifier).setDark(v),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Text('Размер шрифта', style: TextStyle(fontSize: 28)),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: SegmentedButton<FontScale>(
              segments: [
                for (final s in FontScale.values)
                  ButtonSegment(value: s, label: Text(s.label)),
              ],
              selected: {fontScale},
              onSelectionChanged: (s) {
                ref.read(fontScaleProvider.notifier).set(s.first);
              },
            ),
          ),
          const Divider(),
          SwitchListTile(
            title: const Text(
              'Уведомления в приложении',
              style: TextStyle(fontSize: 28),
            ),
            subtitle: const Text(
              'Баннер о новом сообщении в другом чате',
              style: TextStyle(fontSize: 16),
            ),
            value: notificationsOn,
            onChanged: (v) =>
                ref.read(notificationsEnabledProvider.notifier).set(v),
          ),
          // Фоновые уведомления — на всех платформах с системными
          // уведомлениями: Android — foreground service держит сокет, когда
          // приложение свёрнуто; десктоп (Linux/macOS/Windows) — системное
          // уведомление, когда окно не в фокусе или свёрнуто.
          if (SystemNotifications.isSupported)
            SwitchListTile(
              title: const Text(
                'Уведомления в фоне',
                style: TextStyle(fontSize: 28),
              ),
              subtitle: const Text(
                'Системные уведомления о новых сообщениях, когда приложение '
                'свёрнуто или окно не в фокусе',
                style: TextStyle(fontSize: 16),
              ),
              value: backgroundNotificationsOn,
              onChanged: (v) => ref
                  .read(backgroundNotificationsEnabledProvider.notifier)
                  .set(v),
            ),
          // Звуки звонков (гудок при исходящем, рингтон при входящем). На
          // Android дополнительно действует системный silent mode.
          SwitchListTile(
            title: const Text('Звуки звонков', style: TextStyle(fontSize: 28)),
            subtitle: const Text(
              'Гудок при исходящем звонке и рингтон при входящем',
              style: TextStyle(fontSize: 16),
            ),
            value: callSoundsOn,
            onChanged: (v) =>
                ref.read(callSoundsEnabledProvider.notifier).set(v),
          ),
          // Android: звонок на заблокированном экране (полноэкранные
          // уведомления). На Android 14+ разрешение выдаёт пользователь.
          if (SystemNotifications.isAndroid) ...[
            const Divider(),
            const _FullScreenIntentSection(),
          ],
          // Android: фоновая работа зависит от оптимизации батареи и
          // OEM-«Автозапуска» (HyperOS/MIUI и др. морозят FGS в фоне).
          if (BatteryOptimization.isSupported) ...[
            const Divider(),
            const _BackgroundPermissionSection(),
          ],
          const Divider(),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Text(
              'Качество отправляемых фото',
              style: TextStyle(fontSize: 28),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final q in PhotoQuality.values)
                  ChoiceChip(
                    label: Text(q.label),
                    selected: photoQuality == q,
                    onSelected: (_) =>
                        ref.read(photoQualityProvider.notifier).set(q),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              photoQuality.description,
              style: const TextStyle(fontSize: 16),
            ),
          ),
          SwitchListTile(
            title: const Text(
              'Удалять EXIF (метаданные)',
              style: TextStyle(fontSize: 28),
            ),
            subtitle: const Text(
              'Геометка, дата и модель камеры не уходят получателю. '
              'При сжатии SD/HD удаляются всегда.',
              style: TextStyle(fontSize: 16),
            ),
            value: stripExif,
            onChanged: (v) => ref.read(stripExifProvider.notifier).set(v),
          ),
          const Divider(),
          SwitchListTile(
            title: const Text(
              'Замена смайлов на эмодзи',
              style: TextStyle(fontSize: 28),
            ),
            subtitle: const Text(
              'При отправке :) станет 🙂',
              style: TextStyle(fontSize: 16),
            ),
            value: smileysOn,
            onChanged: (v) => ref.read(smileysEnabledProvider.notifier).set(v),
          ),
          const Divider(),
          const _HistorySection(),
          const Divider(),
          const _LinkPreviewSection(),
          const Divider(),
          const _AvatarCacheSection(),
          const Divider(),
          const _ServerSection(),
        ],
      ),
    );
  }
}

/// Раздел «Звонки на заблокированном экране» (только Android): статус
/// разрешения на полноэкранные уведомления и переход в системные настройки.
///
/// Без этого разрешения (Android 14+) входящий звонок на локскрине показывает
/// только обычное уведомление с кнопками «Принять»/«Отклонить», а не экран
/// звонка. До Android 14 разрешение установочное — статус всегда разрешён.
/// Статус перечитывается при возврате из системных настроек.
class _FullScreenIntentSection extends ConsumerStatefulWidget {
  const _FullScreenIntentSection();

  @override
  ConsumerState<_FullScreenIntentSection> createState() =>
      _FullScreenIntentSectionState();
}

class _FullScreenIntentSectionState
    extends ConsumerState<_FullScreenIntentSection> {
  /// Возврат в приложение из системных настроек: перечитываем статус.
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _refresh);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  void _refresh() {
    ref.invalidate(fullScreenIntentAllowedProvider);
  }

  @override
  Widget build(BuildContext context) {
    final status = ref.watch(fullScreenIntentAllowedProvider);
    // null — статус ещё не прочитан (канал отвечает асинхронно).
    final allowed = status.value;
    final hintStyle = TextStyle(
      fontSize: 16,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Text(
            'Звонки на заблокированном экране',
            style: TextStyle(fontSize: 28),
          ),
        ),
        ListTile(
          title: const Text(
            'Полноэкранные уведомления',
            style: TextStyle(fontSize: 22),
          ),
          subtitle: Text(switch (allowed) {
            null => 'Проверяем…',
            true =>
              'Разрешено — входящий звонок показывается на '
                  'заблокированном экране',
            false =>
              'Не разрешено — на заблокированном экране показывается '
                  'только уведомление с кнопками. Нажмите, чтобы разрешить',
          }, style: hintStyle),
          trailing: switch (allowed) {
            null => null,
            true => const Icon(Icons.check_circle_outline),
            false => const Icon(Icons.warning_amber_outlined),
          },
          onTap: () async {
            await SystemNotifications.openFullScreenIntentSettings();
            _refresh();
          },
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(
            'Xiaomi/HyperOS, Oppo, Vivo: если экран звонка не появляется на '
            'блокировке — разрешите «Полноэкранные уведомления» в настройках '
            'приложения вручную',
            style: TextStyle(fontSize: 14),
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
  }
}

/// Раздел «Работа в фоне» (только Android): статус оптимизации батареи и
/// переходы в системные настройки.
///
/// Прошивки вроде HyperOS/MIUI морозят foreground service, пока приложение не
/// исключено из оптимизации батареи (и не разрешён «Автозапуск») — тогда
/// сообщения в фоне перестают приходить. Статус перечитывается при возврате
/// в приложение из системных настроек.
class _BackgroundPermissionSection extends ConsumerStatefulWidget {
  const _BackgroundPermissionSection();

  @override
  ConsumerState<_BackgroundPermissionSection> createState() =>
      _BackgroundPermissionSectionState();
}

class _BackgroundPermissionSectionState
    extends ConsumerState<_BackgroundPermissionSection> {
  /// Возврат в приложение из системных настроек: перечитываем статус.
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _refresh);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  void _refresh() {
    ref.invalidate(batteryOptimizationIgnoringProvider);
  }

  /// Просим отключить оптимизацию батареи; если прошивка не открыла
  /// стандартный диалог — сразу открываем OEM-страницу «Автозапуск».
  Future<void> _disableOptimization() async {
    final opened =
        await BatteryOptimization.requestDisableBatteryOptimization();
    if (!opened) await BatteryOptimization.openAutoStartSettings();
    _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final status = ref.watch(batteryOptimizationIgnoringProvider);
    // null — статус ещё не прочитан (канал отвечает асинхронно).
    final allowed = status.value;
    final hintStyle = TextStyle(
      fontSize: 16,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Text('Работа в фоне', style: TextStyle(fontSize: 28)),
        ),
        ListTile(
          title: const Text(
            'Разрешить работу в фоне',
            style: TextStyle(fontSize: 22),
          ),
          subtitle: Text(switch (allowed) {
            null => 'Проверяем…',
            true =>
              'Оптимизация батареи отключена — система не ограничивает '
                  'фоновую работу',
            false =>
              'Оптимизация батареи включена — сообщения в фоне могут '
                  'не приходить. Нажмите, чтобы отключить',
          }, style: hintStyle),
          trailing: switch (allowed) {
            null => null,
            true => const Icon(Icons.check_circle_outline),
            false => const Icon(Icons.warning_amber_outlined),
          },
          onTap: allowed == false ? _disableOptimization : null,
        ),
        ListTile(
          title: const Text('Автозапуск', style: TextStyle(fontSize: 22)),
          subtitle: Text(
            'Xiaomi/HyperOS, Huawei и другие: разрешите приложению '
            'запускаться в фоне',
            style: hintStyle,
          ),
          trailing: const Icon(Icons.open_in_new, size: 20),
          onTap: () async {
            await BatteryOptimization.openAutoStartSettings();
            _refresh();
          },
        ),
        const SizedBox(height: 8),
      ],
    );
  }
}

/// Раздел «Превью ссылок»: белый список доменов, режим «все домены»,
/// очистка кэша превью.
class _LinkPreviewSection extends ConsumerStatefulWidget {
  const _LinkPreviewSection();

  @override
  ConsumerState<_LinkPreviewSection> createState() =>
      _LinkPreviewSectionState();
}

class _LinkPreviewSectionState extends ConsumerState<_LinkPreviewSection> {
  final _input = TextEditingController();
  LinkPreviewStore? _store;
  List<String> _domains = const [];
  bool _allowAll = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  /// Подтягиваем хранилище и текущее состояние списка.
  Future<void> _load() async {
    final store = await ref.read(linkPreviewStoreProvider.future);
    if (!mounted) return;
    setState(() {
      _store = store;
      _domains = store.domains();
      _allowAll = store.allowAll;
    });
  }

  Future<void> _add() async {
    final store = _store;
    if (store == null) return;
    final text = _input.text;
    if (LinkPreviewStore.normalizeDomain(text).isEmpty) return;
    await store.addDomain(text);
    _input.clear();
    if (!mounted) return;
    setState(() => _domains = store.domains());
  }

  Future<void> _remove(String domain) async {
    final store = _store;
    if (store == null) return;
    // Превью при удалении домена НЕ трогаем — они остаются в кэше.
    await store.removeDomain(domain);
    if (!mounted) return;
    setState(() => _domains = store.domains());
  }

  Future<void> _toggleAllowAll(bool value) async {
    final store = _store;
    if (store == null) return;
    await store.setAllowAll(value);
    if (!mounted) return;
    setState(() => _allowAll = value);
  }

  Future<void> _clearCache() async {
    final store = _store;
    if (store == null) return;
    await store.clearCache();
    try {
      final svc = await ref.read(linkPreviewServiceProvider.future);
      await svc.clearImages();
    } catch (_) {
      // Не критично.
    }
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Кэш превью очищен')));
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Text('Превью ссылок', style: TextStyle(fontSize: 28)),
        ),
        SwitchListTile(
          title: const Text(
            'Разрешить все домены',
            style: TextStyle(fontSize: 22),
          ),
          subtitle: const Text(
            'Превью грузятся для любых ссылок, без белого списка',
            style: TextStyle(fontSize: 16),
          ),
          value: _allowAll,
          onChanged: _store == null ? null : _toggleAllowAll,
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _input,
                  enabled: _store != null && !_allowAll,
                  decoration: const InputDecoration(
                    labelText: 'Домен',
                    hintText: 'example.com',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  onSubmitted: (_) => _add(),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _store == null || _allowAll ? null : _add,
                child: const Text('Добавить'),
              ),
            ],
          ),
        ),
        if (_domains.isEmpty)
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(
              'Список пуст — превью показываются только после включения '
              'домена в сообщении.',
              style: TextStyle(fontSize: 16),
            ),
          )
        else
          for (final d in _domains)
            ListTile(
              dense: true,
              leading: const Icon(Icons.public, size: 20),
              title: Text(d, style: const TextStyle(fontSize: 20)),
              trailing: IconButton(
                icon: const Icon(Icons.close, size: 20),
                tooltip: 'Убрать из списка',
                onPressed: _allowAll ? null : () => _remove(d),
              ),
            ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: OutlinedButton.icon(
            onPressed: _store == null ? null : _clearCache,
            icon: const Icon(Icons.delete_sweep_outlined),
            label: const Text('Очистить кэш превью'),
          ),
        ),
      ],
    );
  }
}

/// Раздел «Кэш аватарок»: показывает занятый размер и позволяет удалить
/// «мёртвые» файлы (версии которых больше нигде не используются).
///
/// Живые версии защищены: файл удаляется, только если его версии нет ни в
/// `avatarVersion`, ни в `lastKnownAvatarVersion` (см. `liveAvatarVersions`).
class _AvatarCacheSection extends ConsumerStatefulWidget {
  const _AvatarCacheSection();

  @override
  ConsumerState<_AvatarCacheSection> createState() =>
      _AvatarCacheSectionState();
}

class _AvatarCacheSectionState extends ConsumerState<_AvatarCacheSection> {
  /// Занятый кэшем размер в байтах (null — ещё не посчитан).
  int? _sizeBytes;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refreshSize();
  }

  /// Пересчитывает размер кэша аватарок.
  Future<void> _refreshSize() async {
    final size = await AvatarService(token: '').cacheSizeBytes();
    if (!mounted) return;
    setState(() => _sizeBytes = size);
  }

  /// Удаляет «мёртвые» аватарки и показывает результат.
  Future<void> _clear() async {
    final db = ref.read(databaseProvider);
    if (db == null || _busy) return;
    setState(() => _busy = true);
    try {
      final live = await liveAvatarVersions(db);
      final res = await AvatarService(token: '').clearUnused(live);
      if (!mounted) return;
      final mb = (res.freedBytes / (1024 * 1024)).toStringAsFixed(1);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Удалено ${res.deleted} файлов, освобождено $mb МБ'),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _refreshSize();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = _sizeBytes;
    final mb = size == null ? '…' : (size / (1024 * 1024)).toStringAsFixed(1);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Text('Кэш аватарок', style: TextStyle(fontSize: 28)),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(
            'Занято: $mb МБ. Удаляются только неиспользуемые файлы — '
            'текущие аватарки остаются.',
            style: const TextStyle(fontSize: 16),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: OutlinedButton.icon(
            onPressed: _busy ? null : _clear,
            icon: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.delete_sweep_outlined),
            label: const Text('Очистить кэш аватарок'),
          ),
        ),
      ],
    );
  }
}

/// Раздел «История»: срок хранения сообщений, занятое место и удаление
/// истории/медиа. Всё локально — сервер не участвует.
class _HistorySection extends ConsumerStatefulWidget {
  const _HistorySection();

  @override
  ConsumerState<_HistorySection> createState() => _HistorySectionState();
}

class _HistorySectionState extends ConsumerState<_HistorySection> {
  HistoryService? _svc;
  HistoryRetention _retention = HistoryRetention.year;
  int? _sizeBytes;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// Подтягиваем сервис, текущий срок и занятое место.
  Future<void> _load() async {
    final svc = await ref.read(historyServiceProvider.future);
    if (!mounted) return;
    setState(() {
      _svc = svc;
      _retention = svc?.retention ?? HistoryRetention.year;
    });
    await _refreshSize();
  }

  /// Пересчитывает занятое место (медиа + превью).
  Future<void> _refreshSize() async {
    final svc = _svc;
    if (svc == null) return;
    final size = await svc.totalSizeBytes();
    if (!mounted) return;
    setState(() => _sizeBytes = size);
  }

  /// Меняет срок хранения и сразу чистит то, что стало старше.
  Future<void> _setRetention(HistoryRetention value) async {
    final svc = _svc;
    if (svc == null) return;
    await svc.setRetention(value);
    if (!mounted) return;
    setState(() => _retention = value);
    final removed = await svc.purgeByRetention();
    if (!mounted) return;
    if (removed > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Удалено старых сообщений: $removed')),
      );
    }
    await _refreshSize();
  }

  /// Удаляет всю историю (сообщения + медиа + превью) после подтверждения.
  Future<void> _deleteHistory() async {
    final svc = _svc;
    if (svc == null || _busy) return;
    final ok = await _confirm(
      'Удалить всю историю?',
      'Сообщения, вложения и превью ссылок будут удалены с этого '
          'устройства. Действие необратимо.',
    );
    if (!ok) return;
    setState(() => _busy = true);
    try {
      final removed = await svc.deleteAllHistory();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('История удалена (сообщений: $removed)')),
      );
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _refreshSize();
      }
    }
  }

  /// Удаляет только медиафайлы (сообщения остаются).
  Future<void> _deleteMedia() async {
    final svc = _svc;
    if (svc == null || _busy) return;
    final ok = await _confirm(
      'Удалить все вложения?',
      'Фото, видео и файлы будут удалены с устройства. Сообщения '
          'останутся, вложения можно будет скачать заново.',
    );
    if (!ok) return;
    setState(() => _busy = true);
    try {
      final deleted = await svc.deleteAllMedia();
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Удалено файлов: $deleted')));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _refreshSize();
      }
    }
  }

  /// Диалог подтверждения. Возвращает true, если пользователь согласился.
  Future<bool> _confirm(String title, String message) async {
    final res = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    return res ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final size = _sizeBytes;
    final mb = size == null ? '…' : (size / (1024 * 1024)).toStringAsFixed(1);
    final enabled = _svc != null && !_busy;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Text('История', style: TextStyle(fontSize: 28)),
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(
            'Срок хранения сообщений на этом устройстве. Старые сообщения '
            'удаляются автоматически при запуске.',
            style: TextStyle(fontSize: 16),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final r in HistoryRetention.values)
                ChoiceChip(
                  label: Text(r.label),
                  selected: _retention == r,
                  onSelected: enabled ? (_) => _setRetention(r) : null,
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(
            'Занято вложениями и превью: $mb МБ',
            style: const TextStyle(fontSize: 16),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: OutlinedButton.icon(
            onPressed: enabled ? _deleteMedia : null,
            icon: const Icon(Icons.perm_media_outlined),
            label: const Text('Удалить вложения'),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: OutlinedButton.icon(
            onPressed: enabled ? _deleteHistory : null,
            icon: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.delete_forever_outlined),
            label: const Text('Удалить всю историю'),
          ),
        ),
      ],
    );
  }
}

/// Раздел «Сервер»: показывает, к какому серверу подключён клиент и какой
/// файл локальной базы открыт, плюс быстрый выход на экран входа для смены
/// адреса (адрес подставится из сохранённого).
class _ServerSection extends ConsumerWidget {
  const _ServerSection();

  /// Подтверждение смены сервера: выходим из аккаунта, экран входа
  /// откроется с текущим адресом.
  Future<void> _changeServer(BuildContext context, WidgetRef ref) async {
    final mode = ref.read(dbProfileModeProvider).value ?? DbProfileMode.common;
    final keep = mode == DbProfileMode.common
        ? 'История останется: общий профиль не привязан к адресу.'
        : 'История этого сервера останется в его собственном файле базы.';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Сменить сервер?'),
        content: Text(
          'Придётся войти заново: токен привязан к текущему серверу. '
          'Адрес на экране входа уже будет заполнен. $keep',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Сменить'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    // Настройки открыты поверх корня: сначала возвращаемся к корню (там
    // `_Root` сам покажет экран входа после выхода), иначе экран настроек
    // останется висеть поверх логина.
    final auth = ref.read(authProvider.notifier);
    Navigator.of(context).popUntil((r) => r.isFirst);
    await auth.logout();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cfg = ref.watch(serverConfigProvider).value ?? ServerConfig.fallback;
    final mode = ref.watch(dbProfileModeProvider).value ?? DbProfileMode.common;
    final db = ref.watch(databaseProvider);
    final hintStyle = TextStyle(
      fontSize: 16,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Text('Сервер', style: TextStyle(fontSize: 28)),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: Text(
            cfg.authority,
            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w500),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: Text(
            mode == DbProfileMode.common
                ? 'Локальная база: общий профиль (один файл для всех серверов)'
                : 'Локальная база: отдельный файл для этого сервера',
            style: hintStyle,
          ),
        ),
        if (db != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text('Файл: ${dbFileName(db.dbKey)}', style: hintStyle),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: OutlinedButton.icon(
            onPressed: () => _changeServer(context, ref),
            icon: const Icon(Icons.swap_horiz),
            label: const Text('Сменить сервер'),
          ),
        ),
      ],
    );
  }
}
