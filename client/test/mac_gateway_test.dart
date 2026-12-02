import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pc_companion/desktop_controls.dart';
import 'package:pc_companion/host_telemetry.dart';
import 'package:pc_companion/mac_gateway.dart';
import 'package:pc_companion/pairing_api.dart';
import 'package:pc_companion/telegram_bot_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('local gateway pairs a device only after Telegram owner approval',
      () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final fakeApi = _FakeTelegramApi();
    final gateway = MacGatewayService(
      preferences: preferences,
      apiFactory: (_) => fakeApi,
      controls: _FakeDesktopControls(),
      telemetry: _FakeHostTelemetry(),
      port: 0,
    );
    PairingApi? pairingApi;

    try {
      await gateway.start(_fakeTelegramBotToken());
      pairingApi = PairingApi('127.0.0.1:${gateway.listeningPort}');
      const deviceId = 'abcdef0011223344556677881234abcd';
      final request = await pairingApi.startPairing(
        deviceId: deviceId,
        deviceName: 'Test Mac',
        platform: 'macOS',
      );
      expect(await pairingApi.isPaired(deviceId), isFalse);

      fakeApi.enqueue({
        'update_id': 1,
        'message': {
          'from': {'id': 12345},
          'chat': {'id': 12345, 'type': 'private'},
          'text': '/pair ${request.code}',
        },
      });
      await _waitUntil(() => fakeApi.sentMessages.isNotEmpty);

      final markup =
          fakeApi.sentMessages.single['reply_markup'] as Map<String, dynamic>;
      final keyboard = markup['inline_keyboard'] as List<dynamic>;
      final buttons = keyboard.single as List<dynamic>;
      final approve = buttons.first as Map<String, dynamic>;
      fakeApi.enqueue({
        'update_id': 2,
        'callback_query': {
          'id': 'callback-1',
          'from': {'id': 12345},
          'message': {
            'chat': {'id': 12345, 'type': 'private'},
          },
          'data': approve['callback_data'],
        },
      });

      await _waitUntil(() async => await pairingApi!.isPaired(deviceId));
      expect(gateway.ownerId, '12345');
      expect(await pairingApi.isPaired(deviceId), isTrue);
    } finally {
      pairingApi?.close();
      await gateway.dispose();
    }
  });

  test('owner receives a dashboard with stepped controls and can adjust volume',
      () async {
    SharedPreferences.setMockInitialValues({'telegram_owner_id': '12345'});
    final preferences = await SharedPreferences.getInstance();
    final fakeApi = _FakeTelegramApi();
    final controls = _FakeDesktopControls();
    final telemetry = _FakeHostTelemetry();
    final gateway = MacGatewayService(
      preferences: preferences,
      apiFactory: (_) => fakeApi,
      controls: controls,
      telemetry: telemetry,
      hostPlatform: 'macOS',
      port: 0,
    );

    try {
      await gateway.start(_fakeTelegramBotToken());
      await _waitUntil(() => fakeApi.sentMessages.isNotEmpty);
      final dashboard = fakeApi.sentMessages.single;
      final text = dashboard['text'] as String;
      expect(text, contains('17/17'));
      expect(text, contains('100%'));
      expect(text, isNot(contains('Яркость')));
      expect(text, contains('Test city'));
      expect(text, contains('100.0 Мбит/с'));
      expect(text, contains('<a href="https://example.com/track">'));
      final markup = dashboard['reply_markup'] as Map<String, dynamic>;
      final keyboard = markup['inline_keyboard'] as List<dynamic>;
      expect(keyboard.toString(), isNot(contains('Яркость')));

      fakeApi.enqueue({
        'update_id': 3,
        'callback_query': {
          'id': 'volume-up',
          'from': {'id': 12345},
          'message': {
            'message_id': dashboard['message_id'],
            'chat': {'id': 12345, 'type': 'private'},
          },
          'data': 'volume:up',
        },
      });

      await _waitUntil(() => controls.volumeAdjustments.isNotEmpty);
      expect(controls.volumeAdjustments, [1]);
      expect(fakeApi.editedMessages, isNotEmpty);

      fakeApi.enqueue({
        'update_id': 4,
        'callback_query': {
          'id': 'untrusted-volume-up',
          'from': {'id': 67890},
          'message': {
            'message_id': dashboard['message_id'],
            'chat': {'id': 67890, 'type': 'private'},
          },
          'data': 'volume:up',
        },
      });
      await _waitUntil(() => fakeApi.answeredCallbacks
          .any((body) => body['callback_query_id'] == 'untrusted-volume-up'));
      expect(controls.volumeAdjustments, [1]);

      fakeApi.enqueue({
        'update_id': 5,
        'callback_query': {
          'id': 'speed-test',
          'from': {'id': 12345},
          'message': {
            'message_id': dashboard['message_id'],
            'chat': {'id': 12345, 'type': 'private'},
          },
          'data': 'speedtest:run',
        },
      });
      await _waitUntil(() => telemetry.speedTestCount > 0);
      expect(preferences.getDouble('host_speed_test_mbps'), 100);
    } finally {
      await gateway.dispose();
    }
  });

  test('owner can rename a paired device by its unique ID suffix', () async {
    const deviceId = 'abcdef0011223344556677881234abcd';
    SharedPreferences.setMockInitialValues({
      'telegram_owner_id': '12345',
      'registered_devices': jsonEncode([
        {
          'deviceId': deviceId,
          'name': 'Old name',
          'platform': 'macOS',
        },
      ]),
    });
    final preferences = await SharedPreferences.getInstance();
    final fakeApi = _FakeTelegramApi();
    final gateway = MacGatewayService(
      preferences: preferences,
      apiFactory: (_) => fakeApi,
      controls: _FakeDesktopControls(),
      telemetry: _FakeHostTelemetry(),
      hostDeviceId: deviceId,
      port: 0,
    );

    try {
      await gateway.start(_fakeTelegramBotToken());
      await _waitUntil(() => fakeApi.sentMessages.isNotEmpty);
      fakeApi.enqueue({
        'update_id': 4,
        'message': {
          'from': {'id': 12345},
          'chat': {'id': 12345, 'type': 'private'},
          'text': '/rename 1234abcd Office Mac',
        },
      });

      await _waitUntil(() {
        final devices =
            jsonDecode(preferences.getString('registered_devices')!) as List;
        return (devices.single as Map)['name'] == 'Office Mac';
      });
      expect(
        jsonDecode(preferences.getString('registered_devices')!).toString(),
        contains('Office Mac'),
      );
    } finally {
      await gateway.dispose();
    }
  });
}

Future<void> _waitUntil(FutureOr<bool> Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (DateTime.now().isBefore(deadline)) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('Condition was not satisfied before timeout.');
}

String _fakeTelegramBotToken() => '123456:${List.filled(26, 'x').join()}';

class _FakeTelegramApi implements TelegramApi {
  final List<Map<String, Object?>> _updates = [];
  final List<Map<String, Object?>> sentMessages = [];
  final List<Map<String, Object?>> editedMessages = [];
  final List<Map<String, Object?>> answeredCallbacks = [];
  bool _closed = false;

  void enqueue(Map<String, Object?> update) => _updates.add(update);

  @override
  Future<Object?> invoke(String method, Map<String, Object?> body) async {
    switch (method) {
      case 'getMe':
        return {'id': 999, 'username': 'test_bot'};
      case 'getWebhookInfo':
        return {'url': ''};
      case 'getUpdates':
        if (_updates.isEmpty && !_closed) {
          await Future<void>.delayed(const Duration(milliseconds: 15));
        }
        final updates = List<Map<String, Object?>>.from(_updates);
        _updates.clear();
        return updates;
      case 'sendMessage':
        final messageId = sentMessages.length + 1;
        sentMessages.add({...body, 'message_id': messageId});
        return {'message_id': messageId};
      case 'editMessageText':
        editedMessages.add(body);
        return true;
      case 'answerCallbackQuery':
        answeredCallbacks.add(body);
        return true;
      default:
        throw StateError('Unexpected Telegram method: $method');
    }
  }

  @override
  void close() {
    _closed = true;
  }
}

class _FakeDesktopControls implements DesktopControls {
  final List<int> volumeAdjustments = [];
  int brightnessValue = 100;
  int volumeValue = 100;

  @override
  Future<void> adjustBrightness(int segments) async {
    brightnessValue = (brightnessValue + segments).clamp(0, 100).toInt();
  }

  @override
  Future<void> adjustVolume(int segments) async {
    volumeAdjustments.add(segments);
    volumeValue = (volumeValue + segments).clamp(0, 100).toInt();
  }

  @override
  Future<void> adjustVolumePercent(int percent) async {
    volumeValue = (volumeValue + percent).clamp(0, 100).toInt();
  }

  @override
  Future<void> setVolumePercent(int percent) async {
    volumeValue = percent.clamp(0, 100);
  }

  @override
  Future<DesktopControlSnapshot> readSnapshot() async => DesktopControlSnapshot(
        volumePercent: volumeValue,
        volumeMuted: false,
        brightnessPercent: brightnessValue,
      );

  @override
  Future<void> toggleMute() async {}
}

class _FakeHostTelemetry implements HostTelemetry {
  int speedTestCount = 0;

  @override
  Future<HostTelemetrySnapshot> read({double? speedMbps}) async =>
      HostTelemetrySnapshot(
        weather: const HostWeather(
          location: 'Test city',
          description: 'Ясно',
          temperatureCelsius: 20,
          apparentTemperatureCelsius: 19,
          humidityPercent: 40,
          windKilometersPerHour: 5,
        ),
        weatherError: null,
        battery: '100% · зарядка',
        track: const TrackInfo(
          title: 'Test track',
          artist: 'Test artist',
          url: 'https://example.com/track',
        ),
        trackStatus: 'воспроизводится',
        speedMbps: speedMbps ?? 100,
      );

  @override
  Future<double> runSpeedTest() async {
    speedTestCount++;
    return 100;
  }
}
