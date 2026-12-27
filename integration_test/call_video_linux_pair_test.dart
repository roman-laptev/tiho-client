// Живой стенд «Linux ↔ Linux»: два настоящих Flutter-клиента (два процесса)
// через tiho-server. Камера на ноутбуке одна и открывается эксклюзивно
// (второй процесс получает EBUSY), поэтому:
//  - VV_ROLE=alice — звонит с видео (камера работает), после аудио-ответа
//    собеседника звонок деградирует до аудио;
//  - VV_ROLE=bob   — принимает входящий видеозвонок, камера занята →
//    деградация до аудио без падения (живая проверка fallback'а).
//
// Запуск (см. tool/livecheck_video/run-linux-pair.sh):
//   VV_ROLE=bob   flutter test integration_test/call_video_linux_pair_test.dart -d linux --no-pub
//   VV_ROLE=alice flutter test integration_test/call_video_linux_pair_test.dart -d linux --no-pub

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:integration_test/integration_test.dart';
import 'package:messenger_client/services/call_service.dart';

const String _wsUrl = 'ws://127.0.0.1:18080/ws';
const int _turnPort = 13478;

final String _role = Platform.environment['VV_ROLE'] ?? 'alice';
final String _token = _role == 'bob' ? 'bob-secret-vv' : 'alice-secret-vv';
final String _peer = _role == 'bob' ? 'alice' : 'bob';

/// Рабочий каталог прогона (логи) — вне репозитория.
final String _workDir = Platform.environment['VV_WORK'] ?? '/tmp/vv';
final String _logPath = '$_workDir/pair_$_role.log';

void _say(String line) {
  final s = '${DateTime.now().toIso8601String()} [$_role] $line';
  // ignore: avoid_print
  print('PAIR $s');
  try {
    File(_logPath).writeAsStringSync('$s\n', mode: FileMode.append);
  } catch (_) {}
}

/// Разбор строки `[call][stats]` CallService: байты in/out.
List<int>? _parseStatsBytes(String line) {
  final m = RegExp(
    r'in\(pkts=\d+ bytes=(\d+).*out\(pkts=\d+ bytes=(\d+)\)',
  ).firstMatch(line);
  if (m == null) return null;
  return <int>[int.parse(m.group(1)!), int.parse(m.group(2)!)];
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // Рабочий каталог (логи) мог быть ещё не создан.
  Directory(_workDir).createSync(recursive: true);

  testWidgets('Linux ↔ Linux ($_role)', (tester) async {
    WebSocket? ws;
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

    /// Наблюдение, зависящее от железа (не влияет на зелёный/красный).
    void note(String name, bool ok, [String detail = '']) {
      results.add(
        'INFO  $name: ${ok ? 'да' : 'нет'}${detail.isEmpty ? '' : ' — $detail'}',
      );
      _say(
        '[info] $name: ${ok ? 'да' : 'нет'}${detail.isEmpty ? '' : ' — $detail'}',
      );
    }

    Future<void> waitFor(
      bool Function() cond,
      String what, {
      Duration timeout = const Duration(seconds: 60),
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

    try {
      await webrtc.WebRTC.initialize();
      ws = await WebSocket.connect(_wsUrl);
      final authed = Completer<List<String>>();
      var iceServers = <String>[];
      late CallService svc;
      ws.listen((dynamic data) {
        final f = jsonDecode(data as String) as Map<String, dynamic>;
        final type = f['type'] as String?;
        if (type == 'ping' || type == 'pong') return;
        if (type == 'auth_ok') {
          iceServers = (f['ice_servers'] as List<dynamic>? ?? const <dynamic>[])
              .map((dynamic e) => '$e')
              .toList();
          if (!authed.isCompleted) authed.complete(iceServers);
          return;
        }
        if (type == 'auth_err') {
          if (!authed.isCompleted) {
            authed.completeError(StateError('auth_err ${f['reason']}'));
          }
          return;
        }
        if (type != null && type.startsWith('call_')) {
          _say('[ws] < $type ${f.keys.join(',')}');
        }
        switch (type) {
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
      ws.add(
        jsonEncode(<String, dynamic>{
          'type': 'auth',
          'proto_version': 1,
          'token': _token,
        }),
      );
      await authed.future.timeout(const Duration(seconds: 10));

      final statsBytes = <List<int>>[];
      svc = CallService(
        send: (Map<String, dynamic> frame) {
          if (ws?.readyState != WebSocket.open) return false;
          final t = frame['type'];
          if (t is String && t.startsWith('call_')) {
            _say('[ws] > $t ${frame.keys.join(',')}');
          }
          ws!.add(jsonEncode(frame));
          return true;
        },
        createRtc: (Map<String, dynamic> cfg) => FlutterCallRtc(cfg),
        iceConfiguration: () => buildIceConfiguration(
          urls: iceServers,
          clientId: _role,
          token: _token,
          // Запасной STUN/TURN, если сервер не прислал ice_servers.
          fallbackHost: Platform.environment['VV_HOST'] ?? '127.0.0.1',
          fallbackPort: _turnPort,
        ),
        statsInterval: const Duration(seconds: 2),
        connectionPathDelay: const Duration(seconds: 2),
        onStats: (String line) {
          _say(line);
          final b = _parseStatsBytes(line);
          if (b != null) statsBytes.add(b);
        },
      );
      service = svc;
      svc.onChanged = (CallSnapshot s) {
        snap = s;
        _say('[snap] $s');
      };
      _say('READY');

      if (_role == 'alice') {
        // Звоним с видео. bob либо ответит с видео (камера делится), либо
        // деградирует до аудио (камера занята) — ветку фиксируем в отчёте.
        await svc.startCall(_peer, video: true);
        _say('startCall(video: true) отправлен');
        await waitFor(
          () =>
              snap.state == CallState.connected ||
              snap.state == CallState.ended,
          'connected/ended',
          timeout: const Duration(seconds: 40),
        );
        check(
          'alice: звонок соединён',
          snap.state == CallState.connected,
          '$snap',
        );
        final local = svc.localRenderer;
        check(
          'alice: камера дала кадры в превью',
          (local?.videoWidth ?? 0) > 0,
          '${local?.videoWidth}x${local?.videoHeight}',
        );
        if (snap.videoCall) {
          _say(
            'ВЕТКА: bob ответил с видео — двусторонний видеозвонок Linux↔Linux',
          );
          check('alice: videoCall=true (bob ответил с видео)', snap.videoCall);
          check('alice: videoEnabled=true', snap.videoEnabled);
          check('alice: localVideoActive=true', snap.localVideoActive);
          await waitFor(
            () => snap.remoteVideoActive,
            'remoteVideoActive (видео от bob)',
            timeout: const Duration(seconds: 15),
          );
          // Кадры от bob: на ноутбуке с одной камерой второй процесс получает
          // трек без кадров (V4L2 эксклюзивен) — это наблюдение, не ошибка.
          final sw = Stopwatch()..start();
          while ((svc.remoteRenderer?.videoWidth ?? 0) == 0 &&
              sw.elapsed < const Duration(seconds: 15)) {
            await Future<void>.delayed(const Duration(milliseconds: 200));
          }
          final fromBob = (svc.remoteRenderer?.videoWidth ?? 0) > 0;
          note(
            'alice: кадры от bob в рендерере',
            fromBob,
            '${svc.remoteRenderer?.videoWidth}x${svc.remoteRenderer?.videoHeight}',
          );
          if (fromBob) {
            check(
              'alice: удалённое видео от bob даёт кадры',
              true,
              '${svc.remoteRenderer?.videoWidth}x${svc.remoteRenderer?.videoHeight}',
            );
          } else {
            check(
              'alice: удалённый видеотрек от bob активен',
              snap.remoteVideoActive,
              'кадров нет (камера второго процесса занята)',
            );
          }
        } else {
          _say('ВЕТКА: bob ответил без видео (камера недоступна) — аудио');
          check(
            'alice: деградация до аудио (videoCall=false)',
            !snap.videoCall,
          );
          check('alice: videoEnabled=false', !snap.videoEnabled);
        }
        await Future<void>.delayed(const Duration(seconds: 7));
        final n = statsBytes.length;
        _say('строк getStats: $n');
        check('alice: getStats приходит', n >= 2, 'строк: $n');
        if (n >= 2) {
          final a = statsBytes[n - 2];
          final b = statsBytes[n - 1];
          check(
            'alice: входящий звук растёт',
            b[0] > a[0],
            '${a[0]} → ${b[0]}',
          );
          check(
            'alice: исходящий звук растёт',
            b[1] > a[1],
            '${a[1]} → ${b[1]}',
          );
        }
        await svc.endCall();
        await waitFor(() => snap.state == CallState.ended, 'ended');
        check('alice: звонок завершён', snap.state == CallState.ended, '$snap');
      } else {
        // bob: принимаем входящий видеозвонок. Камера либо делится с alice
        // (тогда видео в обе стороны), либо занята → аудио без падения.
        await waitFor(
          () => snap.state == CallState.ringing,
          'ringing (входящий видео)',
          timeout: const Duration(seconds: 90),
        );
        check(
          'bob: входящий помечен как видео (call_offer.video)',
          snap.videoCall,
          '$snap',
        );
        await svc.acceptCall();
        await waitFor(
          () =>
              snap.state == CallState.connected ||
              snap.state == CallState.ended,
          'connected (accept)',
          timeout: const Duration(seconds: 30),
        );
        check(
          'bob: звонок соединён без падения',
          snap.state == CallState.connected,
          '$snap',
        );
        await waitFor(
          () => snap.remoteVideoActive,
          'remoteVideoActive (видео от alice)',
          timeout: const Duration(seconds: 15),
        );
        await waitFor(
          () => (svc.remoteRenderer?.videoWidth ?? 0) > 0,
          'кадры от alice в рендерере',
          timeout: const Duration(seconds: 15),
        );
        check(
          'bob: удалённое видео от alice даёт кадры',
          (svc.remoteRenderer?.videoWidth ?? 0) > 0,
          '${svc.remoteRenderer?.videoWidth}x${svc.remoteRenderer?.videoHeight}',
        );
        if (snap.videoCall) {
          _say('ВЕТКА: своя камера доступна — двусторонний видеозвонок');
          check('bob: videoCall=true', snap.videoCall);
          final local = svc.localRenderer;
          note(
            'bob: своя камера даёт кадры в превью',
            (local?.videoWidth ?? 0) > 0,
            '${local?.videoWidth}x${local?.videoHeight}',
          );
        } else {
          _say('ВЕТКА: камера занята — деградация до аудио');
          check('bob: деградация до аудио (videoCall=false)', !snap.videoCall);
          check(
            'bob: локального видео нет',
            !snap.localVideoActive && svc.localRenderer == null,
          );
        }
        await Future<void>.delayed(const Duration(seconds: 6));
        final n = statsBytes.length;
        _say('строк getStats: $n');
        check('bob: getStats приходит', n >= 2, 'строк: $n');
        if (n >= 2) {
          final a = statsBytes[n - 2];
          final b = statsBytes[n - 1];
          check('bob: входящий звук растёт', b[0] > a[0], '${a[0]} → ${b[0]}');
          check('bob: исходящий звук растёт', b[1] > a[1], '${a[1]} → ${b[1]}');
        }
        await waitFor(
          () => snap.state == CallState.ended,
          'ended (alice повесила)',
          timeout: const Duration(seconds: 25),
        );
        check(
          'bob: звонок завершён собеседником',
          snap.state == CallState.ended,
          '$snap',
        );
      }
    } catch (e) {
      failed++;
      results.add('FAIL  $_role: $e');
      _say('[FAIL] $_role: $e');
    } finally {
      try {
        await service?.dispose();
      } catch (_) {}
      try {
        await ws?.close();
      } catch (_) {}
    }

    _say('=== ИТОГО $_role ===');
    for (final r in results) {
      _say(r);
    }
    _say('провалов: $failed из ${results.length}');
    expect(
      failed,
      0,
      reason: results.where((String r) => r.startsWith('FAIL')).join('; '),
    );
  }, timeout: const Timeout(Duration(minutes: 4)));
}
