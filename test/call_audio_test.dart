import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/services/call_service.dart';
import 'package:messenger_client/services/system_notifications.dart';

/// Тесты аудио-части звонков (Android, Модуль 5):
/// - канал `tiho/call`: `pinCallAudio` / `releaseCallAudio` /
///   `requestCallPermissions` — обёртки в [SystemNotifications] (no-op вне
///   Android, ошибки канала не пробрасываются);
/// - порядок в [FlutterCallRtc.startLocalMedia]: разрешения → `getUserMedia` →
///   `PeerConnection`. `createPeerConnection` — первый вызов flutter_webrtc и
///   он тянет нативный `initialize()` (PeerConnectionFactory + ADM), поэтому
///   до гранта `RECORD_AUDIO` его звать нельзя; `pinCallAudio` — вокруг шагов,
///   чтобы `AudioSwitchManager` не остался «отпущенным» прошлым звонком.

const MethodChannel _callChannel = MethodChannel('tiho/call');
const MethodChannel _webrtcChannel = MethodChannel('FlutterWebRTC.Method');

/// Мок канала `tiho/call`: каждый вызов пишется в [log] строкой
/// `tiho/call:<метод>`, ответ — из [answer] (по умолчанию `null`).
List<MethodCall> _mockCallChannel(
  List<String> log, {
  Object? Function(MethodCall call)? answer,
}) {
  final calls = <MethodCall>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_callChannel, (call) async {
    calls.add(call);
    log.add('tiho/call:${call.method}');
    return answer?.call(call);
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_callChannel, null));
  return calls;
}

/// Мок канала flutter_webrtc (`FlutterWebRTC.Method` + событийный канал
/// PeerConnection): вызовы пишутся в [log] строкой `webrtc:<метод>`.
void _mockWebrtcChannel(List<String> log) {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_webrtcChannel, (call) async {
    log.add('webrtc:${call.method}');
    switch (call.method) {
      case 'getUserMedia':
        // Поток без треков: addTrack не нужен, проверяем только порядок.
        return <String, dynamic>{'streamId': 's1'};
      case 'createPeerConnection':
        return <String, dynamic>{'peerConnectionId': 'pc1'};
      default:
        return null;
    }
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_webrtcChannel, null));
  // RTCPeerConnectionNative в конструкторе подписывается на событийный канал.
  const pcEvents = MethodChannel('FlutterWebRTC/peerConnectionEventpc1');
  messenger.setMockMethodCallHandler(pcEvents, (call) async => null);
  addTearDown(() => messenger.setMockMethodCallHandler(pcEvents, null));
}

/// Конфигурация RTCPeerConnection для [FlutterCallRtc] в тестах.
Map<String, dynamic> _iceConfig() => buildIceConfiguration(
  urls: const <String>['stun:turn.test:3478'],
  clientId: 'me',
  token: 'secret',
  fallbackHost: 'srv.test',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void usePlatform(TargetPlatform platform) {
    debugDefaultTargetPlatformOverride = platform;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
  }

  group('SystemNotifications: канал tiho/call (аудио звонка)', () {
    test('pinCallAudio: Android → вызов канала с speakerOn', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel(<String>[]);
      await SystemNotifications.pinCallAudio(speakerOn: true);

      expect(calls, hasLength(1));
      expect(calls.single.method, 'pinCallAudio');
      expect(Map<String, dynamic>.from(calls.single.arguments as Map), {
        'speakerOn': true,
      });
    });

    test('pinCallAudio: по умолчанию speakerOn=false', () async {
      usePlatform(TargetPlatform.android);
      final calls = _mockCallChannel(<String>[]);
      await SystemNotifications.pinCallAudio();

      expect(Map<String, dynamic>.from(calls.single.arguments as Map), {
        'speakerOn': false,
      });
    });

    test('pinCallAudio: вне Android — no-op', () async {
      usePlatform(TargetPlatform.linux);
      final calls = _mockCallChannel(<String>[]);
      await SystemNotifications.pinCallAudio(speakerOn: true);

      expect(calls, isEmpty);
    });

    test('pinCallAudio: ошибка канала не пробрасывается', () async {
      usePlatform(TargetPlatform.android);
      _mockCallChannel(
        <String>[],
        answer: (call) => throw PlatformException(code: 'boom'),
      );
      await expectLater(
        SystemNotifications.pinCallAudio(speakerOn: true),
        completes,
      );
    });

    test('releaseCallAudio: Android → вызов, вне Android — no-op', () async {
      usePlatform(TargetPlatform.android);
      var calls = _mockCallChannel(<String>[]);
      await SystemNotifications.releaseCallAudio();
      expect(calls.single.method, 'releaseCallAudio');

      usePlatform(TargetPlatform.linux);
      calls = _mockCallChannel(<String>[]);
      await SystemNotifications.releaseCallAudio();
      expect(calls, isEmpty);
    });

    test(
      'hasExternalAudioRoute: Android → ответ канала (наушники есть)',
      () async {
        usePlatform(TargetPlatform.android);
        final calls = _mockCallChannel(
          <String>[],
          answer: (call) =>
              call.method == 'hasExternalAudioRoute' ? true : null,
        );
        expect(await SystemNotifications.hasExternalAudioRoute(), isTrue);
        expect(calls.single.method, 'hasExternalAudioRoute');
      },
    );

    test('hasExternalAudioRoute: Android → false (наушников нет)', () async {
      usePlatform(TargetPlatform.android);
      _mockCallChannel(
        <String>[],
        answer: (call) => call.method == 'hasExternalAudioRoute' ? false : null,
      );
      expect(await SystemNotifications.hasExternalAudioRoute(), isFalse);
    });

    test('hasExternalAudioRoute: вне Android → false без вызова', () async {
      usePlatform(TargetPlatform.linux);
      final calls = _mockCallChannel(<String>[]);
      // На Linux/десктопе разговорного динамика нет: дефолт — «наушников
      // нет», для видео это громкая связь.
      expect(await SystemNotifications.hasExternalAudioRoute(), isFalse);
      expect(calls, isEmpty);
    });

    test(
      'hasExternalAudioRoute: ошибка канала → false (дефолт видео)',
      () async {
        usePlatform(TargetPlatform.android);
        _mockCallChannel(
          <String>[],
          answer: (call) => throw PlatformException(code: 'boom'),
        );
        expect(await SystemNotifications.hasExternalAudioRoute(), isFalse);
      },
    );

    test('requestCallPermissions: возвращает ответ канала (false)', () async {
      usePlatform(TargetPlatform.android);
      _mockCallChannel(
        <String>[],
        answer: (call) =>
            call.method == 'requestCallPermissions' ? false : null,
      );
      expect(await SystemNotifications.requestCallPermissions(), isFalse);
    });

    test('requestCallPermissions: вне Android → true без вызова', () async {
      usePlatform(TargetPlatform.linux);
      final calls = _mockCallChannel(<String>[]);
      expect(await SystemNotifications.requestCallPermissions(), isTrue);
      expect(calls, isEmpty);
    });

    test(
      'requestCallPermissions: ошибка канала → true (не блокируем)',
      () async {
        usePlatform(TargetPlatform.android);
        _mockCallChannel(
          <String>[],
          answer: (call) => throw PlatformException(code: 'boom'),
        );
        expect(await SystemNotifications.requestCallPermissions(), isTrue);
      },
    );
  });

  group('FlutterCallRtc: разрешения → getUserMedia → PeerConnection', () {
    test(
      'startLocalMedia: getUserMedia до createPeerConnection, pin вокруг',
      () async {
        usePlatform(TargetPlatform.android);
        final log = <String>[];
        _mockCallChannel(
          log,
          answer: (call) =>
              call.method == 'requestCallPermissions' ? true : null,
        );
        _mockWebrtcChannel(log);
        final rtc = FlutterCallRtc(_iceConfig());
        addTearDown(rtc.close);

        await rtc.startLocalMedia();

        int at(String entry) => log.indexOf(entry);
        // Разрешение — первым, pin — до getUserMedia.
        expect(at('tiho/call:requestCallPermissions'), 0);
        expect(
          at('tiho/call:pinCallAudio'),
          greaterThan(at('tiho/call:requestCallPermissions')),
        );
        expect(
          at('tiho/call:pinCallAudio'),
          lessThan(at('webrtc:getUserMedia')),
        );
        // PeerConnection — только после getUserMedia (ADM не поднимается раньше
        // гранта RECORD_AUDIO).
        expect(at('webrtc:getUserMedia'), greaterThanOrEqualTo(0));
        expect(
          at('webrtc:getUserMedia'),
          lessThan(at('webrtc:createPeerConnection')),
        );
        // pin — трижды: до getUserMedia, после него и после PeerConnection.
        final pins = log.where((e) => e == 'tiho/call:pinCallAudio').toList();
        expect(pins, hasLength(3));
        expect(log.last, 'tiho/call:pinCallAudio');
      },
    );

    test('RECORD_AUDIO не выдан → getUserMedia не вызывается', () async {
      usePlatform(TargetPlatform.android);
      final log = <String>[];
      _mockCallChannel(
        log,
        answer: (call) =>
            call.method == 'requestCallPermissions' ? false : null,
      );
      _mockWebrtcChannel(log);
      final rtc = FlutterCallRtc(_iceConfig());
      addTearDown(rtc.close);

      await expectLater(rtc.startLocalMedia(), throwsStateError);
      // Ни одного обращения к WebRTC: ни getUserMedia, ни PeerConnection.
      expect(log.where((e) => e.startsWith('webrtc:')), isEmpty);
      // И pin не нужен: аудио-менеджер не активировали.
      expect(log.where((e) => e == 'tiho/call:pinCallAudio'), isEmpty);
    });

    test('close: отпускает аудио-менеджер звонка (releaseCallAudio)', () async {
      usePlatform(TargetPlatform.android);
      final log = <String>[];
      _mockCallChannel(
        log,
        answer: (call) => call.method == 'requestCallPermissions' ? true : null,
      );
      _mockWebrtcChannel(log);
      final rtc = FlutterCallRtc(_iceConfig());

      await rtc.startLocalMedia();
      log.clear();
      await rtc.close();

      expect(log, contains('tiho/call:releaseCallAudio'));
      // После отпускания аудио снова не «закрепляем».
      expect(log.where((e) => e == 'tiho/call:pinCallAudio'), isEmpty);
    });
  });
}
