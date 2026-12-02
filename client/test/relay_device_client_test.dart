import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pc_companion/desktop_controls.dart';
import 'package:pc_companion/host_telemetry.dart';
import 'package:pc_companion/relay_device_client.dart';

void main() {
  test('routes percent volume, mute, and media commands to desktop controls',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<WebSocket>();
    final subscription = server.listen((request) async {
      accepted.complete(await WebSocketTransformer.upgrade(request));
    });
    final controls = _FakeControls();
    final systemActions = _FakeSystemActions();
    final client = RelayDeviceClient(
      relayUrl: 'http://127.0.0.1:${server.port}',
      deviceId: 'abcdef0011223344556677881234abcd',
      deviceToken: List.filled(64, 'a').join(),
      deviceName: 'Test Mac',
      platform: 'macOS',
      controls: controls,
      telemetry: _FakeTelemetry(),
      systemActions: systemActions,
      onConnectionChanged: (_, __) {},
    );
    WebSocket? socket;
    final replies = StreamController<Map<String, dynamic>>.broadcast();
    StreamSubscription<dynamic>? replySubscription;

    try {
      await client.start();
      socket = await accepted.future.timeout(const Duration(seconds: 3));
      replySubscription = socket.listen((message) {
        replies.add(jsonDecode(message as String) as Map<String, dynamic>);
      });

      Future<Map<String, dynamic>> send(
        String id,
        String action, [
        Map<String, Object?> payload = const {},
      ]) async {
        final response = replies.stream.first;
        socket!.add(jsonEncode({
          'type': 'command',
          'id': id,
          'action': action,
          ...payload,
        }));
        return response.timeout(const Duration(seconds: 3));
      }

      final volumeResponse =
          await send('volume-set', 'volume_set', {'value': 37});
      expect(volumeResponse['ok'], isTrue);
      expect(volumeResponse['text'], contains('37%'));
      expect(
        RegExp('[●○]').allMatches(volumeResponse['text'] as String),
        hasLength(17),
      );
      expect(
        RegExp('●').allMatches(volumeResponse['text'] as String),
        hasLength(6),
      );
      expect(controls.volumeValue, 37);

      final muteResponse = await send('mute', 'volume_mute');
      expect(muteResponse['ok'], isTrue);
      expect(controls.muted, isTrue);
      expect(muteResponse['text'], contains('без звука'));

      final statusResponse = await send('muted-status', 'status');
      expect(statusResponse['ok'], isTrue);
      expect(
        RegExp('без звука').allMatches(statusResponse['text'] as String),
        hasLength(1),
      );

      for (final (action, count) in [
        ('media_play_pause', 1),
        ('media_previous', 2),
        ('media_next', 3),
      ]) {
        final response = await send('media-$count', action);
        expect(response['ok'], isTrue);
        expect(systemActions.calls, hasLength(count));
      }
      expect(systemActions.calls, [
        'play_pause',
        'previous',
        'next',
      ]);
    } finally {
      await client.stop();
      await replySubscription?.cancel();
      await replies.close();
      await socket?.close();
      await subscription.cancel();
      await server.close(force: true);
    }
  });

  test('locks macOS with the system keyboard shortcut', () async {
    if (!Platform.isMacOS) return;
    final calls = <(String, List<String>)>[];
    final actions = SystemHostSystemActions(
      runProcess: (executable, arguments) async {
        calls.add((executable, arguments));
        return ProcessResult(1, 0, '', '');
      },
    );

    await actions.lock();

    expect(calls, hasLength(1));
    expect(calls.single.$1, '/usr/bin/osascript');
    expect(calls.single.$2.last, contains('keystroke "q"'));
  });

  test('pairing sends the device identity over HTTPS-compatible API', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final received = Completer<Map<String, dynamic>>();
    final subscription = server.listen((request) async {
      received.complete(
        jsonDecode(await utf8.decoder.bind(request).join())
            as Map<String, dynamic>,
      );
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'deviceId': 'abcdef0011223344556677881234abcd',
          'code': 'ABCD234567',
          'deviceToken': List.filled(64, 'a').join(),
          'expiresInSeconds': 600,
        }));
      await request.response.close();
    });

    try {
      final result = await RelayDeviceClient.startPairing(
        relayUrl: 'http://127.0.0.1:${server.port}',
        deviceId: 'abcdef0011223344556677881234abcd',
        deviceName: 'Office Mac',
        platform: 'macOS',
      );
      expect(await received.future, {
        'deviceId': 'abcdef0011223344556677881234abcd',
        'name': 'Office Mac',
        'platform': 'macOS',
      });
      expect(result.code, 'ABCD234567');
      expect(result.deviceToken, List.filled(64, 'a').join());
      expect(result.expiresAt.difference(DateTime.now()).inMinutes,
          inInclusiveRange(9, 10));
    } finally {
      await subscription.cancel();
      await server.close(force: true);
    }
  });

  test('rejects relay URLs that are not HTTPS outside localhost', () async {
    await expectLater(
      RelayDeviceClient.startPairing(
        relayUrl: 'http://relay.example.com',
        deviceId: 'abcdef0011223344556677881234abcd',
        deviceName: 'Office Mac',
        platform: 'macOS',
      ),
      throwsFormatException,
    );
  });
}

class _FakeControls implements DesktopControls {
  int volumeValue = 80;
  bool muted = false;

  @override
  Future<void> adjustBrightness(int segments) async {}

  @override
  Future<void> adjustVolume(int segments) async {}

  @override
  Future<void> adjustVolumePercent(int percent) async {
    volumeValue = (volumeValue + percent).clamp(0, 100);
  }

  @override
  Future<DesktopControlSnapshot> readSnapshot() async => DesktopControlSnapshot(
        volumePercent: volumeValue,
        volumeMuted: muted,
      );

  @override
  Future<void> setVolumePercent(int percent) async {
    volumeValue = percent.clamp(0, 100);
  }

  @override
  Future<void> toggleMute() async {
    muted = !muted;
  }
}

class _FakeTelemetry implements HostTelemetry {
  @override
  Future<HostTelemetrySnapshot> read({double? speedMbps}) async =>
      const HostTelemetrySnapshot(
        weather: null,
        weatherError: null,
        battery: 'неизвестно',
        track: null,
        trackStatus: 'не воспроизводится',
        speedMbps: null,
      );

  @override
  Future<double> runSpeedTest() async => 0;
}

class _FakeSystemActions implements HostSystemActions {
  final List<String> calls = [];

  @override
  Future<void> lock() async {}

  @override
  Future<void> nextTrack() async => calls.add('next');

  @override
  Future<void> previousTrack() async => calls.add('previous');

  @override
  Future<void> sleep() async {}

  @override
  Future<void> toggleMediaPlayback() async => calls.add('play_pause');
}
