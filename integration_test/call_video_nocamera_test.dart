// Живой тест «камера недоступна» на Linux: /dev/video* скрыты через
// user-namespace (см. tool/livecheck_video/run-nocamera.sh:
//   unshare -rm bash -c 'for d in /dev/video*; do mount --bind /dev/null $d; done; ...').
//
// Проверяем:
//  A. Исходящий видеозвонок без камеры: getUserMedia(video:true) падает →
//     звонок не «висит» и приложение не падает (ожидаемо: ended/error);
//     если платформа всё же отдала поток без видеотрека — offer без video.
//  B. Входящий видеозвонок без камеры: accept → деградация до аудио
//     (call_answer без флага video, videoCall=false), без падения.
//
// Собеседник (bob) — второй WebSocket к tiho-server и «пустой» PeerConnection
// с recvonly-трансиверами (реальной камеры/микрофона ему не нужно).
//
// Запуск: tool/livecheck_video/run-nocamera.sh

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:integration_test/integration_test.dart';
import 'package:messenger_client/services/call_service.dart';

const String _wsUrl = 'ws://127.0.0.1:18080/ws';

/// Рабочий каталог прогона (логи) — вне репозитория.
final String _workDir = Platform.environment['VV_WORK'] ?? '/tmp/vv';
final String _logPath = '$_workDir/nocamera.log';

void _say(String line) {
  final s = '${DateTime.now().toIso8601String()} $line';
  // ignore: avoid_print
  print('NOCAM $line');
  try {
    File(_logPath).writeAsStringSync('$s\n', mode: FileMode.append);
  } catch (_) {}
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // Рабочий каталог (логи) мог быть ещё не создан.
  Directory(_workDir).createSync(recursive: true);

  testWidgets('камера недоступна: исходящий и входящий видеозвонок', (
    tester,
  ) async {
    WebSocket? aliceWs;
    WebSocket? bobWs;
    CallService? service;
    webrtc.RTCPeerConnection? bobPc;
    CallSnapshot snap = CallSnapshot.idle;
    final results = <String>[];
    final bobFrames = <Map<String, dynamic>>[];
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
      Duration timeout = const Duration(seconds: 20),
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

      // --- Соединения: alice (наш клиент) и bob (собеседник-заглушка). ---
      final aliceAuthed = Completer<List<String>>();
      var iceServers = <String>[];
      late CallService svc;
      aliceWs = await WebSocket.connect(_wsUrl);
      aliceWs.listen((dynamic data) {
        final f = jsonDecode(data as String) as Map<String, dynamic>;
        final type = f['type'] as String?;
        if (type == 'ping' || type == 'pong') return;
        if (type == 'auth_ok') {
          iceServers = (f['ice_servers'] as List<dynamic>? ?? const <dynamic>[])
              .map((dynamic e) => '$e')
              .toList();
          if (!aliceAuthed.isCompleted) aliceAuthed.complete(iceServers);
          return;
        }
        if (type == 'auth_err') {
          if (!aliceAuthed.isCompleted) {
            aliceAuthed.completeError(StateError('auth_err ${f['reason']}'));
          }
          return;
        }
        if (type != null && type.startsWith('call_')) {
          _say('[alice ws] < $type keys=${f.keys.join(',')}');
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
      aliceWs.add(
        jsonEncode(<String, dynamic>{
          'type': 'auth',
          'proto_version': 1,
          'token': 'alice-secret-vv',
        }),
      );
      await aliceAuthed.future.timeout(const Duration(seconds: 10));

      bobWs = await WebSocket.connect(_wsUrl);
      final bobAuthed = Completer<void>();
      bobWs.listen((dynamic data) {
        final f = jsonDecode(data as String) as Map<String, dynamic>;
        final type = f['type'] as String?;
        if (type == 'ping' || type == 'pong') return;
        if (type == 'auth_ok') {
          if (!bobAuthed.isCompleted) bobAuthed.complete();
          return;
        }
        if (type != null && type.startsWith('call_')) {
          bobFrames.add(f);
          _say('[bob ws] < $type keys=${f.keys.join(',')}');
        }
      });
      bobWs.add(
        jsonEncode(<String, dynamic>{
          'type': 'auth',
          'proto_version': 1,
          'token': 'bob-secret-vv',
        }),
      );
      await bobAuthed.future.timeout(const Duration(seconds: 10));

      svc = CallService(
        send: (Map<String, dynamic> frame) {
          if (aliceWs?.readyState != WebSocket.open) return false;
          final t = frame['type'];
          if (t is String && t.startsWith('call_')) {
            _say('[alice ws] > $t keys=${frame.keys.join(',')}');
          }
          aliceWs!.add(jsonEncode(frame));
          return true;
        },
        createRtc: (Map<String, dynamic> cfg) => FlutterCallRtc(cfg),
        iceConfiguration: () => buildIceConfiguration(
          urls: iceServers,
          clientId: 'alice',
          token: 'alice-secret-vv',
          // Запасной STUN/TURN, если сервер не прислал ice_servers.
          fallbackHost: Platform.environment['VV_HOST'] ?? '127.0.0.1',
          fallbackPort: 13478,
        ),
        statsInterval: const Duration(seconds: 2),
      );
      service = svc;
      svc.onChanged = (CallSnapshot s) {
        snap = s;
        _say('[snap] $s');
      };

      // --- A. Исходящий видеозвонок без камеры. ---
      _say('=== A. startCall(video: true) без камеры ===');
      await svc.startCall('bob', video: true);
      await waitFor(
        () =>
            bobFrames.any(
              (Map<String, dynamic> f) => f['type'] == 'call_offer',
            ) ||
            snap.state == CallState.ended,
        'call_offer у bob (или звонок завершён)',
        timeout: const Duration(seconds: 15),
      );
      _say('итог A: $snap');
      final offerA = bobFrames
          .where((Map<String, dynamic> f) => f['type'] == 'call_offer')
          .toList();
      if (offerA.isEmpty) {
        check(
          'A: без камеры исходящий видеозвонок завершается (не «висит»)',
          snap.state == CallState.ended,
          '$snap',
        );
        check(
          'A: без падения, call_offer не отправлен',
          true,
          'ended:${snap.endReason}',
        );
      } else {
        final sdp = '${offerA.first['sdp']}';
        check(
          'A: без камеры offer без m=video и без флага video',
          offerA.first['video'] != true && !sdp.contains('m=video'),
          'video=${offerA.first['video']} m_video=${sdp.contains('m=video')}',
        );
        check(
          'A: звонок жив в режиме аудио (calling, videoCall=false)',
          snap.state == CallState.calling &&
              !snap.videoCall &&
              !snap.videoEnabled,
          '$snap',
        );
      }
      check(
        'A: локального видео нет',
        !snap.localVideoActive && svc.localRenderer == null,
      );
      if (svc.state == CallState.calling) {
        await svc.endCall();
      }
      await waitFor(() => snap.state == CallState.ended, 'ended (A)');
      await Future<void>.delayed(const Duration(milliseconds: 500));

      // --- B. Входящий видеозвонок без камеры. ---
      _say(
        '=== B. входящий видеозвонок (offer с video) → accept без камеры ===',
      );
      bobPc = await webrtc.createPeerConnection(<String, dynamic>{
        'iceServers': <Map<String, dynamic>>[],
        'sdpSemantics': 'unified-plan',
      });
      await bobPc.addTransceiver(
        kind: webrtc.RTCRtpMediaType.RTCRtpMediaTypeAudio,
        init: webrtc.RTCRtpTransceiverInit(
          direction: webrtc.TransceiverDirection.RecvOnly,
        ),
      );
      await bobPc.addTransceiver(
        kind: webrtc.RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: webrtc.RTCRtpTransceiverInit(
          direction: webrtc.TransceiverDirection.RecvOnly,
        ),
      );
      final offer = await bobPc.createOffer(<String, dynamic>{});
      await bobPc.setLocalDescription(offer);
      final bobCallId = 'c-nocamera-${DateTime.now().millisecondsSinceEpoch}';
      bobWs.add(
        jsonEncode(<String, dynamic>{
          'type': 'call_offer',
          'call_id': bobCallId,
          'to': 'alice',
          'sdp': offer.sdp,
          'video': true,
        }),
      );
      await waitFor(() => snap.state == CallState.ringing, 'ringing');
      check('B: входящий помечен как видео', snap.videoCall, '$snap');
      await svc.acceptCall();
      await waitFor(
        () => bobFrames.any(
          (Map<String, dynamic> f) => f['type'] == 'call_answer',
        ),
        'call_answer у bob',
        timeout: const Duration(seconds: 15),
      );
      final answer = bobFrames.firstWhere(
        (Map<String, dynamic> f) => f['type'] == 'call_answer',
      );
      final answerSdp = '${answer['sdp']}';
      _say(
        'B: call_answer keys=${answer.keys.join(',')} '
        'm_video=${answerSdp.contains('m=video')}',
      );
      check(
        'B: без камеры answer без флага video (деградация до аудио)',
        answer['video'] != true,
        'video=${answer['video']}',
      );
      check(
        'B: звонок не завершился ошибкой',
        svc.state != CallState.ended,
        '${svc.state}',
      );
      check(
        'B: снимок — аудио-режим (videoCall=false, videoEnabled=false)',
        !snap.videoCall && !snap.videoEnabled,
        '$snap',
      );
      check(
        'B: локального видео нет',
        !snap.localVideoActive && svc.localRenderer == null,
      );
      await svc.endCall();
      await waitFor(() => snap.state == CallState.ended, 'ended');
    } catch (e) {
      failed++;
      results.add('FAIL  стенд: $e');
      _say('[FAIL] стенд: $e');
    } finally {
      try {
        await bobPc?.close();
      } catch (_) {}
      try {
        await service?.dispose();
      } catch (_) {}
      try {
        await aliceWs?.close();
      } catch (_) {}
      try {
        await bobWs?.close();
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
  }, timeout: const Timeout(Duration(minutes: 6)));
}
