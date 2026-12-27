// Временный smoke-тест живого стенда видеозвонков (Linux, реальная камера).
// Запуск: flutter test integration_test/call_video_smoke_test.dart -d linux --no-pub
//
// Проверяет: getUserMedia(audio+video) на Linux, локальное превью (размер
// кадра), SDP offer с m=video и m=audio. Ничего не меняет в приложении.

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('smoke: getUserMedia(audio+video) и offer с m=video', (
    tester,
  ) async {
    try {
      await webrtc.WebRTC.initialize();
      // ignore: avoid_print
      print('SMOKE initialize OK');
    } catch (e) {
      // ignore: avoid_print
      print('SMOKE initialize error: $e');
    }

    try {
      final devices = await webrtc.navigator.mediaDevices.enumerateDevices();
      // ignore: avoid_print
      print(
        'SMOKE devices: ${devices.map((d) => '${d.kind}:${d.label}').toList()}',
      );
    } catch (e) {
      // ignore: avoid_print
      print('SMOKE enumerateDevices error: $e');
    }

    webrtc.MediaStream? stream;
    try {
      stream = await webrtc.navigator.mediaDevices.getUserMedia(
        <String, dynamic>{'audio': true, 'video': true},
      );
    } catch (e) {
      // ignore: avoid_print
      print('SMOKE getUserMedia error: $e');
    }
    if (stream == null) {
      // ignore: avoid_print
      print('SMOKE RESULT: no stream');
      return;
    }

    final audio = stream.getAudioTracks();
    final video = stream.getVideoTracks();
    // ignore: avoid_print
    print('SMOKE tracks audio=${audio.length} video=${video.length}');
    if (video.isNotEmpty) {
      // ignore: avoid_print
      print('SMOKE video settings: ${video.first.getSettings()}');
    }
    if (audio.isNotEmpty) {
      // ignore: avoid_print
      print('SMOKE audio settings: ${audio.first.getSettings()}');
    }

    final renderer = webrtc.RTCVideoRenderer();
    await renderer.initialize();
    renderer.srcObject = stream;
    await Future<void>.delayed(const Duration(seconds: 3));
    // ignore: avoid_print
    print('SMOKE local preview ${renderer.videoWidth}x${renderer.videoHeight}');

    final pc = await webrtc.createPeerConnection(<String, dynamic>{
      'iceServers': <Map<String, dynamic>>[],
      'sdpSemantics': 'unified-plan',
    });
    for (final t in stream.getTracks()) {
      await pc.addTrack(t, stream);
    }
    final offer = await pc.createOffer(<String, dynamic>{});
    final sdp = offer.sdp ?? '';
    // ignore: avoid_print
    print(
      'SMOKE offer: m=video=${sdp.contains('m=video')} '
      'm=audio=${sdp.contains('m=audio')} len=${sdp.length}',
    );

    await pc.close();
    renderer.srcObject = null;
    await renderer.dispose();
    for (final t in stream.getTracks()) {
      await t.stop();
    }
    // ignore: avoid_print
    print('SMOKE RESULT: done');
  }, timeout: const Timeout(Duration(minutes: 4)));
}
