// Живой стенд видеозвонков: Flutter (Linux, настоящие камера и микрофон) ↔
// headless Chromium (fake-устройства) через настоящий tiho-server + TURN.
//
// Сам стенд (harness.html, config.json, скрипты запуска, README) лежит в
// `tool/livecheck_video/`. Что делает тест:
//  - поднимает статический сервер (python3 http.server) для harness.html стенда;
//  - запускает google-chrome --headless=new с --use-fake-device-for-media-stream
//    и --use-fake-ui-for-media-stream, управляет им по CDP (Runtime.evaluate);
//  - подключается к tiho-server по WebSocket как `alice` и создаёт настоящий
//    CallService + FlutterCallRtc (реальный flutter_webrtc: камера/микрофон);
//  - Chrome играет роль `bob`: callee (отвечает на call_offer) или caller;
//  - собирает getStats() с обеих сторон и пишет всё в $VV_WORK/live.log.
//
// Сервер стенда должен быть уже запущен (config.json из tool/livecheck_video):
//   :18080 — HTTP/WS, :13478 — TURN (allow_private_peers).
// Запуск: tool/livecheck_video/run-live.sh (поднимает сервер и чистит логи),
// либо вручную после старта сервера:
//   flutter test integration_test/call_video_live_test.dart -d linux --no-pub

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:integration_test/integration_test.dart';
import 'package:messenger_client/services/call_service.dart';

const String _wsUrl = 'ws://127.0.0.1:18080/ws';
const String _aliceToken = 'alice-secret-vv';
const String _bobToken = 'bob-secret-vv';
const int _harnessPort = 18099;
const int _cdpPort = 9224;
const int _turnPort = 13478;

/// Каталог стенда (harness.html, config.json). По умолчанию —
/// `tool/livecheck_video` в репозитории (CWD `flutter test` = корень client/);
/// можно переопределить переменной VV_DIR.
final String _harnessDir =
    Platform.environment['VV_DIR'] ?? 'tool/livecheck_video';

/// Рабочий каталог прогона (логи, профиль Chrome) — вне репозитория.
final String _workDir = Platform.environment['VV_WORK'] ?? '/tmp/vv';

final String _logPath = Platform.environment['VV_LOG'] ?? '$_workDir/live.log';

/// Журнал стенда: stdout (виден в логе `flutter test`) + файл.
void _say(String line) {
  final s = '${DateTime.now().toIso8601String()} $line';
  // ignore: avoid_print
  print('LIVE $line');
  try {
    File(_logPath).writeAsStringSync('$s\n', mode: FileMode.append);
  } catch (_) {}
}

/// Короткое описание signaling-кадра для лога (без полного SDP).
String _frameBrief(Map<String, dynamic> f) {
  final parts = <String>[];
  parts.add('keys=${f.keys.join(',')}');
  if (f.containsKey('call_id')) parts.add('call_id=${f['call_id']}');
  if (f.containsKey('video')) parts.add('video=${f['video']}');
  final sdp = f['sdp'];
  if (sdp is String) {
    parts.add(
      'sdp_len=${sdp.length} m_audio=${sdp.contains('m=audio')} '
      'm_video=${sdp.contains('m=video')}',
    );
  }
  final c = f['candidate'];
  if (c is Map) {
    final raw = '${c['candidate']}';
    final head = raw.split(' ').take(8).join(' ');
    parts.add('candidate="$head"');
  }
  if (f.containsKey('reason')) parts.add('reason=${f['reason']}');
  return parts.join(' ');
}

/// WebSocket-сигналинг «как у клиента»: auth-кадр, затем кадры звонка.
class _Signaler {
  _Signaler(this.onFrame);

  final void Function(Map<String, dynamic> frame) onFrame;
  WebSocket? _ws;
  final Completer<void> _authed = Completer<void>();
  List<String> iceServers = <String>[];
  String clientId = '';

  Future<void> connect(String url, String token) async {
    final ws = await WebSocket.connect(url);
    _ws = ws;
    ws.add(
      jsonEncode(<String, dynamic>{
        'type': 'auth',
        'proto_version': 1,
        'token': token,
      }),
    );
    ws.listen((dynamic data) {
      final f = jsonDecode(data as String) as Map<String, dynamic>;
      final type = f['type'] as String?;
      if (type == 'ping' || type == 'pong') return;
      if (type == 'auth_ok') {
        clientId = f['client_id'] as String? ?? '';
        iceServers = (f['ice_servers'] as List<dynamic>? ?? const <dynamic>[])
            .map((dynamic e) => '$e')
            .toList();
        _say('[ws] auth_ok client_id=$clientId ice_servers=$iceServers');
        if (!_authed.isCompleted) _authed.complete();
        return;
      }
      if (type == 'auth_err') {
        if (!_authed.isCompleted) {
          _authed.completeError(StateError('auth_err ${f['reason']}'));
        }
        return;
      }
      if (type != null && type.startsWith('call_')) {
        _say('[ws] < $type ${_frameBrief(f)}');
      }
      onFrame(f);
    });
    await _authed.future.timeout(const Duration(seconds: 10));
  }

  bool send(Map<String, dynamic> frame) {
    final ws = _ws;
    if (ws == null || ws.readyState != WebSocket.open) return false;
    final type = frame['type'];
    if (type is String && type.startsWith('call_')) {
      _say('[ws] > $type ${_frameBrief(frame)}');
    }
    ws.add(jsonEncode(frame));
    return true;
  }

  Future<void> close() async {
    try {
      await _ws?.close();
    } catch (_) {}
  }
}

/// Мини-клиент CDP: Runtime.evaluate в странице-харнессе Chrome.
class _Cdp {
  _Cdp(this._ws) {
    _ws.listen((dynamic raw) {
      final m = jsonDecode(raw as String) as Map<String, dynamic>;
      final id = m['id'];
      if (id is int) {
        final c = _pending.remove(id);
        if (c != null && !c.isCompleted) c.complete(m);
      }
    });
  }

  final WebSocket _ws;
  int _id = 0;
  final Map<int, Completer<Map<String, dynamic>>> _pending =
      <int, Completer<Map<String, dynamic>>>{};

  /// Ждёт появления страницы с harness.html в списке целей Chrome.
  static Future<_Cdp> connect(int port) async {
    final client = HttpClient();
    String? wsUrl;
    for (var i = 0; i < 80 && wsUrl == null; i++) {
      try {
        final req = await client.getUrl(
          Uri.parse('http://127.0.0.1:$port/json/list'),
        );
        final resp = await req.close();
        final body = await utf8.decoder.bind(resp).join();
        final list = jsonDecode(body) as List<dynamic>;
        for (final dynamic t in list) {
          final m = t as Map<String, dynamic>;
          final url = '${m['url']}';
          if (m['type'] == 'page' && url.contains('harness.html')) {
            wsUrl = m['webSocketDebuggerUrl'] as String?;
            break;
          }
        }
      } catch (_) {}
      if (wsUrl == null) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    client.close(force: true);
    if (wsUrl == null) {
      throw StateError('CDP: страница harness.html не найдена');
    }
    return _Cdp(await WebSocket.connect(wsUrl));
  }

  /// Вычисляет выражение в странице (результат сериализуется в JSON).
  Future<dynamic> eval(String expr) async {
    final id = ++_id;
    final c = Completer<Map<String, dynamic>>();
    _pending[id] = c;
    _ws.add(
      jsonEncode(<String, dynamic>{
        'id': id,
        'method': 'Runtime.evaluate',
        'params': <String, dynamic>{
          'expression': '(async () => JSON.stringify(await ($expr)))()',
          'awaitPromise': true,
          'returnByValue': true,
        },
      }),
    );
    final resp = await c.future.timeout(const Duration(seconds: 60));
    final res = resp['result'] as Map<String, dynamic>?;
    if (res != null && res['exceptionDetails'] != null) {
      throw StateError('CDP exception: ${jsonEncode(res['exceptionDetails'])}');
    }
    final value = (res?['result'] as Map<String, dynamic>?)?['value'];
    if (value == null) return null;
    return jsonDecode(value as String);
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // Рабочий каталог (логи, профиль Chrome) мог быть ещё не создан.
  Directory(_workDir).createSync(recursive: true);

  testWidgets('живой стенд: видеозвонки Linux ↔ headless Chromium', (
    tester,
  ) async {
    Process? httpProc;
    Process? chromeProc;
    _Cdp? cdp;
    _Signaler? sig;
    CallService? service;
    CallSnapshot snap = CallSnapshot.idle;
    final results = <String>[];
    var failed = 0;

    void check(String name, bool ok, [String detail = '']) {
      if (ok) {
        results.add('PASS  $name');
        _say('[check PASS] $name${detail.isEmpty ? '' : ' — $detail'}');
      } else {
        failed++;
        results.add('FAIL  $name');
        _say('[check FAIL] $name${detail.isEmpty ? '' : ' — $detail'}');
      }
    }

    Future<void> waitFor(
      bool Function() cond,
      String what, {
      Duration timeout = const Duration(seconds: 25),
    }) async {
      final sw = Stopwatch()..start();
      while (!cond()) {
        if (sw.elapsed > timeout) {
          throw StateError('таймаут «$what» (snap=$snap)');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      _say('[wait] ok: $what (${sw.elapsedMilliseconds} мс)');
    }

    Future<Map<String, dynamic>> h(
      String fn, [
      List<Object?> args = const <Object?>[],
    ]) async {
      final expr = 'harness.$fn(${args.map(jsonEncode).join(',')})';
      final dynamic r = await cdp!.eval(expr);
      if (r is Map) return Map<String, dynamic>.from(r);
      return <String, dynamic>{'value': r};
    }

    int bytesOf(Map<String, dynamic> stats, String dir, String kind) {
      final dynamic m = stats[dir];
      if (m is Map) {
        final dynamic k = m[kind];
        if (k is Map) {
          final dynamic b = k['bytes'];
          if (b is num) return b.toInt();
        }
      }
      return 0;
    }

    /// Сценарий: ошибки не валят остальные сценарии, а попадают в отчёт.
    Future<void> scenario(String name, Future<void> Function() body) async {
      _say('=== $name ===');
      try {
        await body();
        _say('[scenario ok] $name');
      } catch (e) {
        failed++;
        results.add('FAIL  сценарий «$name»: $e');
        _say('[scenario FAIL] $name: $e');
        try {
          await service?.endCall();
        } catch (_) {}
        try {
          await h('reset');
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }

    try {
      await webrtc.WebRTC.initialize();

      // 1. Статический сервер для harness.html стенда.
      httpProc = await Process.start('python3', <String>[
        '-m',
        'http.server',
        '$_harnessPort',
        '--bind',
        '127.0.0.1',
        '--directory',
        _harnessDir,
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 700));

      // 2. headless Chrome с fake-устройствами.
      final profile = Directory('$_workDir/chrome-profile-test');
      if (profile.existsSync()) profile.deleteSync(recursive: true);
      chromeProc = await Process.start('google-chrome', <String>[
        '--headless=new',
        '--no-sandbox',
        '--disable-gpu',
        '--use-fake-device-for-media-stream',
        '--use-fake-ui-for-media-stream',
        '--autoplay-policy=no-user-gesture-required',
        '--disable-features=WebRtcHideLocalIpsWithMdns',
        '--remote-debugging-port=$_cdpPort',
        '--user-data-dir=$_workDir/chrome-profile-test',
        'http://127.0.0.1:$_harnessPort/harness.html',
      ]);
      cdp = await _Cdp.connect(_cdpPort);
      for (var i = 0; i < 40; i++) {
        final ready = await cdp.eval('typeof harness !== "undefined"');
        if (ready == true) break;
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      final bob = await h('connect', <Object?>[_wsUrl, _bobToken]);
      _say('[chrome] подключён: $bob');

      // 3. alice: WebSocket к серверу + настоящий CallService/FlutterCallRtc.
      late CallService svc;
      sig = _Signaler((f) {
        switch (f['type']) {
          case 'call_offer':
            svc.handleIncomingOffer(f);
            break;
          case 'call_answer':
            unawaited(svc.handleAnswer(f));
            break;
          case 'call_ice':
            unawaited(svc.handleIce(f));
            break;
          case 'call_end':
            unawaited(svc.handleEnd(f));
            break;
          case 'call_reject':
            unawaited(svc.handleReject(f));
            break;
        }
      });
      await sig.connect(_wsUrl, _aliceToken);
      svc = CallService(
        send: sig.send,
        createRtc: (Map<String, dynamic> cfg) => FlutterCallRtc(cfg),
        iceConfiguration: () => buildIceConfiguration(
          urls: sig!.iceServers,
          clientId: 'alice',
          token: _aliceToken,
          fallbackHost: '127.0.0.1',
          fallbackPort: _turnPort,
        ),
        statsInterval: const Duration(seconds: 2),
        connectionPathDelay: const Duration(seconds: 2),
        onStats: (String line) => _say(line),
      );
      service = svc;
      svc.onChanged = (CallSnapshot s) {
        snap = s;
        _say('[snap] $s');
      };

      // --- Сценарий 1: исходящий видеозвонок, Chrome отвечает с видео ---
      await scenario(
        '1. Исходящий видеозвонок alice → bob (Chrome с видео)',
        () async {
          await h('prepareCallee', <Object?>[
            <String, dynamic>{'video': true},
          ]);
          await svc.startCall('bob', video: true);
          _say('[alice] startCall(video: true) отправлен');
          await waitFor(() => snap.state == CallState.connected, 'connected');
          await waitFor(() => snap.remoteVideoActive, 'remoteVideoActive');
          final local = svc.localRenderer;
          _say(
            '[alice] localRenderer=${local != null} '
            '${local?.videoWidth}x${local?.videoHeight}',
          );
          await waitFor(
            () => (svc.remoteRenderer?.videoWidth ?? 0) > 0,
            'кадры удалённого видео в рендерере (remoteRenderer.videoWidth>0)',
          );
          final remote = svc.remoteRenderer;
          _say(
            '[alice] remoteRenderer=${remote?.videoWidth}x${remote?.videoHeight}',
          );
          check('снимок: videoCall=true', snap.videoCall);
          check('снимок: videoEnabled=true', snap.videoEnabled);
          check('снимок: localVideoActive=true', snap.localVideoActive);
          check('снимок: remoteVideoActive=true', snap.remoteVideoActive);
          check(
            'превью локальной камеры даёт кадры',
            (local?.videoWidth ?? 0) > 0 && (local?.videoHeight ?? 0) > 0,
            '${local?.videoWidth}x${local?.videoHeight}',
          );
          check(
            'рендерер удалённого видео даёт кадры',
            (remote?.videoWidth ?? 0) > 0 && (remote?.videoHeight ?? 0) > 0,
            '${remote?.videoWidth}x${remote?.videoHeight}',
          );

          final snapChrome = await h('snapshot');
          _say('[chrome] snapshot #1 ${jsonEncode(snapChrome)}');
          final offerSeen = snapChrome['offerSeen'];
          final answerSent = snapChrome['answerSent'];
          check(
            'Chrome получил call_offer с video=true и m=video',
            offerSeen is Map &&
                offerSeen['video'] == true &&
                offerSeen['mVideo'] == true,
            '$offerSeen',
          );
          check(
            'Chrome отправил call_answer с video=true и m=video',
            answerSent is Map &&
                answerSent['video'] == true &&
                answerSent['mVideo'] == true,
            '$answerSent',
          );

          // getStats() на стороне Chrome: трафик в обе стороны.
          final s1 = await h('stats');
          await Future<void>.delayed(const Duration(seconds: 3));
          final s2 = await h('stats');
          _say('[chrome][stats] #1 ${jsonEncode(s1)}');
          _say('[chrome][stats] #2 ${jsonEncode(s2)}');
          final inVideo =
              bytesOf(s2, 'inbound', 'video') - bytesOf(s1, 'inbound', 'video');
          final inAudio =
              bytesOf(s2, 'inbound', 'audio') - bytesOf(s1, 'inbound', 'audio');
          final outVideo =
              bytesOf(s2, 'outbound', 'video') -
              bytesOf(s1, 'outbound', 'video');
          final outAudio =
              bytesOf(s2, 'outbound', 'audio') -
              bytesOf(s1, 'outbound', 'audio');
          _say(
            '[chrome][stats] за 3 с: inbound video +$inVideo, inbound audio '
            '+$inAudio, outbound video +$outVideo, outbound audio +$outAudio',
          );
          check(
            'Chrome inbound video bytes растут (Flutter шлёт видео)',
            inVideo > 0,
            '+$inVideo',
          );
          check(
            'Chrome inbound audio bytes растут (Flutter шлёт звук)',
            inAudio > 0,
            '+$inAudio',
          );
          check(
            'Chrome outbound video bytes растут (кадры в Flutter)',
            outVideo > 0,
            '+$outVideo',
          );
          check(
            'Chrome outbound audio bytes растут (звук в Flutter)',
            outAudio > 0,
            '+$outAudio',
          );

          final framesChrome = await h('frames');
          final fr =
              (framesChrome['value'] as List<dynamic>? ?? const <dynamic>[])
                  .cast<Map<String, dynamic>>();
          final videoFr = fr
              .where((Map<String, dynamic> e) => e['kind'] == 'video')
              .toList();
          _say('[chrome][frames] $fr');
          check(
            'рендерер Chrome получает кадры видео от Flutter',
            videoFr.isNotEmpty &&
                ((videoFr.first['frames'] as num? ?? 0) > 0 ||
                    (videoFr.first['width'] as num? ?? 0) > 0),
            videoFr.isEmpty
                ? 'нет видео-трека'
                : 'frames=${videoFr.first['frames']}, '
                      '${videoFr.first['width']}x${videoFr.first['height']}',
          );

          await waitFor(
            () => snap.connectionPath != null,
            'путь медиа определён',
            timeout: const Duration(seconds: 15),
          );
          _say('[alice] путь медиа: ${snap.connectionPath?.label}');
          check(
            'исходящий: путь медиа определён (на localhost ожидается P2P)',
            snap.connectionPath != null,
            '${snap.connectionPath?.label}',
          );

          // Кнопка «Камера»: выкл → inbound video на Chrome перестаёт расти.
          await svc.setVideoEnabled(false);
          await Future<void>.delayed(const Duration(milliseconds: 500));
          check(
            'toggle: videoEnabled=false в снимке, звонок жив',
            !snap.videoEnabled &&
                snap.state == CallState.connected &&
                snap.videoCall,
            '$snap',
          );
          final off1 = await h('stats');
          await Future<void>.delayed(const Duration(seconds: 3));
          final off2 = await h('stats');
          final offVideo =
              bytesOf(off2, 'inbound', 'video') -
              bytesOf(off1, 'inbound', 'video');
          final offAudio =
              bytesOf(off2, 'inbound', 'audio') -
              bytesOf(off1, 'inbound', 'audio');
          _say(
            '[chrome][stats] камера выкл (3 с): inbound video +$offVideo, '
            'inbound audio +$offAudio',
          );
          check(
            'камера выкл: inbound video на Chrome почти не растёт',
            offVideo < (inVideo > 20000 ? inVideo ~/ 5 : 4000),
            '+$offVideo (было +$inVideo)',
          );
          check(
            'камера выкл: звук продолжает идти',
            offAudio > 0,
            '+$offAudio',
          );

          // Камера снова вкл → видео возобновляется.
          await svc.setVideoEnabled(true);
          final on1 = await h('stats');
          await Future<void>.delayed(const Duration(seconds: 3));
          final on2 = await h('stats');
          final onVideo =
              bytesOf(on2, 'inbound', 'video') -
              bytesOf(on1, 'inbound', 'video');
          _say('[chrome][stats] камера вкл (3 с): inbound video +$onVideo');
          check(
            'камера вкл: inbound video снова растёт',
            onVideo > 0,
            '+$onVideo',
          );

          await svc.endCall();
          await waitFor(() => snap.state == CallState.ended, 'ended');
          final snapAfter = await h('snapshot');
          final ev =
              (snapAfter['events'] as List<dynamic>? ?? const <dynamic>[])
                  .cast<Map<String, dynamic>>();
          check(
            'Chrome получил call_end',
            ev.any((Map<String, dynamic> e) => e['type'] == 'call_end'),
            '$ev',
          );
          await h('reset');
        },
      );

      // --- Сценарий 2: входящий видеозвонок (Chrome вызывает alice) ---
      await scenario('2. Входящий видеозвонок bob (Chrome) → alice', () async {
        final r = await h('call', <Object?>[
          <String, dynamic>{'to': 'alice', 'video': true},
        ]);
        _say('[chrome] call(video: true) → $r');
        await waitFor(
          () => snap.state == CallState.ringing,
          'ringing (входящий)',
        );
        check(
          'входящий: videoCall=true (из call_offer.video)',
          snap.videoCall,
          '$snap',
        );
        check(
          'входящий: до «Принять» камера не поднята',
          !snap.localVideoActive && svc.localRenderer == null,
        );
        await svc.acceptCall();
        await waitFor(
          () => snap.state == CallState.connected,
          'connected (accept)',
        );
        await waitFor(() => snap.remoteVideoActive, 'remoteVideoActive');
        await waitFor(
          () => (svc.remoteRenderer?.videoWidth ?? 0) > 0,
          'кадры от Chrome в рендерере',
        );
        await waitFor(
          () => (svc.localRenderer?.videoWidth ?? 0) > 0,
          'кадры своей камеры в превью',
        );
        check(
          'входящий: после accept videoCall/videoEnabled/localVideoActive',
          snap.videoCall && snap.videoEnabled && snap.localVideoActive,
          '$snap',
        );
        final c1 = await h('stats');
        await Future<void>.delayed(const Duration(seconds: 3));
        final c2 = await h('stats');
        _say('[chrome][stats] входящий #1 ${jsonEncode(c1)}');
        _say('[chrome][stats] входящий #2 ${jsonEncode(c2)}');
        final inV =
            bytesOf(c2, 'inbound', 'video') - bytesOf(c1, 'inbound', 'video');
        final inA =
            bytesOf(c2, 'inbound', 'audio') - bytesOf(c1, 'inbound', 'audio');
        final outV =
            bytesOf(c2, 'outbound', 'video') - bytesOf(c1, 'outbound', 'video');
        final outA =
            bytesOf(c2, 'outbound', 'audio') - bytesOf(c1, 'outbound', 'audio');
        _say(
          '[chrome][stats] входящий за 3 с: inbound video +$inV, inbound audio '
          '+$inA, outbound video +$outV, outbound audio +$outA',
        );
        check(
          'входящий: Chrome inbound video растёт (видео от alice)',
          inV > 0,
          '+$inV',
        );
        check('входящий: Chrome inbound audio растёт', inA > 0, '+$inA');
        check(
          'входящий: Chrome outbound video растёт (видео alice)',
          outV > 0,
          '+$outV',
        );
        check('входящий: Chrome outbound audio растёт', outA > 0, '+$outA');
        final snapC = await h('snapshot');
        final ev = (snapC['events'] as List<dynamic>? ?? const <dynamic>[])
            .cast<Map<String, dynamic>>();
        final answerEv = ev.where(
          (Map<String, dynamic> e) => e['type'] == 'call_answer',
        );
        check(
          'входящий: alice ответила call_answer с video=true и m=video',
          answerEv.isNotEmpty &&
              answerEv.first['video'] == true &&
              answerEv.first['mVideo'] == true,
          '${answerEv.isEmpty ? 'нет call_answer' : answerEv.first}',
        );
        await svc.endCall();
        await waitFor(() => snap.state == CallState.ended, 'ended');
        await h('reset');
      });

      // --- Сценарий 3: деградация — Chrome отвечает без видео ---
      await scenario(
        '3. Деградация: call_answer без video → аудио-режим',
        () async {
          await h('prepareCallee', <Object?>[
            <String, dynamic>{'video': false},
          ]);
          await svc.startCall('bob', video: true);
          _say('[alice] startCall(video: true) → Chrome ответит без видео');
          await waitFor(
            () =>
                snap.state == CallState.connected ||
                snap.state == CallState.ended,
            'connected/ended (деградация)',
          );
          check(
            'деградация: звонок соединён',
            snap.state == CallState.connected,
            '$snap',
          );
          check('деградация: videoCall=false', !snap.videoCall);
          check('деградация: videoEnabled=false', !snap.videoEnabled);
          check('деградация: remoteVideoActive=false', !snap.remoteVideoActive);
          final snapC = await h('snapshot');
          final offerSeen = snapC['offerSeen'];
          final answerSent = snapC['answerSent'];
          _say(
            '[chrome] деградация: offerSeen=$offerSeen answerSent=$answerSent',
          );
          check(
            'деградация: Chrome получил call_offer с video=true',
            offerSeen is Map && offerSeen['video'] == true,
            '$offerSeen',
          );
          check(
            'деградация: Chrome ответил call_answer без флага video',
            answerSent is Map && answerSent['video'] == false,
            '$answerSent',
          );
          final d1 = await h('stats');
          await Future<void>.delayed(const Duration(seconds: 3));
          final d2 = await h('stats');
          _say('[chrome][stats] деградация #1 ${jsonEncode(d1)}');
          _say('[chrome][stats] деградация #2 ${jsonEncode(d2)}');
          final inV =
              bytesOf(d2, 'inbound', 'video') - bytesOf(d1, 'inbound', 'video');
          final inA =
              bytesOf(d2, 'inbound', 'audio') - bytesOf(d1, 'inbound', 'audio');
          final outA =
              bytesOf(d2, 'outbound', 'audio') -
              bytesOf(d1, 'outbound', 'audio');
          _say(
            '[chrome][stats] деградация за 3 с: inbound video +$inV, inbound '
            'audio +$inA, outbound audio +$outA',
          );
          check('деградация: звук от alice идёт', inA > 0, '+$inA');
          check('деградация: звук от Chrome идёт', outA > 0, '+$outA');
          check(
            'деградация: видео от alice не идёт (трек выключен)',
            inV < 4000,
            '+$inV',
          );
          await svc.endCall();
          await waitFor(() => snap.state == CallState.ended, 'ended');
          await h('reset');
        },
      );

      // --- Сценарий 4: Relay (Chrome с iceTransportPolicy: relay) ---
      await scenario('4. Relay: Chrome только через TURN', () async {
        final r = await h('call', <Object?>[
          <String, dynamic>{'to': 'alice', 'video': true, 'relay': true},
        ]);
        _say('[chrome] call(relay: true) → $r');
        await waitFor(() => snap.state == CallState.ringing, 'ringing (relay)');
        await svc.acceptCall();
        await waitFor(
          () => snap.state == CallState.connected,
          'connected (relay)',
        );
        await waitFor(
          () => snap.connectionPath != null,
          'путь медиа определён (relay)',
          timeout: const Duration(seconds: 20),
        );
        _say('[alice] путь медиа: ${snap.connectionPath?.label}');
        check(
          'Relay: путь медиа на стороне Flutter — Relay',
          snap.connectionPath?.isRelay ?? false,
          '${snap.connectionPath?.label}',
        );
        final s = await h('stats');
        final pair = s['pair'];
        _say('[chrome][stats] relay pair=$pair');
        check(
          'Relay: выбранная ICE-пара Chrome — relay',
          pair is Map && pair['local'] == 'relay',
          '$pair',
        );
        await waitFor(
          () => snap.remoteVideoActive,
          'remoteVideoActive (relay)',
        );
        await waitFor(
          () => (svc.remoteRenderer?.videoWidth ?? 0) > 0,
          'кадры через Relay',
        );
        check(
          'Relay: видео доходит (рендерер получил кадры)',
          (svc.remoteRenderer?.videoWidth ?? 0) > 0,
          '${svc.remoteRenderer?.videoWidth}x${svc.remoteRenderer?.videoHeight}',
        );
        await svc.endCall();
        await waitFor(() => snap.state == CallState.ended, 'ended');
        await h('reset');
      });

      // --- Сценарий 5: регресс — обычный аудиозвонок ---
      await scenario('5. Регресс: аудиозвонок alice → bob', () async {
        await h('prepareCallee', <Object?>[
          <String, dynamic>{'video': false},
        ]);
        await svc.startCall('bob');
        await waitFor(
          () => snap.state == CallState.connected,
          'connected (аудио)',
        );
        check('аудио: videoCall=false', !snap.videoCall, '$snap');
        check(
          'аудио: видео-рендереров нет',
          svc.localRenderer == null && svc.remoteRenderer == null,
        );
        check(
          'аудио: localVideoActive/remoteVideoActive=false',
          !snap.localVideoActive && !snap.remoteVideoActive,
        );
        final snapC = await h('snapshot');
        final offerSeen = snapC['offerSeen'];
        check(
          'аудио: call_offer без m=video и без флага video',
          offerSeen is Map &&
              offerSeen['mVideo'] == false &&
              offerSeen['video'] == false,
          '$offerSeen',
        );
        final a1 = await h('stats');
        await Future<void>.delayed(const Duration(seconds: 3));
        final a2 = await h('stats');
        _say('[chrome][stats] аудио #1 ${jsonEncode(a1)}');
        _say('[chrome][stats] аудио #2 ${jsonEncode(a2)}');
        final inV =
            bytesOf(a2, 'inbound', 'video') - bytesOf(a1, 'inbound', 'video');
        final inA =
            bytesOf(a2, 'inbound', 'audio') - bytesOf(a1, 'inbound', 'audio');
        final outA =
            bytesOf(a2, 'outbound', 'audio') - bytesOf(a1, 'outbound', 'audio');
        _say(
          '[chrome][stats] аудио за 3 с: inbound video +$inV, inbound audio '
          '+$inA, outbound audio +$outA',
        );
        check('аудио: звук от alice идёт', inA > 0, '+$inA');
        check('аудио: звук от Chrome идёт', outA > 0, '+$outA');
        check('аудио: видеотрафика нет', inV == 0, '+$inV');
        await svc.endCall();
        await waitFor(() => snap.state == CallState.ended, 'ended');
        await h('reset');
      });
    } catch (e) {
      failed++;
      results.add('FAIL  стенд: $e');
      _say('[FAIL] стенд: $e');
    } finally {
      try {
        await service?.dispose();
      } catch (_) {}
      try {
        await sig?.close();
      } catch (_) {}
      try {
        chromeProc?.kill();
      } catch (_) {}
      try {
        httpProc?.kill();
      } catch (_) {}
    }

    _say('=== ИТОГО ===');
    for (final r in results) {
      _say(r);
    }
    _say('провалов: $failed из ${results.length}');
    expect(
      failed,
      0,
      reason: results.where((String r) => r.startsWith('FAIL')).join('; '),
    );
  }, timeout: const Timeout(Duration(minutes: 15)));
}
