import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/services/call_service.dart';

/// Тесты видео-части звонков (Модуль 2) на уровне [FlutterCallRtc]:
/// - `getUserMedia` с камерой только для видеозвонка, аудио — как раньше;
/// - локальный рендерер (превью) создаётся лениво и освобождается в `close()`;
/// - `setVideoEnabled` переключает только видеотрек (звук не трогаем);
/// - `switchCamera` (Android) меняет направление камеры, ошибка не ломает звонок;
/// - входящий видеотрек собеседника привязывается к удалённому рендереру.

const MethodChannel _callChannel = MethodChannel('tiho/call');
const MethodChannel _webrtcChannel = MethodChannel('FlutterWebRTC.Method');

/// Вызов канала flutter_webrtc: метод и аргументы.
class _WebrtcCall {
  _WebrtcCall(this.method, this.args);

  final String method;
  final Map<dynamic, dynamic> args;
}

/// Окружение теста: журналы каналов и настройки ответов платформы.
class _Env {
  final List<String> log = <String>[];
  final List<_WebrtcCall> webrtc = <_WebrtcCall>[];
  final List<MethodCall> tiho = <MethodCall>[];

  /// Платформа вернула видеотрек в `getUserMedia`.
  bool videoTrack = true;

  /// `getUserMedia` с камерой падает (камера занята/нет устройства).
  bool throwOnVideoCapture = false;

  /// Ответ `mediaStreamTrackSwitchCamera`.
  bool switchCameraOk = true;

  /// Вызовы flutter_webrtc с данным именем метода.
  List<_WebrtcCall> calls(String method) =>
      webrtc.where((c) => c.method == method).toList();

  /// Единственный вызов flutter_webrtc с данным именем метода.
  _WebrtcCall only(String method) {
    final found = calls(method);
    expect(found, hasLength(1), reason: 'ожидался один вызов $method');
    return found.single;
  }
}

/// Мок каналов `tiho/call` и flutter_webrtc (`FlutterWebRTC.Method` +
/// событийные каналы PeerConnection и текстуры рендерера).
_Env _mockEnv({
  bool videoTrack = true,
  bool throwOnVideoCapture = false,
  bool switchCameraOk = true,
}) {
  final env = _Env()
    ..videoTrack = videoTrack
    ..throwOnVideoCapture = throwOnVideoCapture
    ..switchCameraOk = switchCameraOk;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  messenger.setMockMethodCallHandler(_callChannel, (call) async {
    env.tiho.add(call);
    env.log.add('tiho/call:${call.method}');
    return call.method == 'requestCallPermissions' ? true : null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_callChannel, null));

  messenger.setMockMethodCallHandler(_webrtcChannel, (call) async {
    final args = call.arguments is Map
        ? Map<dynamic, dynamic>.from(call.arguments as Map)
        : <dynamic, dynamic>{};
    env.webrtc.add(_WebrtcCall(call.method, args));
    env.log.add('webrtc:${call.method}');
    switch (call.method) {
      case 'getUserMedia':
        final constraints = args['constraints'];
        final wantVideo = constraints is Map && constraints['video'] == true;
        if (wantVideo && env.throwOnVideoCapture) {
          throw PlatformException(code: 'camera', message: 'занята');
        }
        return <String, dynamic>{
          'streamId': 's1',
          'audioTracks': <dynamic>[
            <String, dynamic>{
              'id': 'a1',
              'label': 'audio',
              'kind': 'audio',
              'enabled': true,
            },
          ],
          'videoTracks': <dynamic>[
            if (wantVideo && env.videoTrack)
              <String, dynamic>{
                'id': 'v1',
                'label': 'video',
                'kind': 'video',
                'enabled': true,
              },
          ],
        };
      case 'addTrack':
        // addTrack возвращает RTCRtpSender (senderId + track + rtpParameters).
        return <String, dynamic>{
          'senderId': 'sd1',
          'track': <String, dynamic>{},
          'rtpParameters': <String, dynamic>{
            'transactionId': 't1',
            'encodings': <dynamic>[],
            'headerExtensions': <dynamic>[],
            'codecs': <dynamic>[],
            'rtcp': <String, dynamic>{'cname': 'c', 'reducedSize': false},
            'degradationPreference': 'balanced',
          },
          'ownsTrack': false,
        };
      case 'createPeerConnection':
        return <String, dynamic>{'peerConnectionId': 'pc1'};
      case 'createOffer':
        return <String, dynamic>{'sdp': 'offer-sdp', 'type': 'offer'};
      case 'createAnswer':
        return <String, dynamic>{'sdp': 'answer-sdp', 'type': 'answer'};
      case 'createVideoRenderer':
        return <String, dynamic>{'textureId': 7};
      case 'mediaStreamTrackSwitchCamera':
        return env.switchCameraOk;
      default:
        return null;
    }
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_webrtcChannel, null));

  // RTCPeerConnectionNative и RTCVideoRenderer подписываются на события
  // своих каналов в конструкторе/initialize().
  for (final name in <String>[
    'FlutterWebRTC/peerConnectionEventpc1',
    'FlutterWebRTC/Texture7',
  ]) {
    final channel = MethodChannel(name);
    messenger.setMockMethodCallHandler(channel, (call) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }
  return env;
}

/// Конфигурация RTCPeerConnection для [FlutterCallRtc] в тестах.
Map<String, dynamic> _iceConfig() => buildIceConfiguration(
  urls: const <String>['stun:turn.test:3478'],
  clientId: 'me',
  token: 'secret',
  fallbackHost: 'srv.test',
);

/// Отправка события `onTrack` в PeerConnection (как это делает платформа).
Future<void> _emitTrack({required String kind, String streamId = 'rs1'}) async {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final track = <String, dynamic>{
    'id': 'rt-$kind',
    'label': kind,
    'kind': kind,
    'enabled': true,
  };
  final event = <String, dynamic>{
    'event': 'onTrack',
    'streams': <dynamic>[
      <String, dynamic>{
        'streamId': streamId,
        'ownerTag': 'pc1',
        'audioTracks': <dynamic>[],
        'videoTracks': <dynamic>[],
      },
    ],
    'receiver': <String, dynamic>{
      'receiverId': 'r1',
      'track': track,
      'rtpParameters': <String, dynamic>{
        'transactionId': 't1',
        'encodings': <dynamic>[],
        'headerExtensions': <dynamic>[],
        'codecs': <dynamic>[],
        'rtcp': <String, dynamic>{'cname': 'c', 'reducedSize': false},
        'degradationPreference': 'balanced',
      },
    },
    'track': track,
  };
  await messenger.handlePlatformMessage(
    'FlutterWebRTC/peerConnectionEventpc1',
    const StandardMethodCodec().encodeSuccessEnvelope(event),
    (ByteData? _) {},
  );
}

/// Дать отработать микротаскам (setSrcObject и прочие вызовы без await).
Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void usePlatform(TargetPlatform platform) {
    debugDefaultTargetPlatformOverride = platform;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
  }

  group('FlutterCallRtc: локальное видео', () {
    test('startLocalMedia(video: true): камера и превью', () async {
      usePlatform(TargetPlatform.android);
      final env = _mockEnv();
      final rtc = FlutterCallRtc(_iceConfig());
      addTearDown(rtc.close);

      await rtc.startLocalMedia(video: true);
      await _settle();

      expect(env.only('getUserMedia').args['constraints'], <String, dynamic>{
        'audio': true,
        'video': true,
      });
      expect(rtc.hasLocalVideoTrack, isTrue);
      // Треки добавлены в PeerConnection: звук и видео.
      expect(env.calls('addTrack'), hasLength(2));
      // Превью своего видео — на локальный рендерер.
      expect(rtc.localRenderer, isNotNull);
      expect(rtc.localRenderer!.srcObject, isNotNull);
      expect(env.only('createVideoRenderer'), isNotNull);
      expect(env.calls('videoRendererSetSrcObject'), hasLength(1));
      // Удалённого видео ещё нет.
      expect(rtc.remoteRenderer, isNull);
    });

    test('startLocalMedia() без видео: камера не запрашивается', () async {
      usePlatform(TargetPlatform.android);
      final env = _mockEnv();
      final rtc = FlutterCallRtc(_iceConfig());
      addTearDown(rtc.close);

      await rtc.startLocalMedia();
      await _settle();

      expect(env.only('getUserMedia').args['constraints'], <String, dynamic>{
        'audio': true,
        'video': false,
      });
      expect(rtc.hasLocalVideoTrack, isFalse);
      expect(rtc.localRenderer, isNull);
      expect(env.calls('createVideoRenderer'), isEmpty);
      expect(env.calls('addTrack'), hasLength(1));
    });

    test('startLocalMedia(video: true): камера не дала трек', () async {
      usePlatform(TargetPlatform.android);
      final env = _mockEnv(videoTrack: false);
      final rtc = FlutterCallRtc(_iceConfig());
      addTearDown(rtc.close);

      await rtc.startLocalMedia(video: true);
      await _settle();

      expect(rtc.hasLocalVideoTrack, isFalse);
      expect(rtc.localRenderer, isNull);
      expect(env.calls('createVideoRenderer'), isEmpty);
      expect(env.calls('addTrack'), hasLength(1));
    });

    test('startLocalMedia(video: true): ошибка захвата камеры', () async {
      usePlatform(TargetPlatform.android);
      final env = _mockEnv(throwOnVideoCapture: true);
      final rtc = FlutterCallRtc(_iceConfig());
      addTearDown(rtc.close);

      await expectLater(rtc.startLocalMedia(video: true), throwsA(anything));
      await _settle();

      expect(rtc.hasLocalVideoTrack, isFalse);
      expect(rtc.localRenderer, isNull);
      // PeerConnection не создаём, если поток не получили.
      expect(env.calls('createPeerConnection'), isEmpty);
    });
  });

  group('FlutterCallRtc: камера (setVideoEnabled/switchCamera)', () {
    test('setVideoEnabled(false/true): только видеотрек', () async {
      usePlatform(TargetPlatform.android);
      final env = _mockEnv();
      final rtc = FlutterCallRtc(_iceConfig());
      addTearDown(rtc.close);
      await rtc.startLocalMedia(video: true);

      await rtc.setVideoEnabled(false);
      await rtc.setVideoEnabled(true);

      final toggles = env.calls('mediaStreamTrackSetEnable');
      expect(toggles, hasLength(2));
      expect(toggles[0].args['trackId'], 'v1');
      expect(toggles[0].args['enabled'], isFalse);
      expect(toggles[1].args['trackId'], 'v1');
      expect(toggles[1].args['enabled'], isTrue);
      // Микрофон (a1) не выключали — звонок продолжается голосом.
      expect(toggles.where((c) => c.args['trackId'] == 'a1'), isEmpty);
    });

    test('switchCamera (Android): направление камеры меняется', () async {
      usePlatform(TargetPlatform.android);
      final env = _mockEnv();
      final rtc = FlutterCallRtc(_iceConfig());
      addTearDown(rtc.close);
      await rtc.startLocalMedia(video: true);

      expect(rtc.cameraFacing, kCameraUser);
      expect(await rtc.switchCamera(), kCameraEnvironment);
      expect(env.only('mediaStreamTrackSwitchCamera').args['trackId'], 'v1');
      expect(await rtc.switchCamera(), kCameraUser);
    });

    test(
      'switchCamera: платформа вернула false — направление прежнее',
      () async {
        usePlatform(TargetPlatform.android);
        final env = _mockEnv(switchCameraOk: false);
        final rtc = FlutterCallRtc(_iceConfig());
        addTearDown(rtc.close);
        await rtc.startLocalMedia(video: true);

        expect(await rtc.switchCamera(), kCameraUser);
        expect(env.calls('mediaStreamTrackSwitchCamera'), hasLength(1));
        expect(rtc.cameraFacing, kCameraUser);
      },
    );

    test('switchCamera вне Android — no-op, канал не зовём', () async {
      usePlatform(TargetPlatform.linux);
      final env = _mockEnv();
      final rtc = FlutterCallRtc(_iceConfig());
      addTearDown(rtc.close);
      await rtc.startLocalMedia(video: true);

      expect(await rtc.switchCamera(), kCameraUser);
      expect(env.calls('mediaStreamTrackSwitchCamera'), isEmpty);
    });

    test('switchCamera без видеотрека — no-op', () async {
      usePlatform(TargetPlatform.android);
      final env = _mockEnv();
      final rtc = FlutterCallRtc(_iceConfig());
      addTearDown(rtc.close);
      await rtc.startLocalMedia();

      expect(await rtc.switchCamera(), kCameraUser);
      expect(env.calls('mediaStreamTrackSwitchCamera'), isEmpty);
    });
  });

  group('FlutterCallRtc: удалённое видео и close', () {
    test('onTrack с видео: рендерер и колбэк onRemoteVideo', () async {
      usePlatform(TargetPlatform.android);
      final env = _mockEnv();
      final rtc = FlutterCallRtc(_iceConfig());
      addTearDown(rtc.close);
      await rtc.startLocalMedia();
      var remoteVideo = 0;
      var remoteStream = 0;
      rtc.onRemoteVideo = () => remoteVideo++;
      rtc.onRemoteStream = (_) => remoteStream++;

      await _emitTrack(kind: 'video');
      await _settle();

      expect(remoteVideo, 1);
      // Аудиоколбэк не дёргаем: это видео, а не голос.
      expect(remoteStream, 0);
      expect(rtc.remoteRenderer, isNotNull);
      expect(rtc.remoteRenderer!.srcObject, isNotNull);
      expect(env.only('videoRendererSetSrcObject').args['streamId'], 'rs1');
    });

    test('onTrack со звуком: аудио-путь не изменился', () async {
      usePlatform(TargetPlatform.android);
      final env = _mockEnv();
      final rtc = FlutterCallRtc(_iceConfig());
      addTearDown(rtc.close);
      await rtc.startLocalMedia();
      var remoteVideo = 0;
      var remoteStream = 0;
      rtc.onRemoteVideo = () => remoteVideo++;
      rtc.onRemoteStream = (_) => remoteStream++;

      await _emitTrack(kind: 'audio');
      await _settle();

      expect(remoteStream, 1);
      expect(remoteVideo, 0);
      expect(rtc.remoteRenderer, isNull);
      expect(env.calls('createVideoRenderer'), isEmpty);
    });

    test('close(): рендереры освобождены, аудио отпущено', () async {
      usePlatform(TargetPlatform.android);
      final env = _mockEnv();
      final rtc = FlutterCallRtc(_iceConfig());
      await rtc.startLocalMedia(video: true);
      await _emitTrack(kind: 'video');
      await _settle();
      expect(rtc.localRenderer, isNotNull);
      expect(rtc.remoteRenderer, isNotNull);

      await rtc.close();

      expect(rtc.localRenderer, isNull);
      expect(rtc.remoteRenderer, isNull);
      expect(env.calls('videoRendererDispose'), hasLength(2));
      expect(env.log, contains('tiho/call:releaseCallAudio'));
      expect(rtc.hasLocalVideoTrack, isFalse);
      expect(rtc.cameraFacing, kCameraUser);
    });
  });
}
