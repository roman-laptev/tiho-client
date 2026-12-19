import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/status.dart' as ws_status;
import 'package:web_socket_channel/web_socket_channel.dart';

const Duration _connectTimeout = Duration(seconds: 5);

/// Код закрытия «сессию вытеснило другое устройство» (PROTOCOL.md §8).
/// Сервер закрывает старое соединение этим кодом при повторном `auth`
/// того же пользователя. Автоматически переподключаться в этом случае
/// нельзя — иначе два устройства будут бесконечно выбивать друг друга.
const int kCloseSuperseded = 4409;

class WsClient {
  /// [url] можно задать сразу или при каждом [connect] — тогда смена
  /// адреса сервера не требует пересоздания клиента.
  WsClient({String? url}) : _url = url;

  String? _url;

  /// Текущий адрес WebSocket (null — ещё не задан).
  String? get url => _url;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;

  final _frames = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get frames => _frames.stream;

  final _connected = StreamController<bool>.broadcast();
  Stream<bool> get connected => _connected.stream;
  bool _isConnected = false;
  bool get isConnected => _isConnected;

  /// Код закрытия последнего соединения (null — закрыто без кода или
  /// соединение ещё живо). Нужен, чтобы отличить «вытеснен другим
  /// устройством» (4409) от обычного обрыва сети.
  int? _lastCloseCode;
  int? get lastCloseCode => _lastCloseCode;

  Timer? _pongTimeout;

  bool _disconnectedNotified = false;

  /// Номер последней попытки подключения. Побеждает всегда последняя:
  /// события устаревшего (вытесненного) сокета не должны гасить актуальный.
  /// Нужно из-за гонки, когда connect() вызывают дважды подряд (например,
  /// автовход в build() и onResume — оба видят isConnected == false,
  /// пока первый ещё ждёт установки соединения).
  int _connectSeq = 0;

  /// [url] — адрес конкретного подключения (переопределяет сохранённый).
  Future<void> connect(String token, {String? url}) async {
    if (url != null) _url = url;
    final seq = ++_connectSeq;
    final opened = await _open(seq);
    // Пока открывались, мог прийти более новый connect() — тогда он
    // отправит auth сам, а мы не вмешиваемся.
    if (!opened || seq != _connectSeq) return;
    send({'type': 'auth', 'proto_version': 1, 'token': token});
  }

  /// Возвращает true, если соединение установлено и оно актуально.
  Future<bool> _open(int seq) async {
    await _closeChannel();
    if (seq != _connectSeq) return false;

    final target = _url;
    if (target == null) {
      throw StateError('WsClient: не задан адрес сервера');
    }
    final ws = await WebSocket.connect(target).timeout(_connectTimeout);
    if (seq != _connectSeq) {
      // Нас вытеснили, пока шёл хендшейк: лишний сокет закрываем.
      try {
        await ws.close(ws_status.normalClosure);
      } catch (_) {}
      return false;
    }
    final channel = IOWebSocketChannel(ws);
    _channel = channel;

    _isConnected = true;
    _disconnectedNotified = false;
    _lastCloseCode = null;
    _connected.add(true);

    _sub = channel.stream.listen(
      _onData,
      onError: (e) {
        // События уже заменённого сокета игнорируем.
        if (!identical(_channel, channel)) return;
        _onDisconnected();
      },
      onDone: () {
        if (!identical(_channel, channel)) return;
        // Код закрытия нужен, чтобы отличить вытеснение (4409) от обрыва.
        _lastCloseCode = channel.closeCode;
        _onDisconnected();
      },
      cancelOnError: true,
    );

    _startPing();
    return true;
  }

  void _onData(dynamic raw) {
    if (raw is! String) return;
    Map<String, dynamic> frame;
    try {
      frame = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }

    final type = frame['type'] as String?;

    if (type == 'ping') {
      send({'type': 'pong', 'ts': DateTime.now().millisecondsSinceEpoch});
      _resetPongTimeout();
      return;
    }
    _resetPongTimeout();

    _frames.add(frame);
  }

  // Таймаут на отсутствие ping от сервера. Отдельный периодический таймер
  // не нужен: сервер сам шлёт ping каждые 30 сек, а _resetPongTimeout
  // перезапускается на каждом входящем кадре.
  void _startPing() {
    _resetPongTimeout();
  }

  void _resetPongTimeout() {
    _pongTimeout?.cancel();
    _pongTimeout = Timer(const Duration(seconds: 90), () {
      _onDisconnected();
    });
  }

  void _onDisconnected() {
    if (_disconnectedNotified) return;
    _disconnectedNotified = true;
    _isConnected = false;
    _connected.add(false);
    _pongTimeout?.cancel();
    _sub?.cancel();
    _sub = null;
    _channel = null;
  }

  bool send(Map<String, dynamic> frame) {
    final ch = _channel;
    if (ch == null || !_isConnected) return false;
    try {
      ch.sink.add(jsonEncode(frame));
      return true;
    } catch (_) {
      return false;
    }
  }

  bool sendMsg({
    required String chatId,
    required String clientMsgId,
    required String payload,
    String enc = 'none',
    String? to,
    Map<String, dynamic>? replyTo,
    Map<String, dynamic>? forwardedFrom,
    Map<String, dynamic>? media,
  }) {
    return send({
      'type': 'msg',
      'chat_id': chatId,
      'client_msg_id': clientMsgId,
      'enc': enc,
      'payload': payload,
      'client_ts': DateTime.now().millisecondsSinceEpoch,
      // Адресная доставка (SKDM): сервер отдаст кадр только этому участнику
      // (и поставит в его персональную очередь, если он офлайн).
      if (to != null) 'to': to,
      if (replyTo != null) 'reply_to': replyTo,
      if (forwardedFrom != null) 'forwarded_from': forwardedFrom,
      if (media != null) 'media': media,
    });
  }

  /// Отмена недоставленного сообщения (PROTOCOL.md §4.5).
  /// Ответ придёт кадром `msg_cancel_result`.
  bool sendMsgCancel({required String chatId, required String clientMsgId}) {
    return send({
      'type': 'msg_cancel',
      'chat_id': chatId,
      'client_msg_id': clientMsgId,
    });
  }

  bool sendAck({required String chatId, required int seq}) {
    return send({'type': 'ack', 'chat_id': chatId, 'seq': seq});
  }

  bool sendRead({required String chatId, required int upTo}) {
    return send({
      'type': 'read',
      'chat_id': chatId,
      'up_to': upTo,
      'read_ts': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// Запрос актуального статуса участника (PROTOCOL.md §3.2).
  /// Ответ придёт обычным кадром `presence`.
  bool sendPresenceQuery({required String clientId}) {
    return send({'type': 'presence_query', 'client_id': clientId});
  }

  /// Активность приложения (PROTOCOL.md §3.3): false — приложение ушло в фон,
  /// true — вернулось на передний план. В фоне соединение остаётся открытым
  /// (доставка `msg` работает), но собеседники видят «не в сети».
  bool sendPresenceActive(bool active) {
    return send({'type': 'presence_set', 'active': active});
  }

  /// Индикатор набора (PROTOCOL.md §4.12). Кадр эфемерный: ответа нет,
  /// сервер пересылает его остальным участникам чата и ничего не хранит.
  bool sendTyping({required String chatId}) {
    return send({'type': 'typing', 'chat_id': chatId});
  }

  bool sendReaction({
    required String chatId,
    required int seq,
    required String? emoji,
  }) {
    return send({
      'type': 'reaction',
      'chat_id': chatId,
      'seq': seq,
      'emoji': emoji,
    });
  }

  /// Смена отображаемого имени (PROTOCOL.md §4.9).
  /// Ответ придёт кадром `profile_update_result`.
  bool sendProfileUpdate(String displayName) {
    return send({'type': 'profile_update', 'display_name': displayName});
  }

  /// Запрос ключей собеседника (E2E, PROTOCOL.md §4.10).
  /// Сервер перешлёт адресату кадр `key_request`, тот опубликует bundle,
  /// после чего мы сможем его скачать через `GET /keys/{to}`.
  bool sendKeyRequest({required String to}) {
    return send({'type': 'key_request', 'to': to});
  }

  /// Смена названия и/или аватарки группы (PROTOCOL.md §4.10).
  /// Пустые поля не отправляем — сервер трактует их как «не менять».
  /// Ответ придёт кадром `group_update_result`.
  bool sendGroupUpdate({
    required String chatId,
    String? title,
    String? avatarVersion,
  }) {
    final frame = <String, dynamic>{'type': 'group_update', 'chat_id': chatId};
    if (title != null && title.isNotEmpty) frame['title'] = title;
    if (avatarVersion != null && avatarVersion.isNotEmpty) {
      frame['avatar_version'] = avatarVersion;
    }
    return send(frame);
  }

  Future<void> _closeChannel() async {
    await _sub?.cancel();
    _sub = null;
    try {
      await _channel?.sink.close(ws_status.normalClosure);
    } catch (_) {}
    _channel = null;
  }

  Future<void> disconnect() async {
    _pongTimeout?.cancel();
    await _closeChannel();
    _onDisconnected();
  }

  Future<void> dispose() async {
    await disconnect();
    await _frames.close();
    await _connected.close();
  }
}
