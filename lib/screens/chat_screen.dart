import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:emoji_picker_flutter/emoji_picker_flutter.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:libsignal/libsignal.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

import '../data/avatar_versions.dart';
import '../data/database.dart';
import '../providers/auth_provider.dart';
import '../providers/data_providers.dart';
import '../providers/server_config_provider.dart';
import '../providers/link_preview_provider.dart';
import '../providers/messages_provider.dart';
import '../providers/notifications_provider.dart';
import '../providers/outbox_provider.dart';
import '../providers/photo_quality_provider.dart';
import '../providers/untrusted_provider.dart';
import '../providers/presence_provider.dart';
import '../providers/security_notice_provider.dart';
import '../providers/profiles_provider.dart';
import '../providers/reactions_provider.dart';
import '../providers/smiley_provider.dart';
import '../providers/typing_provider.dart';
import '../services/avatar_service.dart';
import '../services/link_preview_store.dart';
import '../services/media_service.dart';
import '../services/photo_compress_service.dart';
import '../services/size_format.dart';
import '../services/open_external.dart';
import '../services/smiley_map.dart';
import '../services/video_thumb.dart';
import '../theme/bubble_colors.dart';
import '../widgets/avatar_cropper.dart';
import '../widgets/bubble_tint.dart';
import '../widgets/chat_app_bar.dart';
import '../widgets/group_avatar.dart';
import '../widgets/link_preview_card.dart';
import '../widgets/message_avatar.dart';
import '../widgets/user_avatar.dart';
import 'avatar_full_screen.dart';
import 'chat_list_screen.dart'
    show chatsProvider, groupNameOf, isGroupChat, chatTitleOf;
import 'image_full_screen.dart';
import 'video_bubble.dart';

// Тёмная палитра «как в Telegram Night»: фон переписки темнее списка
// чатов (#212121), поле ввода — на ступень светлее. Цвета самих пузырей
// (свой/чужой, реакции, ссылки, статусы, карточки) живут в BubbleColors —
// см. lib/theme/bubble_colors.dart.
const _darkBg = Color(0xFF181818);
const _darkInputBg = Color(0xFF2C2C2C);
// Фон чужого пузыря (и подложек в панели ввода).
const _darkMsgBg = Color(0xFF2C2C2C);
const _darkMsgText = Color(0xFFF5F5F5);
const _darkTime = Color(0xFF8A8A8E);
const _darkPreview = Color(0xFF8A8A8E);

/// Прозрачность подложки панели ввода: лента сообщений прокручивается под
/// панелью и под прозрачным системным навбаром и просвечивает сквозь неё
/// (как в Telegram).
const _composerAlpha = 0.55;

final _urlRegex = RegExp(r'https?://[^\s]+');

/// Интервал отправки кадров `typing` (сек). Серверный лимит — 1/3 с,
/// клиент шлёт не чаще, чтобы лимит не срабатывал и индикатор не мигал.
const _typingIntervalSec = 3;

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({
    super.key,
    required this.chatId,
    this.title,
    this.opponentId,
    this.membersJson,
  });
  final String chatId;
  final String? title;
  final String? opponentId;
  final String? membersJson;

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> with RouteAware {
  final _controller = TextEditingController();
  late final FocusNode _focusNode;

  /// Роут этого экрана: нужен для подписки на `routeObserver`.
  ModalRoute<void>? _route;
  bool _routeSubscribed = false;

  final ItemScrollController _scrollController = ItemScrollController();
  final ItemPositionsListener _positionsListener =
      ItemPositionsListener.create();

  List<Message> _messages = const [];
  int _maxVisibleSeq = 0;
  Timer? _readDebounce;
  bool _didInitialScroll = false;

  Message? _replyTo;
  bool _uploading = false;
  bool _showScrollDown = false;

  /// Ключ панели ввода: по нему после раскладки узнаём её высоту (нужна для
  /// нижнего отступа ленты сообщений).
  final GlobalKey _composerKey = GlobalKey();
  double _composerHeight = 0;

  /// Ключ ленты сообщений: по нему узнаём высоту ленты, чтобы понять, какая
  /// её часть перекрыта панелью ввода (см. _visibleAreaFraction).
  final GlobalKey _feedKey = GlobalKey();

  /// Когда последний раз отправляли кадр `typing` (мс). Троттлинг: не чаще
  /// раза в [_typingIntervalSec] секунд, чтобы не жечь лимит сервера.
  int _lastTypingSentMs = 0;

  /// Кэш превью ссылок для этого экрана: url -> превью (или null).
  final Map<String, LinkPreview?> _previews = {};

  /// URL, для которых загрузка уже запущена (чтобы не дублировать запросы).
  final Set<String> _previewLoading = {};

  /// URL, для которых пользователь явно попросил превью (клик по промпту)
  /// либо которые пришли в чат уже при открытом экране.
  /// Старые сообщения проактивно не грузим — только по клику.
  final Set<String> _previewRequested = {};

  /// Максимальный seq на момент открытия чата: всё, что больше, — «новые»
  /// сообщения, для них превью грузим сразу.
  int _openedAtSeq = -1;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode(onKeyEvent: _onKeyEvent);
    _positionsListener.itemPositions.addListener(_onPositionsChanged);
    Future.microtask(_initialScroll);
    Future.microtask(_refreshPresence);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Подписываемся на наблюдатель роутов: он сообщит, когда этот экран
    // перекрыт другим (например, чатом, открытым по баннеру) и когда снова
    // стал видимым после возврата «назад».
    final route = ModalRoute.of(context);
    if (route is ModalRoute<void> && route != _route) {
      if (_routeSubscribed) routeObserver.unsubscribe(this);
      _route = route;
      routeObserver.subscribe(this, route);
      _routeSubscribed = true;
    }
  }

  /// Экран стал видимым (первый показ или возврат «назад» с другого экрана).
  ///
  /// Менять провайдер из `didPush`/`didChangeDependencies` нельзя — в этот
  /// момент дерево ещё строится (Riverpod бросит «Tried to modify a provider
  /// while the widget tree was building»). Поэтому откладываем на микрозадачу.
  void _markActive() {
    final chatId = widget.chatId;
    Future.microtask(() {
      if (!mounted) return;
      ref.read(activeChatIdProvider.notifier).set(chatId);
    });
  }

  /// Экран перекрыт другим роутом — баннеры снова разрешены.
  void _markInactive() {
    final chatId = widget.chatId;
    Future.microtask(() {
      if (!mounted) return;
      if (ref.read(activeChatIdProvider) == chatId) {
        ref.read(activeChatIdProvider.notifier).set(null);
      }
    });
  }

  @override
  void didPush() => _markActive();

  @override
  void didPopNext() => _markActive();

  @override
  void didPushNext() => _markInactive();

  @override
  void didPop() => _markInactive();

  /// Запрашиваем актуальный presence участников при открытии чата:
  /// push-события могли быть пропущены, пока чат был закрыт
  /// (PROTOCOL.md §3.2).
  void _refreshPresence() {
    // Экран мог быть закрыт до выполнения микрозадачи — тогда `ref` уже
    // невалиден («Looking up a deactivated widget's ancestor is unsafe»).
    if (!mounted) return;
    final me = ref.read(clientIdProvider);
    final members = (widget.membersJson ?? '')
        .split(',')
        .where((m) => m.isNotEmpty && m != me);
    for (final m in members) {
      ref.read(presenceProvider.notifier).refresh(m);
    }
  }

  @override
  void dispose() {
    _readDebounce?.cancel();
    _positionsListener.itemPositions.removeListener(_onPositionsChanged);
    _controller.dispose();
    _focusNode.dispose();
    if (_routeSubscribed) {
      routeObserver.unsubscribe(this);
      _routeSubscribed = false;
    }
    // Сбрасываем «открытый чат» только если активным был именно этот экран:
    // при возврате «назад» с чата, открытого по баннеру, тот экран не должен
    // обнулять activeChatId видимого под ним чата.
    _markInactive();
    super.dispose();
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final isEnter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (!isEnter) return KeyEventResult.ignored;
    if (HardwareKeyboard.instance.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    _send();
    return KeyEventResult.handled;
  }

  Future<void> _initialScroll() async {
    try {
      final list = await ref.read(messagesProvider(widget.chatId).future);
      if (!mounted) return;
      // Пустой чат: сообщений нет, но флаг всё равно ставим — иначе
      // `_onPositionsChanged` навсегда заблокирован и первое пришедшее
      // сообщение (например, ответ бота) не будет помечено прочитанным.
      if (list.isEmpty) {
        _didInitialScroll = true;
        return;
      }

      await Future.delayed(const Duration(milliseconds: 150));
      if (!mounted || _didInitialScroll) return;
      if (!_scrollController.isAttached) return;

      final myId = _myId();
      if (myId.isEmpty) return;

      final db = ref.read(databaseProvider);
      if (db == null) return;

      final hwm = await db.watchReadHwm(widget.chatId).first;
      var myUpTo = 0;
      for (final h in hwm) {
        if (h.reader == myId && h.upTo > myUpTo) myUpTo = h.upTo;
      }

      var firstUnread = -1;
      for (var i = 0; i < list.length; i++) {
        final m = list[i];
        if (m.from != myId && m.seq > myUpTo) {
          firstUnread = i;
          break;
        }
      }

      if (!mounted) return;
      _didInitialScroll = true;
      if (firstUnread >= 0) {
        _scrollController.jumpTo(index: firstUnread);
      } else {
        _scrollController.jumpTo(index: list.length - 1);
      }
    } catch (_) {}
  }

  /// Высоту панели ввода измеряем после раскладки: она зависит от шрифта,
  /// числа строк поля и наличия блока «В ответ», а ленте нужен нижний отступ
  /// ровно на эту высоту.
  void _syncComposerHeight() {
    if (!mounted) return;
    final box = _composerKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final h = box.size.height;
    if ((h - _composerHeight).abs() < 0.5) return;
    setState(() => _composerHeight = h);
  }

  /// Доля высоты ленты, реально видимая над панелью ввода (0..1): лента
  /// прокручивается под панелью, поэтому «видимым» считаем только то, что
  /// выше неё.
  double _visibleAreaFraction() {
    final box = _feedKey.currentContext?.findRenderObject() as RenderBox?;
    final feedHeight = (box != null && box.hasSize) ? box.size.height : 0.0;
    if (feedHeight <= 0 || _composerHeight <= 0) return 1.0;
    return ((feedHeight - _composerHeight) / feedHeight).clamp(0.05, 1.0);
  }

  void _onPositionsChanged() {
    if (!_didInitialScroll) return;

    // Часть элементов ленты перекрыта панелью ввода — такие позиции не
    // считаем видимыми (иначе кнопка «вниз» пропадала бы, а непрочитанные
    // помечались бы прочитанными, пока сообщение закрыто панелью).
    final limit = _visibleAreaFraction();
    final visible = _positionsListener.itemPositions.value
        .where((p) => p.itemTrailingEdge > 0 && p.itemLeadingEdge < limit)
        .toList(growable: false);
    if (visible.isEmpty) return;

    // Показывать ли кнопку «вниз»: если последний item не виден.
    final lastIndex = _messages.length - 1;
    final lastVisible = visible.any((p) => p.index == lastIndex);
    if (_showScrollDown == lastVisible) {
      setState(() => _showScrollDown = !lastVisible);
    }

    var maxSeq = _maxVisibleSeq;
    final myId = _myId();
    for (final p in visible) {
      if (p.index < 0 || p.index >= _messages.length) continue;
      final m = _messages[p.index];
      if (m.from == myId) continue;
      if (m.seq > maxSeq) maxSeq = m.seq;
    }

    if (maxSeq > _maxVisibleSeq) {
      _maxVisibleSeq = maxSeq;
      _scheduleRead();
    }
  }

  /// Свой client_id: для выравнивания пузырей и подписей.
  ///
  /// Основной источник — [clientIdProvider] (живёт дольше auth-состояния:
  /// остаётся валидным при вытеснении/обрыве/ошибке auth). Фолбэк на
  /// authProvider — только пока clientId ещё не установлен.
  String _myId() {
    final clientId = ref.read(clientIdProvider);
    if (clientId != null && clientId.isNotEmpty) return clientId;
    return switch (ref.read(authProvider).value) {
      AuthAuthenticated(:final clientId) => clientId,
      _ => '',
    };
  }

  /// Текущие профили (client_id → имя) для подписей в бабблах.
  Map<String, Profile> _profiles() {
    return ref.read(profilesProvider).value ?? const {};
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

  bool _isDeepSeekChat() {
    final members = widget.membersJson ?? '';
    return members.toLowerCase().split(',').contains('deepseek');
  }

  // ---------- Media helpers ----------

  Map<String, dynamic>? _parseMedia(Message m) {
    if (m.mediaJson == null) return null;
    try {
      return jsonDecode(m.mediaJson!) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  String _mediaDisplayName(Map<String, dynamic> media) {
    final name = media['filename'];
    if (name is String && name.isNotEmpty) return name;
    final mime = media['mime'];
    if (mime is String && mime.isNotEmpty) return mime;
    return 'файл';
  }

  Message? _findOriginal(int seq) {
    for (final m in _messages) {
      if (m.seq == seq) return m;
    }
    return null;
  }

  String _replyPreview(Message m) {
    final media = _parseMedia(m);
    if (media != null) return _mediaDisplayName(media);
    return previewText(m.payload);
  }

  Future<void> _send() async {
    var text = _controller.text.trim();
    if (text.isEmpty) return;
    // Автозамена текстовых смайлов на эмодзи (переключатель в настройках).
    // Выполняем до шифрования; историю и поле ввода задним числом не
    // переписываем.
    if (ref.read(smileysEnabledProvider)) {
      text = replaceSmileys(text);
    }
    // После отправки сообщения набор «закончен»: следующий ввод снова может
    // сразу послать typing (не ждём интервал).
    _lastTypingSentMs = 0;
    Map<String, dynamic>? replyTo;
    final r = _replyTo;
    if (r != null) {
      replyTo = {'seq': r.seq, 'from': r.from, 'preview': _replyPreview(r)};
    }
    _controller.clear();
    _replyTo = null;
    _focusNode.requestFocus();
    await ref
        .read(outboxProvider.notifier)
        .send(chatId: widget.chatId, payload: text, replyTo: replyTo);
  }

  /// Отправляет кадр `typing` не чаще раза в [_typingIntervalSec] секунд
  /// (PROTOCOL.md §4.12). Пустой текст не считаем набором; в чат бота
  /// (DeepSeek) не шлём — бот индикаторы не показывает.
  void _maybeSendTyping(String text) {
    if (text.trim().isEmpty) return;
    if (_isDeepSeekChat()) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastTypingSentMs < _typingIntervalSec * 1000) return;
    _lastTypingSentMs = now;
    ref.read(wsClientProvider).sendTyping(chatId: widget.chatId);
  }

  Future<void> _confirmClear(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Очистить чат?'),
        content: const Text(
          'История сообщений будет удалена на этом устройстве. '
          'У собеседника история останется.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Очистить'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    final db = ref.read(databaseProvider);
    if (db == null) return;
    await db.clearChatMessages(widget.chatId);

    if (_isDeepSeekChat()) {
      ref
          .read(wsClientProvider)
          .sendMsg(
            chatId: widget.chatId,
            clientMsgId: const Uuid().v4(),
            payload: '/reset',
          );
    }
  }

  void _scrollToBottom(int length) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.isAttached) return;
      final last = length - 1;
      if (last >= 0) {
        _scrollController.scrollTo(
          index: last,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
      if (mounted) setState(() => _showScrollDown = false);
    });
  }

  void _scrollToSeq(int seq) {
    final idx = _messages.indexWhere((m) => m.seq == seq);
    if (idx < 0) return;
    _scrollController.scrollTo(
      index: idx,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
    );
  }

  /// Помечает прочитанным последнее чужое сообщение из списка.
  ///
  /// Вызывается, когда при открытом чате пришло новое сообщение: пользователь
  /// его видит, значит оно прочитано. Без этого ответ собеседника оставался
  /// «непрочитанным» в списке чатов (особенно в пустом чате, где
  /// `_onPositionsChanged` ещё не срабатывал).
  void _markLatestRead(List<Message> list) {
    final myId = _myId();
    if (myId.isEmpty) return;
    var maxSeq = _maxVisibleSeq;
    for (final m in list) {
      if (m.from == myId) continue;
      if (m.seq > maxSeq) maxSeq = m.seq;
    }
    if (maxSeq > _maxVisibleSeq) {
      _maxVisibleSeq = maxSeq;
      _scheduleRead();
    }
  }

  void _scheduleRead() {
    _readDebounce?.cancel();

    _readDebounce = Timer(const Duration(milliseconds: 300), () async {
      if (!mounted || _maxVisibleSeq <= 0) return;
      final seq = _maxVisibleSeq;
      ref.read(wsClientProvider).sendRead(chatId: widget.chatId, upTo: seq);
      final db = ref.read(databaseProvider);
      final myId = _myId();
      if (db != null && myId.isNotEmpty) {
        await db.upsertReadHwm(
          ReadHwmCompanion.insert(
            chatId: widget.chatId,
            reader: myId,
            upTo: seq,
            readTs: Value(DateTime.now().millisecondsSinceEpoch),
          ),
        );
      }
    });
  }

  String _formatTime(int epochMs) {
    if (epochMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(epochMs);
    final now = DateTime.now();
    final isToday =
        dt.year == now.year && dt.month == now.month && dt.day == now.day;

    String two(int n) => n.toString().padLeft(2, '0');

    final hhmm = '${two(dt.hour)}:${two(dt.minute)}';
    if (isToday) return hhmm;

    final ymd = '${dt.year}-${two(dt.month)}-${two(dt.day)}';
    return '$ymd $hhmm';
  }

  Widget _buildMessageText(String text, BubbleColors colors) {
    final baseStyle = TextStyle(color: colors.text, fontSize: 24);
    final linkStyle = baseStyle.copyWith(
      color: colors.link,
      decoration: TextDecoration.underline,
    );

    final spans = <InlineSpan>[];
    var last = 0;
    for (final match in _urlRegex.allMatches(text)) {
      if (match.start > last) {
        spans.add(
          TextSpan(text: text.substring(last, match.start), style: baseStyle),
        );
      }
      final url = match.group(0)!;
      spans.add(
        TextSpan(text: url, style: linkStyle, recognizer: _LinkRecognizer(url)),
      );
      last = match.end;
    }
    if (last < text.length) {
      spans.add(TextSpan(text: text.substring(last), style: baseStyle));
    }

    return Text.rich(TextSpan(children: spans));
  }

  // ---------- Превью ссылок ----------

  /// Первая ссылка в тексте сообщения (или null).
  String? _firstUrl(String text) {
    final m = _urlRegex.firstMatch(text);
    return m?.group(0);
  }

  /// Запускает загрузку превью для ссылки, если ещё не запускали.
  /// Результат кладём в `_previews` и перерисовываем экран.
  Future<void> _ensurePreview(String url) async {
    if (_previews.containsKey(url) || _previewLoading.contains(url)) return;
    _previewLoading.add(url);
    try {
      final svc = await ref.read(linkPreviewServiceProvider.future);
      final preview = await svc.fetch(url);
      if (!mounted) return;
      setState(() => _previews[url] = preview);
    } catch (_) {
      if (!mounted) return;
      setState(() => _previews[url] = null);
    } finally {
      _previewLoading.remove(url);
    }
  }

  /// Карточка превью под текстом сообщения (или пусто).
  Widget _previewBlock(String text, BubbleColors colors) {
    final url = _firstUrl(text);
    if (url == null) return const SizedBox.shrink();

    final host = Uri.tryParse(url)?.host ?? '';
    if (host.isEmpty) return const SizedBox.shrink();

    // Домен не в белом списке — предлагаем включить превью.
    // Пока настройки не прочитаны (store == null), превью не грузим.
    final store = ref.read(linkPreviewStoreProvider).value;
    final allowed = store != null && store.isAllowed(host);

    // Превью уже в бессрочном кэше — показываем сразу, без промпта
    // (например, после повторного входа в чат). В сеть не идём.
    final cached = store?.get(url);
    if (cached != null) {
      _previews[url] = cached;
      return LinkPreviewCard(
        preview: cached,
        colors: colors,
        onDismiss: () => _dismissPreview(url),
      );
    }

    // Домен разрешён, но для этой ссылки превью ещё не запрашивали
    // (старое сообщение) — проактивно в сеть не идём, ждём клика.
    if (!allowed || !_previewRequested.contains(url)) {
      return LinkPreviewPrompt(
        host: LinkPreviewStore.normalizeDomain(host),
        colors: colors,
        onAdd: () => _enablePreview(url, host),
      );
    }

    // Ещё не загружали — запускаем и пока ничего не рисуем.
    if (!_previews.containsKey(url)) {
      unawaited(_ensurePreview(url));
      return const SizedBox.shrink();
    }

    final preview = _previews[url];
    if (preview == null) return const SizedBox.shrink();
    return LinkPreviewCard(
      preview: preview,
      colors: colors,
      onDismiss: () => _dismissPreview(url),
    );
  }

  /// Помечает ссылки из НОВЫХ сообщений (пришедших при открытом чате) как
  /// запрошенные — для них превью грузим сразу, без клика.
  /// Старые сообщения (seq <= _openedAtSeq) не трогаем.
  void _markNewMessagesForPreview(List<Message> list) {
    if (list.isEmpty) return;
    final maxSeq = list.last.seq;
    // Первый вызов: запоминаем «границу» старых сообщений и помечаем
    // ссылки, превью которых уже лежат в кэше, — их показываем сразу.
    if (_openedAtSeq < 0) {
      _openedAtSeq = maxSeq;
      final store = ref.read(linkPreviewStoreProvider).value;
      if (store != null) {
        for (final m in list) {
          final url = _firstUrl(m.payload);
          if (url != null && store.get(url) != null) {
            _previewRequested.add(url);
          }
        }
      }
      return;
    }
    if (maxSeq <= _openedAtSeq) return;

    final store = ref.read(linkPreviewStoreProvider).value;
    if (store == null) return;

    var changed = false;
    for (final m in list) {
      if (m.seq <= _openedAtSeq) continue;
      final url = _firstUrl(m.payload);
      if (url == null) continue;
      final host = Uri.tryParse(url)?.host ?? '';
      if (host.isEmpty || !store.isAllowed(host)) continue;
      if (_previewRequested.add(url)) changed = true;
    }
    _openedAtSeq = maxSeq;
    if (changed) {
      // Перерисовка не нужна прямо сейчас: build уже идёт.
      // Превью подхватится при следующем построении сообщения.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    }
  }

  /// Включает превью (тап по промпту): добавляет домен в белый список,
  /// помечает ЭТУ ссылку как запрошенную и перерисовывает — загрузка
  /// запустится при построении сообщения.
  Future<void> _enablePreview(String url, String host) async {
    final store = await ref.read(linkPreviewStoreProvider.future);
    await store.addDomain(host);
    if (!mounted) return;
    setState(() => _previewRequested.add(url));
  }

  /// Выключает превью (крестик на карточке): убирает домен из белого списка
  /// и удаляет ТОЛЬКО это превью (запись в кэше + файл картинки).
  Future<void> _dismissPreview(String url) async {
    final host = Uri.tryParse(url)?.host ?? '';
    final store = await ref.read(linkPreviewStoreProvider.future);
    if (host.isNotEmpty) await store.removeDomain(host);

    try {
      final svc = await ref.read(linkPreviewServiceProvider.future);
      final imagePath = await svc.forget(url);
      await svc.removeImage(imagePath);
    } catch (_) {
      // Не критично: превью всё равно скроем.
    }

    if (!mounted) return;
    setState(() {
      _previews.remove(url);
      _previewRequested.remove(url);
    });
  }

  // ---------- MEDIA ----------

  /// Копирует выбранный файл в постоянный каталог медиа чата.
  ///
  /// [bytes] — уже подготовленное содержимое (например, сжатое фото),
  /// [name] — имя файла для сохранения (с правильным расширением).
  /// Если они не переданы — копируется оригинал как есть.
  Future<File?> _copyToPermanent(
    XFile picked, {
    Uint8List? bytes,
    String? name,
  }) async {
    try {
      final appDir = await getApplicationDocumentsDirectory();
      final mediaDir = Directory(p.join(appDir.path, 'media', widget.chatId));
      await mediaDir.create(recursive: true);
      final baseName = name ?? p.basename(picked.path);
      final unique = '${DateTime.now().microsecondsSinceEpoch}_$baseName';
      final dest = File(p.join(mediaDir.path, unique));

      final data = bytes ?? await picked.readAsBytes();
      await dest.writeAsBytes(data);
      return dest;
    } catch (e) {
      debugPrint('COPY ERROR: $e');
      return null;
    }
  }

  Future<void> _pickAndSendMedia() async {
    if (_uploading) return;

    XFile? picked;
    try {
      picked = await openFile();
    } catch (_) {
      return;
    }
    if (picked == null) return;

    // Сжатие фото занимает до пары секунд — индикатор показываем сразу.
    setState(() => _uploading = true);
    try {
      var mime = mimeFromPath(picked.path);
      var filename = p.basename(picked.path);
      Uint8List? preparedBytes;

      // Фото сжимаем/уменьшаем ДО копирования, шифрования и загрузки.
      if (mime.startsWith('image/')) {
        try {
          final prepared = await preparePhotoForSend(
            bytes: await picked.readAsBytes(),
            mime: mime,
            quality: ref.read(photoQualityProvider),
            stripExif: ref.read(stripExifProvider),
          );
          if (prepared != null) {
            preparedBytes = prepared.bytes;
            mime = prepared.mime;
            // Расширение меняем вместе с mime (png → jpg и наоборот).
            filename =
                '${p.basenameWithoutExtension(picked.path)}${prepared.ext}';
          }
        } catch (e) {
          // Сбой подготовки не должен мешать отправить оригинал.
          debugPrint('PHOTO PREPARE ERROR: $e');
        }
      }

      final copied = await _copyToPermanent(
        picked,
        bytes: preparedBytes,
        name: filename,
      );
      if (copied == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Не удалось скопировать файл')),
          );
        }
        return;
      }

      final file = copied;
      final token = await _token();
      if (token == null) return;

      final svc = MediaService(
        token: token,
        baseUrl: ref.read(httpBaseProvider),
      );
      // E2E: шифруем файл AES-256-GCM и грузим шифротекст. Ключ/nonce
      // уходят получателю внутри зашифрованного сообщения (media map).
      final media = await svc.uploadEncrypted(
        file: file,
        mime: mime,
        filename: filename,
      );
      if (media == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Не удалось загрузить файл')),
          );
        }
        return;
      }
      // Для своего видео готовим превью заранее.
      if (mime.startsWith('video/')) {
        unawaited(ensureVideoThumb(file.path));
      }
      await ref
          .read(outboxProvider.notifier)
          .send(
            chatId: widget.chatId,
            payload: '',
            media: media,
            mediaLocalPath: file.path,
          );
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _startDownload(Message m) async {
    final media = _parseMedia(m);
    if (media == null) return;
    // E2E: blob_id — ключ blob на сервере, key/nonce — из зашифрованного
    // сообщения (сервер их не видит). Без ключа расшифровать нельзя.
    final blobId = media['blob_id'] as String?;
    final mime = media['mime'] as String? ?? 'application/octet-stream';
    final mediaKey = MediaKey.fromJson(media);
    if (blobId == null || mediaKey == null) return;
    final token = await _token();
    if (token == null) return;

    final db = ref.read(databaseProvider);
    if (db == null) return;
    await db.updateMessageMedia(
      chatId: m.chatId,
      seq: m.seq,
      mediaStatus: 'downloading',
    );

    final svc = MediaService(token: token, baseUrl: ref.read(httpBaseProvider));
    final path = await svc.ensureDownloaded(
      blobId: blobId,
      mediaKey: mediaKey,
      chatId: m.chatId,
      ext: extFromMime(mime),
    );
    if (path == null) {
      await db.updateMessageMedia(
        chatId: m.chatId,
        seq: m.seq,
        mediaStatus: 'failed',
      );
      return;
    }
    await db.updateMessageMedia(
      chatId: m.chatId,
      seq: m.seq,
      mediaLocalPath: path,
      mediaStatus: 'downloaded',
    );
    // Для видео сразу готовим превью (не блокируя UI).
    if (mime.startsWith('video/')) {
      unawaited(ensureVideoThumb(path));
    }
  }

  Widget _mediaBubble(Message m, BubbleColors colors) {
    final media = _parseMedia(m);
    if (media == null) return const SizedBox.shrink();
    final mime = media['mime'] as String? ?? '';
    final displayName = _mediaDisplayName(media);
    // Вес шифротекста = сколько реально будет качаться (сжатие уже учтено
    // при отправке). У старых сообщений поля может не быть — тогда без него.
    final size = media['size'];
    final sizeLabel = size is num && size > 0
        ? formatBytes(size.toInt())
        : null;
    final localPath = m.mediaLocalPath;
    final status = m.mediaStatus;

    if (localPath == null) {
      if (status == 'downloading') {
        return const Padding(
          padding: EdgeInsets.symmetric(vertical: 8),
          child: SizedBox(
            width: 32,
            height: 32,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        );
      }
      return InkWell(
        onTap: () => _startDownload(m),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.download),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  status == 'failed'
                      ? 'Ошибка. Повторить?'
                      : (sizeLabel == null
                            ? 'Скачать: $displayName'
                            : 'Скачать ($sizeLabel): $displayName'),
                  style: TextStyle(fontSize: 18, color: colors.text),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final exists = File(localPath).existsSync();
    if (!exists) {
      return InkWell(
        onTap: () => _startDownload(m),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.download),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  sizeLabel == null
                      ? 'Файл недоступен. Скачать?'
                      : 'Файл недоступен. Скачать ($sizeLabel)?',
                  style: TextStyle(fontSize: 18, color: colors.text),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (mime.startsWith('image/')) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: GestureDetector(
          onTap: () {
            Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => ImageFullScreen(path: localPath),
              ),
            );
          },
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 260),
            child: Image.file(
              File(localPath),
              fit: BoxFit.cover,
              errorBuilder: (context, error, stack) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  'Не удалось показать изображение',
                  style: TextStyle(fontSize: 18, color: colors.text),
                ),
              ),
            ),
          ),
        ),
      );
    }

    if (mime.startsWith('video/')) {
      return VideoBubble(path: localPath);
    }

    // Документ — имя файла + открыть системным приложением
    return InkWell(
      onTap: () => openExternal(localPath),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.insert_drive_file),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                displayName,
                style: TextStyle(fontSize: 18, color: colors.text),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------- MENU ----------

  Future<void> _showMessageMenu(
    BuildContext context,
    Message m,
    Offset globalPos,
  ) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final result = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(globalPos.dx, globalPos.dy, 0, 0),
        Offset.zero & overlay.size,
      ),
      items: [
        const PopupMenuItem<String>(
          value: 'reply',
          child: Row(
            children: [
              Icon(Icons.reply),
              SizedBox(width: 8),
              Text('Ответить', style: TextStyle(fontSize: 20)),
            ],
          ),
        ),
        const PopupMenuItem<String>(
          value: 'copy',
          child: Row(
            children: [
              Icon(Icons.copy),
              SizedBox(width: 8),
              Text('Копировать', style: TextStyle(fontSize: 20)),
            ],
          ),
        ),
        const PopupMenuItem<String>(
          value: 'forward',
          child: Row(
            children: [
              Icon(Icons.forward),
              SizedBox(width: 8),
              Text('Переслать', style: TextStyle(fontSize: 20)),
            ],
          ),
        ),
        const PopupMenuItem<String>(
          value: 'reaction',
          child: Row(
            children: [
              Icon(Icons.emoji_emotions_outlined),
              SizedBox(width: 8),
              Text('Реакция', style: TextStyle(fontSize: 20)),
            ],
          ),
        ),
      ],
    );
    if (!mounted) return;
    if (result == 'reply') {
      setState(() => _replyTo = m);
      _focusNode.requestFocus();
    } else if (result == 'copy') {
      final media = _parseMedia(m);
      final text = media != null ? _mediaDisplayName(media) : m.payload;
      await Clipboard.setData(ClipboardData(text: text));
    } else if (result == 'forward') {
      await _showForwardSheet(m);
    } else if (result == 'reaction') {
      await _showReactionSheet(m);
    }
  }

  Future<void> _showForwardSheet(Message m) async {
    final chatsAsync = ref.read(chatsProvider);
    final chats = chatsAsync.value ?? const <Chat>[];

    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) {
        if (chats.isEmpty) {
          return const Padding(
            padding: EdgeInsets.all(24),
            child: Text('Нет чатов', style: TextStyle(fontSize: 20)),
          );
        }
        return ListView.builder(
          itemCount: chats.length,
          itemBuilder: (c, i) {
            final chat = chats[i];
            final myId = _myId();
            final group = isGroupChat(chat);
            final opponent = chat.membersJson
                .split(',')
                .firstWhere(
                  (p) => p.isNotEmpty && p != myId,
                  orElse: () => chat.chatId,
                );
            return ListTile(
              // Группа — аватарка группы, личный чат — аватарка собеседника.
              leading: group
                  ? GroupAvatar(chatId: chat.chatId, radius: 20)
                  : UserAvatar(clientId: opponent, radius: 20),
              title: Text(
                // Для группы — название группы, для личного — имя собеседника.
                chatTitleOf(chat, myId, _profiles()),
                style: const TextStyle(fontSize: 20),
              ),
              onTap: () {
                Navigator.pop(ctx);
                _forwardTo(chat.chatId, m);
              },
            );
          },
        );
      },
    );
  }

  Future<void> _forwardTo(String targetChatId, Message m) async {
    Map<String, dynamic>? media;
    if (m.mediaJson != null) {
      try {
        media = jsonDecode(m.mediaJson!) as Map<String, dynamic>;
      } catch (_) {}
    }
    await ref
        .read(outboxProvider.notifier)
        .send(
          chatId: targetChatId,
          payload: m.payload,
          forwardedFrom: {'chat_id': m.chatId, 'from': m.from, 'seq': m.seq},
          media: media,
          mediaLocalPath: m.mediaLocalPath,
        );
  }

  Future<void> _showReactionSheet(Message m) async {
    final recent = ref.read(recentReactionsProvider);
    final myId = _myId();
    final reactions =
        ref.read(reactionsProvider(widget.chatId)).value ?? const <Reaction>[];
    String? current;
    for (final r in reactions) {
      if (r.seq == m.seq && r.userId == myId) {
        current = r.emoji;
      }
    }

    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheet) {
            return Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final e in recent)
                        _reactionButton(
                          e,
                          selected: e == current,
                          onTap: () {
                            _toggleReaction(m, e, current);
                            Navigator.pop(ctx);
                          },
                        ),
                      IconButton(
                        icon: const Icon(Icons.add_reaction_outlined),
                        onPressed: () => setSheet(() {}),
                        tooltip: 'Ещё',
                      ),
                    ],
                  ),
                  SizedBox(
                    height: 320,
                    child: EmojiPicker(
                      onEmojiSelected: (category, emoji) {
                        _toggleReaction(m, emoji.emoji, current);
                        Navigator.pop(ctx);
                      },
                      config: const Config(
                        height: 256,
                        checkPlatformCompatibility: true,
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _reactionButton(
    String emoji, {
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? Colors.blue.withValues(alpha: 0.2) : null,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: selected ? Colors.blue : Colors.grey.withValues(alpha: 0.3),
          ),
        ),
        child: Text(emoji, style: const TextStyle(fontSize: 24)),
      ),
    );
  }

  Future<void> _toggleReaction(Message m, String emoji, String? current) async {
    final ws = ref.read(wsClientProvider);
    final myId = _myId();
    final db = ref.read(databaseProvider);
    if (myId.isEmpty) return;

    final newEmoji = current == emoji ? null : emoji;

    ws.sendReaction(chatId: widget.chatId, seq: m.seq, emoji: newEmoji);
    if (db != null) {
      await db.upsertReaction(
        chatId: widget.chatId,
        seq: m.seq,
        userId: myId,
        emoji: newEmoji ?? '',
      );
    }
    if (newEmoji != null) {
      await ref.read(recentReactionsProvider.notifier).push(newEmoji);
    }
  }

  Map<String, dynamic>? _parseReply(Message m) {
    if (m.replyToJson == null) return null;
    try {
      return jsonDecode(m.replyToJson!) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic>? _parseForwarded(Message m) {
    if (m.forwardedFromJson == null) return null;
    try {
      return jsonDecode(m.forwardedFromJson!) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Widget _replyBlock(
    Map<String, dynamic> reply,
    BubbleColors colors,
    void Function(int seq) onTap,
  ) {
    final fromRaw = (reply['from'] as String?) ?? '?';
    final from = displayNameOf(_profiles(), fromRaw);
    final preview = (reply['preview'] as String?) ?? '';
    final seq = (reply['seq'] as int?) ?? 0;
    // Текст цитаты — мета-цвет пузыря, полоса слева — акцент пузыря.
    final color = colors.quote ?? Colors.black54;
    final stripColor = colors.quoteStrip ?? color;

    // Для reply на картинку/видео — квадратное мини-превью (48×48).
    final original = _findOriginal(seq);
    final originalMedia = original != null ? _parseMedia(original) : null;
    final originalMime = originalMedia?['mime'] as String? ?? '';
    final originalPath = original?.mediaLocalPath;
    final isVideo = originalMime.startsWith('video/');
    // Для видео берём сгенерированный thumb (если уже есть).
    final thumbPath = isVideo && originalPath != null
        ? thumbPathFor(originalPath)
        : originalPath;
    final showThumb =
        (originalMime.startsWith('image/') || isVideo) &&
        thumbPath != null &&
        File(thumbPath).existsSync();

    return GestureDetector(
      onTap: seq > 0 ? () => onTap(seq) : null,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: stripColor, width: 3)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            if (showThumb) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: SizedBox(
                  width: 48,
                  height: 48,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Image.file(File(thumbPath), fit: BoxFit.cover),
                      // Для видео — иконка play поверх кадра.
                      if (isVideo)
                        const Center(
                          child: Icon(
                            Icons.play_circle_fill,
                            size: 24,
                            color: Colors.white70,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 6),
            ],
            Flexible(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    from,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: color,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  Text(
                    preview,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: color, fontSize: 16),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _forwardedBlock(Map<String, dynamic> fwd, BubbleColors colors) {
    final from = displayNameOf(_profiles(), (fwd['from'] as String?) ?? '?');
    final color = colors.quote ?? Colors.black54;

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: color, width: 3)),
      ),
      child: Text(
        'Переслано из $from',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: color,
          fontSize: 16,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  Widget _reactionsRow(List<Reaction> list, BubbleColors colors) {
    if (list.isEmpty) return const SizedBox.shrink();
    final counts = <String, int>{};
    for (final r in list) {
      counts[r.emoji] = (counts[r.emoji] ?? 0) + 1;
    }
    final myId = _myId();
    final myEmoji = list
        .where((r) => r.userId == myId)
        .map((r) => r.emoji)
        .firstOrNull;

    return Wrap(
      spacing: 4,
      children: [
        for (final e in counts.entries)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: e.key == myEmoji
                  ? colors.reactionOwnBg
                  : colors.reactionOtherBg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: e.key == myEmoji
                    ? colors.reactionOwnBorder
                    : colors.reactionOtherBorder,
              ),
            ),
            child: Text.rich(
              TextSpan(
                children: [
                  // Эмодзи крупнее цифры: глиф эмодзи занимает ~85% кегля,
                  // поэтому 20 читается примерно как текст 24, а подпись-счётчик
                  // остаётся мелкой. По высоте чип (~28 px) ровен иконкам
                  // статуса в той же строке.
                  TextSpan(text: e.key, style: const TextStyle(fontSize: 20)),
                  // Единицу не пишем: одна реакция читается по самому эмодзи,
                  // число появляется начиная с двойки.
                  if (e.value > 1)
                    TextSpan(
                      text: reactionCountLabel(e.value),
                      style: const TextStyle(fontSize: 15),
                    ),
                ],
              ),
              style: TextStyle(color: colors.reactionText),
            ),
          ),
      ],
    );
  }

  /// Нижняя строка пузыря: реакции (эмодзи) слева, затем имя отправителя,
  /// время и статусы — всегда у правого края пузыря, независимо от того,
  /// входящее это сообщение или исходящее.
  Widget _messageFooter({
    required Message m,
    required bool isMine,
    required BubbleColors colors,
    required String time,
    required String senderName,
    required List<Reaction> reactions,
  }) {
    final metaStyle = TextStyle(color: colors.meta, fontSize: 20);
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        // Реакции стоят слева от имени и времени, а не отдельной строкой
        // над ними. Flexible нужен, чтобы много чипов не переполнило строку:
        // Wrap внутри перенесёт их на вторую строку.
        if (reactions.isNotEmpty) ...[
          Flexible(child: _reactionsRow(reactions, colors)),
          const SizedBox(width: 6),
        ],
        // Имя обрезаем многоточием, а время и дату — никогда: они должны
        // быть видны всегда.
        if (!isMine && senderName.isNotEmpty) ...[
          Flexible(
            child: Text(
              senderName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: metaStyle,
            ),
          ),
          Text(', ', style: metaStyle),
        ],
        Text(time, maxLines: 1, softWrap: false, style: metaStyle),
        if (isMine) ...[
          const SizedBox(width: 4),
          // Отмена недоставленного сообщения (PROTOCOL.md §4.5): иконка
          // «мусор» левее иконки статуса, только пока сообщение не ушло
          // получателю.
          if (m.status == 'pending' ||
              m.status == 'queued' ||
              m.status == 'waiting_keys')
            GestureDetector(
              onTap: () => ref
                  .read(outboxProvider.notifier)
                  .cancel(chatId: m.chatId, clientMsgId: m.clientMsgId),
              child: Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Icon(Icons.delete_outline, size: 28, color: colors.meta),
              ),
            ),
          Icon(_statusIcon(m.status), size: 28, color: colors.status),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final messagesAsync = ref.watch(messagesProvider(widget.chatId));
    final reactionsAsync = ref.watch(reactionsProvider(widget.chatId));
    final reactions = reactionsAsync.value ?? const <Reaction>[];

    messagesAsync.whenData((list) {
      if (list.length > _messages.length) {
        _messages = list;
        if (_didInitialScroll) {
          _scrollToBottom(list.length);
          // Новое сообщение пришло при открытом чате — сразу помечаем
          // прочитанным (иначе ответ собеседника «зависает» непрочитанным
          // в списке чатов, пока пользователь не прокрутит список).
          _markLatestRead(list);
        }
      } else {
        _messages = list;
      }
      _markNewMessagesForPreview(list);
    });

    final reactionsBySeq = <int, List<Reaction>>{};
    for (final r in reactions) {
      reactionsBySeq.putIfAbsent(r.seq, () => []).add(r);
    }

    final myId = _myId();
    final profiles = ref.watch(profilesProvider).value ?? const {};

    // Участники чата (из membersJson). Нужны, чтобы вычислить «оппонента»
    // и тип чата, даже если экран открыт из баннера без opponentId/title.
    // Если membersJson не передан (чат открыт из баннера, а в БД его ещё
    // нет) — берём участников из списка чатов, когда они появятся.
    var membersJson = widget.membersJson;
    // Название группы из БД (задаётся через кадр group / group_update_result).
    String? groupTitle;
    final chats = ref.watch(chatsProvider).value ?? const <Chat>[];
    for (final c in chats) {
      if (c.chatId == widget.chatId) {
        if (membersJson == null || membersJson.isEmpty) {
          membersJson = c.membersJson;
        }
        if (c.title.isNotEmpty) groupTitle = c.title;
        break;
      }
    }
    final members = (membersJson ?? '')
        .split(',')
        .where((p) => p.isNotEmpty)
        .toList();
    // Группа: либо больше двух участников, либо префикс chat_id `grp:`
    // (на случай, если membersJson ещё не известен — чат открыт из баннера).
    final isGroup = members.length > 2 || widget.chatId.startsWith('grp:');

    // Оппонент: переданный явно, иначе первый участник, который не я.
    // Для группы оппонента нет (null).
    final opponentId = isGroup
        ? null
        : (widget.opponentId ??
              members.firstWhere((m) => m != myId, orElse: () => ''));

    // TOFU: как только собеседник помечен «ключ изменился» — показываем
    // диалог подтверждения (один раз на собеседника).
    ref.listen<Map<String, String>>(pendingUntrustedProvider, (prev, next) {
      final opp = opponentId;
      if (opp == null) return;
      if (next.containsKey(opp) && !(prev?.containsKey(opp) ?? false)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _showTofuDialog(opp);
        });
      }
    });

    final presenceInfo = opponentId != null
        ? ref.watch(presenceProvider)[opponentId]
        : null;
    final online = presenceInfo?.online ?? false;
    final lastSeen = presenceInfo?.lastSeen ?? 0;

    // Имя в шапке: для личного чата — display_name оппонента; для группы —
    // название из chat_id без префикса (grp:team → «team»); fallback — title.
    final title = opponentId != null
        ? displayNameOf(profiles, opponentId)
        : (groupTitle ?? widget.title ?? groupNameOf(widget.chatId));

    // В группе «онлайн» — если в сети хотя бы один участник (кроме меня).
    final groupOnline =
        isGroup &&
        members.any(
          (m) => m != myId && (ref.watch(presenceProvider)[m]?.online ?? false),
        );
    // Подпись под названием группы: число участников со склонением
    // по правилам русского языка (1 участник, 2 участника, 5 участников).
    // Позже по ней сделаем клик — детально кто и когда был онлайн.
    // Если участники ещё неизвестны (чат открыт из баннера, в БД его нет) —
    // подпись не показываем, чтобы не было «0 участников».
    final groupSubtitle = isGroup && members.isNotEmpty
        ? participantsLabel(members.length)
        : null;

    // Индикатор набора (PROTOCOL.md §4.12): эфемерный, живёт ~5 с.
    // watch нужен, чтобы шапка обновилась и при новом кадре, и когда
    // фоновая чистка погасит индикатор по TTL.
    ref.watch(typingProvider);
    final typingText = typingLabel(
      ref.read(typingProvider.notifier).typers(widget.chatId),
      profiles,
      isGroup: isGroup,
    );

    // Высоту панели ввода измеряем после раскладки: она нужна ленте как
    // нижний отступ, чтобы последнее сообщение оставалось над панелью.
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncComposerHeight());

    // Высота шапки — под аватарку в шапке (см. chat_app_bar.dart): иначе при
    // крупном шрифте аватарка упирается в края AppBar.
    final appBarHeight = chatAppBarHeight(context);

    // Диаметр аватарки отправителя в ленте группы — как у аватарки в шапке
    // чата (та же метрика и тот же масштаб шрифта из Настроек).
    final feedAvatar = chatHeaderAvatarDiameter(context);

    return Scaffold(
      backgroundColor: isDark ? _darkBg : null,
      appBar: ChatAppBar(
        chatId: widget.chatId,
        title: title,
        isGroup: isGroup,
        opponentId: opponentId,
        online: online,
        lastSeen: lastSeen,
        typingText: typingText,
        groupSubtitle: groupSubtitle,
        groupOnline: groupOnline,
        toolbarHeight: appBarHeight,
        onMembersTap: () => _showMembersSheet(members),
        // Тап по аватарке в шапке — полный экран (если аватарка есть).
        onHeaderAvatarTap: isGroup
            ? (_chatAvatarVersion(chats, widget.chatId).isEmpty
                  ? null
                  : () => _openGroupAvatarFullScreen())
            : (opponentId == null ||
                      _profileAvatarVersion(profiles, opponentId).isEmpty
                  ? null
                  : () => _openUserAvatarFullScreen(opponentId)),
        onGroupEdit: () => _showGroupEditSheet(title),
        onClearChat: () => _confirmClear(context),
        onSecurity: opponentId == null
            ? null
            : () => _showSecuritySheet(opponentId),
      ),
      body: Column(
        children: [
          // Баннер безопасности (Гибрид-режим TOFU): собеседник переустановил
          // приложение, его ключ изменился. Мы уже автоматически приняли
          // новый ключ — просто информируем пользователя (не блокируем).
          if (ref.watch(securityNoticeProvider)[widget.chatId] ?? false)
            _securityNoticeBanner(isDark),
          Expanded(
            child: Stack(
              // Ключ ленты: по нему считаем видимую часть (см. _visibleAreaFraction).
              key: _feedKey,
              children: [
                messagesAsync.when(
                  loading: () =>
                      const Center(child: CircularProgressIndicator()),
                  error: (e, _) => Center(child: Text('Ошибка: $e')),
                  data: (list) {
                    if (list.isEmpty) {
                      return const Center(child: Text('Нет сообщений'));
                    }
                    return ScrollablePositionedList.builder(
                      key: ValueKey(widget.chatId),
                      itemScrollController: _scrollController,
                      itemPositionsListener: _positionsListener,
                      // Нижний отступ = высота панели ввода: последнее сообщение
                      // остаётся над панелью, остальные прокручиваются под ней.
                      padding: EdgeInsets.only(bottom: _composerHeight),
                      itemCount: list.length,
                      itemBuilder: (context, i) {
                        final m = list[i];
                        final isMine = m.from == myId;
                        final time = _formatTime(m.clientTs);
                        final reply = _parseReply(m);
                        final forwarded = _parseForwarded(m);
                        final msgReactions = reactionsBySeq[m.seq] ?? const [];
                        final hasMedia = m.mediaJson != null;

                        // Сборка пузыря — функцией от палитры: свой пузырь в
                        // тёмной теме перекрашивается динамически при прокрутке
                        // (см. BubbleTint ниже), поэтому colors известны только
                        // внутри builder'а.
                        Widget buildItem(BubbleColors colors) {
                          // Аватарка отправителя (как в Telegram): только в
                          // группе, только у чужого сообщения и только у
                          // последнего в серии одного автора.
                          final next = i + 1 < list.length ? list[i + 1] : null;
                          final showAvatar = showSenderAvatarInFeed(
                            isGroup: isGroup,
                            isMine: isMine,
                            from: m.from,
                            nextFrom: next?.from,
                          );
                          // Слот под аватарку (аватарка + зазор) — у всех чужих
                          // сообщений группы: у сообщений без аватарки он
                          // остаётся пустым, чтобы пузыри серии стояли на одной
                          // вертикали, а аватарка «закрывала» серию снизу.
                          final avatarSlot = isGroup && !isMine
                              ? feedAvatar + kFeedAvatarGap
                              : 0.0;

                          final content = Column(
                            crossAxisAlignment: isMine
                                ? CrossAxisAlignment.end
                                : CrossAxisAlignment.start,
                            children: [
                              if (forwarded != null)
                                _forwardedBlock(forwarded, colors),
                              if (reply != null)
                                _replyBlock(reply, colors, _scrollToSeq),
                              if (hasMedia) _mediaBubble(m, colors),
                              // Не удалось расшифровать входящее (enc=signal_error):
                              // показываем предупреждение и кнопку запроса ключей.
                              if (m.enc == 'signal_error')
                                _signalErrorBlock(m, colors, opponentId),
                              // Групповое сообщение ждёт ключ (enc=pending_key):
                              // SKDM ещё не пришёл. Показываем «ожидание ключа»,
                              // расшифруется автоматически при получении SKDM.
                              if (m.enc == 'pending_key')
                                _pendingKeyBlock(colors),
                              if (m.payload.isNotEmpty &&
                                  m.enc != 'signal_error' &&
                                  m.enc != 'pending_key')
                                _buildMessageText(m.payload, colors),
                              if (m.payload.isNotEmpty &&
                                  m.enc != 'pending_key')
                                _previewBlock(m.payload, colors),
                            ],
                          );

                          // Нижняя строка пузыря: реакции слева, имя и время —
                          // всегда справа (см. _BubbleLayout).
                          final footer = _messageFooter(
                            m: m,
                            isMine: isMine,
                            colors: colors,
                            time: time,
                            senderName: displayNameOf(profiles, m.from),
                            reactions: msgReactions,
                          );

                          final bubble = Container(
                            padding: EdgeInsets.all(isDark ? 15 : 20),
                            decoration: BoxDecoration(
                              color: colors.background,
                              borderRadius: BorderRadius.circular(12),
                              border: colors.border == null
                                  ? null
                                  : Border.all(color: colors.border!),
                            ),
                            // Ширина пузыря = max(контент, нижняя строка),
                            // поэтому у коротких сообщений реакции и имя со
                            // временем сами расширяют пузырь вправо.
                            child: _BubbleLayout(
                              alignContentRight: isMine,
                              children: [content, footer],
                            ),
                          );

                          // Отступ «пустой» стороны баббла — доля ширины экрана
                          // (12%, но не меньше 40 px): на телефоне бабблы шире,
                          // на десктопе остаётся заметный отступ.
                          final sideGap =
                              (MediaQuery.sizeOf(context).width * 0.12).clamp(
                                40.0,
                                double.infinity,
                              );

                          return GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            // Меню открываем в точке нажатия (как правая кнопка мыши),
                            // а не в левом верхнем углу экрана.
                            onLongPressStart: (d) =>
                                _showMessageMenu(context, m, d.globalPosition),
                            onSecondaryTapDown: (d) =>
                                _showMessageMenu(context, m, d.globalPosition),
                            child: Padding(
                              padding: EdgeInsets.only(
                                left: isMine ? sideGap : 8,
                                right: isMine ? 8 : sideGap,
                                top: 4,
                                bottom: 4,
                              ),
                              child: Align(
                                alignment: isMine
                                    ? Alignment.centerRight
                                    : Alignment.centerLeft,
                                child: MessageAvatarRow(
                                  avatar: showAvatar
                                      ? UserAvatar(
                                          key: Key(
                                            'msg-avatar-${m.clientMsgId}',
                                          ),
                                          clientId: m.from,
                                          radius: feedAvatar / 2,
                                        )
                                      : null,
                                  // Слот аватарки резервирует сама строка ленты
                                  // (в padding его нет — иначе пузырь с
                                  // аватаркой уехал бы вправо на её ширину).
                                  placeholderWidth: avatarSlot,
                                  // Тап по аватарке — полный экран (если она
                                  // есть; заглушка-буква не кликабельна).
                                  onTap:
                                      showAvatar &&
                                          _profileAvatarVersion(
                                            profiles,
                                            m.from,
                                          ).isNotEmpty
                                      ? () => _openUserAvatarFullScreen(m.from)
                                      : null,
                                  child: bubble,
                                ),
                              ),
                            ),
                          );
                        }

                        // Свой пузырь в тёмной теме — оттенок по положению в
                        // ленте, пересчитывается при прокрутке (см. BubbleTint
                        // и BubbleColors.ownBubbleDepth). Чужие пузыри и
                        // светлая тема — фиксированная палитра, как раньше.
                        if (isMine && isDark) {
                          return BubbleTint(
                            index: i,
                            positions: _positionsListener.itemPositions,
                            builder: (_, depth) =>
                                buildItem(BubbleColors.resolveOwnDark(depth)),
                          );
                        }
                        return buildItem(
                          BubbleColors.resolve(isDark: isDark, isOwn: isMine),
                        );
                      },
                    );
                  },
                ),
                if (_showScrollDown)
                  Positioned(
                    right: 16,
                    // Кнопка «вниз» — над панелью ввода, а не под ней.
                    bottom: _composerHeight + 16,
                    child: FloatingActionButton.small(
                      heroTag: 'scrollDown',
                      backgroundColor: isDark
                          ? _darkMsgBg.withValues(alpha: 0.8)
                          : Colors.white.withValues(alpha: 0.8),
                      foregroundColor: isDark ? _darkMsgText : Colors.black87,
                      onPressed: () => _scrollToBottom(_messages.length),
                      child: const Icon(Icons.arrow_downward),
                    ),
                  ),
                // Панель ввода поверх ленты: полупрозрачная подложка (фон
                // чата с прозрачностью), поэтому при прокрутке сообщения
                // просвечивают сквозь неё и под системным навбаром.
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: KeyedSubtree(
                    key: _composerKey,
                    child: Container(
                      color:
                          (isDark
                                  ? _darkBg
                                  : Theme.of(context).scaffoldBackgroundColor)
                              .withValues(alpha: _composerAlpha),
                      child: SafeArea(
                        top: false,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // Блок «В ответ» — внутри панели, над полем ввода.
                            if (_replyTo != null)
                              Container(
                                color: isDark ? _darkMsgBg : Colors.black12,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            'В ответ ${displayNameOf(profiles, _replyTo!.from)}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 18,
                                              fontWeight: FontWeight.bold,
                                              color: isDark
                                                  ? _darkMsgText
                                                  : null,
                                            ),
                                          ),
                                          Text(
                                            _replyPreview(_replyTo!),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 16,
                                              color: isDark
                                                  ? _darkTime
                                                  : Colors.black54,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    IconButton(
                                      icon: const Icon(Icons.close),
                                      onPressed: () =>
                                          setState(() => _replyTo = null),
                                    ),
                                  ],
                                ),
                              ),
                            Padding(
                              padding: const EdgeInsets.all(8),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  IconButton(
                                    icon: _uploading
                                        ? const SizedBox(
                                            width: 20,
                                            height: 20,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                            ),
                                          )
                                        : const Icon(
                                            Icons.attach_file,
                                            size: 28,
                                          ),
                                    onPressed: _uploading
                                        ? null
                                        : _pickAndSendMedia,
                                    tooltip: 'Прикрепить',
                                  ),
                                  Expanded(
                                    child: TextField(
                                      controller: _controller,
                                      focusNode: _focusNode,
                                      keyboardType: TextInputType.multiline,
                                      textInputAction: TextInputAction.newline,
                                      onChanged: _maybeSendTyping,
                                      minLines: 1,
                                      maxLines: 6,
                                      style: TextStyle(
                                        color: isDark ? _darkMsgText : null,
                                        fontSize: 20,
                                      ),
                                      decoration: InputDecoration(
                                        hintText: 'Сообщение',
                                        hintStyle: const TextStyle(
                                          fontSize: 20,
                                        ),
                                        filled: isDark,
                                        fillColor: isDark ? _darkInputBg : null,
                                        border: OutlineInputBorder(
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                          borderSide: isDark
                                              ? BorderSide.none
                                              : const BorderSide(),
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  IconButton.filled(
                                    icon: const Icon(Icons.send, size: 32),
                                    onPressed: _send,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Bottom sheet со списком участников группы: аватарка, имя и статус
  /// (в сети / был(а) X назад). Текущий пользователь всегда первым.
  Future<void> _showMembersSheet(List<String> members) async {
    final myId = _myId();
    // Себя ставим в начало списка, остальных — в исходном порядке.
    final ordered = [
      if (members.contains(myId)) myId,
      ...members.where((m) => m != myId),
    ];
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) {
        final isDark = Theme.of(ctx).brightness == Brightness.dark;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    participantsLabel(members.length),
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: ordered.length,
                  itemBuilder: (c, i) {
                    final id = ordered[i];
                    final info = ref.watch(presenceProvider)[id];
                    final online = info?.online ?? false;
                    final lastSeen = info?.lastSeen ?? 0;
                    final name = displayNameOf(_profiles(), id);
                    // Своя компактная строка вместо ListTile: двухстрочный
                    // ListTile (72/64 px) выглядел разряженно. Держим высоту
                    // как у однострочного ListTile в шторке «Переслать»:
                    // 56 px + поправка плотности платформы (на Linux −8 → 48).
                    // Аватарка здесь фиксированная (40 px) — шторки не
                    // масштабируем.
                    final rowHeight =
                        56.0 +
                        Theme.of(ctx).visualDensity.baseSizeAdjustment.dy;
                    return ConstrainedBox(
                      constraints: BoxConstraints(minHeight: rowHeight),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 4,
                        ),
                        child: Row(
                          children: [
                            UserAvatar(clientId: id, radius: 20),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    name,
                                    style: const TextStyle(fontSize: 20),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  Text(
                                    presenceStatusText(
                                      online: online,
                                      lastSeen: lastSeen,
                                    ),
                                    style: TextStyle(
                                      fontSize: 14,
                                      color: online
                                          ? Colors.green
                                          : (isDark
                                                ? _darkPreview
                                                : Colors.black54),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// Bottom sheet редактирования группы (по образцу экрана профиля):
  /// «Изменить название» и «Сменить аватарку».
  Future<void> _showGroupEditSheet(String currentTitle) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Редактировать группу',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                  ),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.edit),
                title: const Text(
                  'Изменить название',
                  style: TextStyle(fontSize: 20),
                ),
                onTap: () => Navigator.pop(ctx, 'title'),
              ),
              ListTile(
                leading: const Icon(Icons.photo_camera),
                title: const Text(
                  'Сменить аватарку',
                  style: TextStyle(fontSize: 20),
                ),
                onTap: () => Navigator.pop(ctx, 'avatar'),
              ),
            ],
          ),
        );
      },
    );
    if (!mounted || action == null) return;
    if (action == 'title') {
      await _editGroupName(currentTitle);
    } else if (action == 'avatar') {
      await _pickAndUploadGroupAvatar();
    }
  }

  /// Диалог смены названия группы (по образцу смены имени в профиле).
  /// Валидация: 1–64 символа после trim. Отправляем кадр `group_update`,
  /// локально название обновится по `group_update_result`/`group`.
  Future<void> _editGroupName(String current) async {
    final controller = TextEditingController(text: current);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Название группы'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 64,
          decoration: const InputDecoration(hintText: 'Название группы'),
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
    if (!mounted) return;

    if (result.isEmpty || result.length > 64) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Название должно быть от 1 до 64 символов'),
        ),
      );
      return;
    }
    if (result == current) return;

    final ok = ref
        .read(wsClientProvider)
        .sendGroupUpdate(chatId: widget.chatId, title: result);
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Нет соединения с сервером')),
      );
    }
  }

  /// Открыть аватарку пользователя на полный экран (тап по аватарке в ленте
  /// группы или в шапке 1:1).
  void _openUserAvatarFullScreen(String clientId) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AvatarFullScreen(clientId: clientId),
      ),
    );
  }

  /// Открыть аватарку группы на полный экран (тап по аватарке в шапке).
  void _openGroupAvatarFullScreen() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AvatarFullScreen(chatId: widget.chatId),
      ),
    );
  }

  /// Смена аватарки группы: выбор файла → кроп kAvatarSize×kAvatarSize → загрузка
  /// (`PUT /avatar?chat_id=...`). Локально версия обновится по кадру `group`.
  Future<void> _pickAndUploadGroupAvatar() async {
    if (_uploading) return;

    // 1. Выбор файла (как в профиле: фильтр по расширениям в обоих регистрах).
    XFile? picked;
    try {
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
    if (!mounted) return;

    // 2. Кроп: пользователь двигает/масштабирует, получаем JPEG kAvatarSize.
    final cropped = await Navigator.of(context).push<Uint8List>(
      MaterialPageRoute(
        builder: (_) => AvatarCropper(file: File(picked!.path)),
      ),
    );
    if (cropped == null || !mounted) return;

    // 3. Загрузка на сервер (аватарка группы).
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
      // Адрес выбранного на логине сервера (а не дефолтный 127.0.0.1).
      baseUrl: ref.read(httpBaseProvider),
    ).upload(cropped, chatId: widget.chatId);
    if (!mounted) return;
    setState(() => _uploading = false);

    if (version == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Не удалось загрузить аватарку группы')),
      );
      return;
    }
    // Сразу пишем версию в локальную БД, не дожидаясь кадра group:
    // так аватарка обновится мгновенно и не потеряется, если кадр не дойдёт.
    final db = ref.read(databaseProvider);
    if (db != null) {
      // Через слой: непустая версия обновит и «последнюю известную».
      await setChatVersion(db, chatId: widget.chatId, version: version);
    }
  }

  // ---------- E2E: безопасность (TOFU, signal_error) ----------

  /// Форматирует fingerprint (60 цифр) в 12 групп по 5 цифр через пробел.
  String _formatFingerprint(String raw) {
    final digits = raw.replaceAll(RegExp(r'\D'), '');
    final groups = <String>[];
    for (var i = 0; i < digits.length; i += 5) {
      final end = (i + 5 < digits.length) ? i + 5 : digits.length;
      groups.add(digits.substring(i, end));
    }
    return groups.join(' ');
  }

  /// Показывает диалог подтверждения смены identity key собеседника (TOFU).
  /// «Подтвердить» → trustIdentity + resendAll; «Отмена» → сообщение
  /// остаётся в статусе untrusted_identity (можно передумать позже).
  Future<void> _showTofuDialog(String opponentId) async {
    final signal = ref.read(signalServiceProvider);
    if (signal == null) return;
    final remote = ProtocolAddress(name: opponentId, deviceId: 1);

    // Fingerprint нового ключа (если уже сохранён в БД).
    final fp = await signal.fingerprint(remote);
    if (!mounted) return;

    final name = displayNameOf(_profiles(), opponentId);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Ключ безопасности изменился'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'У собеседника «$name» изменился ключ шифрования. '
              'Это происходит при переустановке приложения или входе '
              'с нового устройства.',
            ),
            const SizedBox(height: 12),
            const Text(
              'Сверьте отпечаток ключа с собеседником по другому каналу. '
              'Если он совпадает — подтвердите.',
            ),
            if (fp != null) ...[
              const SizedBox(height: 12),
              SelectableText(
                _formatFingerprint(fp),
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 16,
                  letterSpacing: 1,
                ),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Подтвердить'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    // Подтверждаем новый ключ: берём свежий bundle и сохраняем его ключ.
    final token = await _token();
    if (token == null) return;
    final bundle = await signal.fetchBundle(token: token, userId: opponentId);
    if (bundle == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Не удалось получить ключ собеседника')),
        );
      }
      return;
    }
    await signal.trustIdentity(
      remote,
      PublicKey.deserialize(bytes: bundle.identityKey()),
    );
    if (!mounted) return;
    ref.read(pendingUntrustedProvider.notifier).clear(opponentId);
    // Повторяем отправку отложенных сообщений с новым ключом.
    await ref.read(outboxProvider.notifier).resendAll();
  }

  /// Запрос ключей собеседника (кнопка «Запросить ключи» у signal_error).
  /// Шлём key_request и переводим сообщение в waiting_keys.
  Future<void> _requestKeys(Message m, String opponentId) async {
    final ok = ref.read(wsClientProvider).sendKeyRequest(to: opponentId);
    if (!ok) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Нет соединения с сервером')),
        );
      }
      return;
    }
    final db = ref.read(databaseProvider);
    if (db != null) {
      await db.updateMessageStatusByClientMsgId(m.clientMsgId, 'waiting_keys');
    }
  }

  /// Показывает fingerprint собеседника (кнопка «Безопасность» в шапке).
  Future<void> _showSecuritySheet(String opponentId) async {
    final signal = ref.read(signalServiceProvider);
    if (signal == null) return;
    final remote = ProtocolAddress(name: opponentId, deviceId: 1);
    final fp = await signal.fingerprint(remote);
    if (!mounted) return;
    final name = displayNameOf(_profiles(), opponentId);

    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Безопасность',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 12),
                Text(
                  'Отпечаток ключа с «$name». Сверьте его с собеседником '
                  'по другому каналу — если совпадает, переписка защищена.',
                  style: const TextStyle(fontSize: 16),
                ),
                const SizedBox(height: 12),
                if (fp != null)
                  SelectableText(
                    _formatFingerprint(fp),
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 16,
                      letterSpacing: 1,
                    ),
                  )
                else
                  const Text(
                    'Ключ собеседника ещё не получен (сессии нет).',
                    style: TextStyle(fontSize: 16),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Блок «не удалось расшифровать» для входящего сообщения (enc=signal_error).
  /// Показывает предупреждение и кнопку «Запросить ключи» (шлёт key_request).
  Widget _signalErrorBlock(Message m, BubbleColors colors, String? opponentId) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: colors.errorBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.errorBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.lock_outline, size: 20, color: colors.errorIcon),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  'Не удалось расшифровать сообщение',
                  style: TextStyle(fontSize: 16, color: colors.errorText),
                ),
              ),
            ],
          ),
          if (opponentId != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  // В тёмной теме кнопка красится в акцент пузыря (в светлой —
                  // из primary темы, как было).
                  foregroundColor: colors.isDark ? colors.link : null,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  minimumSize: const Size(0, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: const Icon(Icons.vpn_key_outlined, size: 18),
                label: const Text(
                  'Запросить ключи',
                  style: TextStyle(fontSize: 16),
                ),
                onPressed: () => _requestKeys(m, opponentId),
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'Ключ собеседника недоступен.',
                style: TextStyle(
                  fontSize: 14,
                  color: colors.quote ?? Colors.black54,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Блок «ожидание ключа» для группового сообщения (enc=pending_key).
  ///
  /// SKDM от отправителя ещё не пришёл (например, мы зашли в группу позже).
  /// Сообщение расшифруется автоматически, как только придёт SKDM
  /// (см. _retryPendingKey в auth_provider). Показываем нейтральный
  /// жёлтый индикатор ожидания — это НЕ ошибка.
  Widget _pendingKeyBlock(BubbleColors colors) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: colors.pendingBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.pendingBorder),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.vpn_key_outlined, size: 20, color: colors.pendingIcon),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              'Ожидание ключа… сообщение расшифруется автоматически',
              style: TextStyle(fontSize: 16, color: colors.pendingText),
            ),
          ),
        ],
      ),
    );
  }

  /// Жёлтый баннер «ключ безопасности изменился» (Гибрид-режим TOFU).
  ///
  /// Показывается, когда собеседник переустановил приложение и его identity
  /// key сменился. Мы уже автоматически приняли новый ключ — баннер лишь
  /// информирует пользователя (не блокирует переписку). Закрывается крестиком.
  Widget _securityNoticeBanner(bool isDark) {
    return Material(
      color: Colors.amber.withValues(alpha: isDark ? 0.18 : 0.25),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.only(top: 2),
              child: Icon(Icons.gpp_maybe, size: 22, color: Colors.orange),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Ключ безопасности собеседника изменился. Это нормально, '
                'если он переустановил приложение. Новый ключ принят '
                'автоматически.',
                style: TextStyle(
                  fontSize: 15,
                  color: isDark ? _darkMsgText : Colors.black87,
                ),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.close, size: 20),
              tooltip: 'Скрыть',
              visualDensity: VisualDensity.compact,
              onPressed: () => ref
                  .read(securityNoticeProvider.notifier)
                  .dismiss(widget.chatId),
            ),
          ],
        ),
      ),
    );
  }

  IconData _statusIcon(String status) {
    switch (status) {
      case 'read':
        return Icons.done_all;
      case 'delivered':
        return Icons.check;
      case 'waiting_keys':
        // Ждём ключи собеседника для E2E — сообщение ещё не отправлено.
        return Icons.vpn_key_outlined;
      case 'untrusted_identity':
        // Ключ собеседника изменился — ждём подтверждения (TOFU).
        return Icons.gpp_maybe;
      default:
        return Icons.schedule;
    }
  }
}

/// Подпись числа участников со склонением по правилам русского языка:
/// 1 участник, 2 участника, 5 участников, 21 участник, 22 участника и т.д.
String participantsLabel(int count) {
  return Intl.plural(
    count,
    locale: 'ru',
    one: '$count участник', // 1, 21, 31...
    few: '$count участника', // 2, 3, 4, 22...
    many: '$count участников', // 0, 5-20, 25...
    other: '$count участника', // для дробных чисел
    name: 'participants',
    args: [count],
  );
}

/// Подпись-счётчик у эмодзи-реакции: число пишем только начиная с двойки,
/// у одиночной реакции счётчик не показываем (emoji читается сам по себе).
String reactionCountLabel(int count) => count > 1 ? ' $count' : '';

String previewText(String payload, {int maxChars = 60}) {
  var s = payload.trim();
  s = s.replaceAll(RegExp(r'[\r\n]+'), ' ');
  s = s.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '');
  s = s.trim();
  if (s.length > maxChars) {
    s = '${s.substring(0, maxChars)}...';
  }
  return s;
}

class _LinkRecognizer extends TapGestureRecognizer {
  _LinkRecognizer(String url) {
    onTap = () async {
      final uri = Uri.tryParse(url);
      if (uri == null) return;
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
    };
  }
}

/// Раскладка содержимого пузыря сообщения: сверху контент, снизу нижняя
/// строка (реакции + имя/время/статусы).
///
/// Обычный Column не умеет прижать нижнюю строку к правому краю пузыря, когда
/// ширина пузыря определяется контентом, а IntrinsicWidth здесь ломает медиа
/// (фото и видео). Поэтому дети меряются теми же свободными ограничениями,
/// что давал Column, а ширина пузыря считается как max(контент, нижняя
/// строка): у коротких сообщений чипы реакций и имя со временем сами
/// расширяют пузырь, при этом строка всегда стоит у его правого края.
class _BubbleLayout extends MultiChildRenderObjectWidget {
  const _BubbleLayout({
    required this.alignContentRight,
    required super.children,
  });

  /// true для исходящих: контент прижат вправо (как раньше у Column с
  /// crossAxisAlignment.end), у входящих контент остаётся слева.
  final bool alignContentRight;

  @override
  _RenderBubbleLayout createRenderObject(BuildContext context) =>
      _RenderBubbleLayout(alignContentRight: alignContentRight);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderBubbleLayout renderObject,
  ) {
    renderObject.alignContentRight = alignContentRight;
  }
}

class _BubbleParentData extends ContainerBoxParentData<RenderBox> {}

/// Рендер-объект для [_BubbleLayout]: два ребёнка — контент и нижняя строка.
class _RenderBubbleLayout extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _BubbleParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _BubbleParentData> {
  _RenderBubbleLayout({required bool alignContentRight})
    : _alignContentRight = alignContentRight;

  /// Отступ между контентом и нижней строкой (бывший SizedBox(height: 4)).
  static const double _footerGap = 4;

  bool _alignContentRight;

  set alignContentRight(bool value) {
    if (value == _alignContentRight) return;
    _alignContentRight = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _BubbleParentData) {
      child.parentData = _BubbleParentData();
    }
  }

  @override
  void performLayout() {
    final content = firstChild!;
    final footer = childAfter(content)!;
    // Контент и строка меряются свободными ограничениями — ровно так же, как
    // их мерял Column, поэтому медиа и карточки превью не меняют размер.
    content.layout(constraints.loosen(), parentUsesSize: true);
    footer.layout(constraints.loosen(), parentUsesSize: true);

    final width = content.size.width > footer.size.width
        ? content.size.width
        : footer.size.width;
    final height = content.size.height + _footerGap + footer.size.height;
    size = constraints.constrain(Size(width, height));

    (content.parentData! as _BubbleParentData).offset = Offset(
      _alignContentRight ? size.width - content.size.width : 0,
      0,
    );
    (footer.parentData! as _BubbleParentData).offset = Offset(
      size.width - footer.size.width,
      content.size.height + _footerGap,
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return defaultHitTestChildren(result, position: position);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
  }
}

/// Версия аватарки пользователя для показа ('' — аватарки нет).
///
/// Та же логика, что у `UserAvatar` и полноэкранного просмотра: текущая
/// версия, а если сервер прислал пустую — последняя известная (деградация).
String _profileAvatarVersion(Map<String, Profile> profiles, String clientId) {
  final profile = profiles[clientId];
  if (profile == null) return '';
  return displayVersion(profile.avatarVersion, profile.lastKnownAvatarVersion);
}

/// Версия аватарки группы для показа ('' — аватарки нет).
String _chatAvatarVersion(List<Chat> chats, String chatId) {
  for (final c in chats) {
    if (c.chatId == chatId) {
      return displayVersion(c.avatarVersion, c.lastKnownAvatarVersion);
    }
  }
  return '';
}
