import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'desktop_controls.dart';
import 'host_telemetry.dart';

class RelayPairingRequest {
  const RelayPairingRequest({
    required this.code,
    required this.deviceToken,
    required this.expiresAt,
  });

  final String code;
  final String deviceToken;
  final DateTime expiresAt;
}

class RelayDeviceClient {
  RelayDeviceClient({
    required this.relayUrl,
    required this.deviceId,
    required this.deviceToken,
    required this.deviceName,
    required this.platform,
    DesktopControls? controls,
    HostTelemetry? telemetry,
    HostSystemActions? systemActions,
    required this.onConnectionChanged,
  })  : _controls = controls ?? SystemDesktopControls(),
        _telemetry = telemetry ?? SystemHostTelemetry(),
        _systemActions = systemActions ?? SystemHostSystemActions();

  static const _allowedActions = {
    'status',
    'sleep',
    'lock',
    'wake',
    'timer',
    'cancel',
    'volume_up',
    'volume_down',
    'volume_set',
    'volume_status',
    'volume_mute',
    'media_play_pause',
    'media_previous',
    'media_next',
    'speed_test',
  };
  final String relayUrl;
  final String deviceId;
  final String deviceToken;
  final String deviceName;
  final String platform;
  final DesktopControls _controls;
  final HostTelemetry _telemetry;
  final HostSystemActions _systemActions;
  final void Function(bool connected, String? error) onConnectionChanged;
  WebSocket? _socket;
  Future<void>? _connectionLoop;
  bool _stopping = false;

  static Future<RelayPairingRequest> startPairing({
    required String relayUrl,
    required String deviceId,
    required String deviceName,
    required String platform,
  }) async {
    if (!RegExp(r'^[A-Fa-f0-9]{32}$').hasMatch(deviceId)) {
      throw const FormatException('Некорректный ID устройства.');
    }
    final baseUri = _parseRelayUri(relayUrl);
    final client = HttpClient();
    try {
      final request = await client.postUrl(baseUri.resolve('/v1/pair/start'));
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(jsonEncode({
        'deviceId': deviceId.toLowerCase(),
        'name': deviceName,
        'platform': platform,
      })));
      final response = await request.close();
      final responseText = await utf8.decoder.bind(response).join();
      final decoded = jsonDecode(responseText);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Relay вернул некорректный ответ.');
      }
      if (response.statusCode != HttpStatus.ok) {
        final message = decoded['error'];
        throw HttpException(
          message is String ? message : 'Не удалось создать код привязки.',
          uri: baseUri,
        );
      }
      final code = decoded['code'];
      final token = decoded['deviceToken'];
      final ttl = decoded['expiresInSeconds'];
      if (code is! String ||
          !RegExp(r'^[A-Z0-9]{10}$').hasMatch(code) ||
          token is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(token) ||
          ttl is! num ||
          ttl <= 0 ||
          ttl > 600) {
        throw const FormatException(
            'Relay вернул некорректные данные привязки.');
      }
      return RelayPairingRequest(
        code: code,
        deviceToken: token,
        expiresAt: DateTime.now().add(Duration(seconds: ttl.toInt())),
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> start() async {
    if (_connectionLoop != null) return;
    _stopping = false;
    _connectionLoop = _connectLoop();
  }

  Future<void> stop() async {
    _stopping = true;
    await _socket?.close();
    await _connectionLoop;
    _connectionLoop = null;
    _socket = null;
  }

  Future<void> _connectLoop() async {
    final uri = _parseRelayUri(relayUrl).replace(
      scheme: _parseRelayUri(relayUrl).scheme == 'https' ? 'wss' : 'ws',
      path: '/v1/device/connect',
      queryParameters: {'deviceId': deviceId.toLowerCase()},
    );
    while (!_stopping) {
      WebSocket? socket;
      try {
        socket = await WebSocket.connect(
          uri.toString(),
          headers: {'Authorization': 'Bearer $deviceToken'},
        ).timeout(const Duration(seconds: 15));
        _socket = socket;
        onConnectionChanged(true, null);
        await for (final message in socket) {
          await _handleMessage(socket, message);
        }
      } on Object catch (error) {
        if (!_stopping) onConnectionChanged(false, _readableError(error));
      } finally {
        if (identical(_socket, socket)) _socket = null;
        await socket?.close();
        if (!_stopping) onConnectionChanged(false, null);
      }
      if (!_stopping) await Future<void>.delayed(const Duration(seconds: 5));
    }
  }

  Future<void> _handleMessage(WebSocket socket, Object? message) async {
    if (message is! String || message.length > 32000) {
      await socket.close(WebSocketStatus.policyViolation, 'Invalid command');
      return;
    }
    final decoded = jsonDecode(message);
    if (decoded is! Map<String, dynamic> ||
        decoded['type'] != 'command' ||
        decoded['id'] is! String ||
        decoded['action'] is! String ||
        !_allowedActions.contains(decoded['action'])) {
      await socket.close(
          WebSocketStatus.policyViolation, 'Unsupported command');
      return;
    }
    final commandId = decoded['id'] as String;
    final action = decoded['action'] as String;
    try {
      final text = await _executeAction(action, decoded);
      socket.add(jsonEncode({
        'type': 'response',
        'id': commandId,
        'ok': true,
        'text': text,
      }));
    } on Object catch (error) {
      socket.add(jsonEncode({
        'type': 'response',
        'id': commandId,
        'ok': false,
        'text': '⚠️ ${_readableError(error)}',
      }));
    }
  }

  Future<String> _executeAction(
    String action,
    Map<String, dynamic> command,
  ) async {
    switch (action) {
      case 'volume_up':
        await _controls.adjustVolumePercent(2);
        return _volumeStatus();
      case 'volume_down':
        await _controls.adjustVolumePercent(-2);
        return _volumeStatus();
      case 'volume_set':
        final value = command['value'];
        if (value is! int || value < 0 || value > 100) {
          throw const FormatException('Громкость должна быть от 0 до 100%.');
        }
        await _controls.setVolumePercent(value);
        return _volumeStatus();
      case 'volume_status':
        return _volumeStatus();
      case 'volume_mute':
        await _controls.toggleMute();
        return _volumeStatus();
      case 'media_play_pause':
        await _systemActions.toggleMediaPlayback();
        return '⏯ Команда плей/пауза отправлена.';
      case 'media_previous':
        await _systemActions.previousTrack();
        return '⏮ Переключено на предыдущий трек.';
      case 'media_next':
        await _systemActions.nextTrack();
        return '⏭ Переключено на следующий трек.';
      case 'status':
        return _status();
      case 'speed_test':
        final speed = await _telemetry.runSpeedTest();
        return '📶 Скорость интернета: ${speed.toStringAsFixed(1)} Мбит/с';
      case 'sleep':
        await _systemActions.sleep();
        return '💤 Компьютер переходит в спящий режим.';
      case 'lock':
        await _systemActions.lock();
        return '🔒 Компьютер заблокирован.';
      case 'wake':
        throw UnsupportedError(
          'Для пробуждения спящего устройства нужен Wake-on-LAN шлюз в той же сети.',
        );
      case 'timer':
      case 'cancel':
        throw UnsupportedError(
            'Действие пока недоступно для этого устройства.');
      default:
        throw UnsupportedError('Неизвестная команда.');
    }
  }

  Future<String> _status() async {
    final snapshot = await _controls.readSnapshot();
    final telemetry = await _telemetry.read();
    final lines = <String>[
      '🖥 $deviceName · $platform',
      '🕒 ${_formatDateTime(DateTime.now())}',
      _formatVolume(snapshot),
      if (snapshot.volumeMuted == true) '🔇 Звук выключен',
      if (telemetry.weather != null)
        _formatWeather(telemetry.weather!)
      else if (telemetry.weatherError != null)
        '🌦 Погода: ${telemetry.weatherError}',
      '🔋 Батарея: ${telemetry.battery}',
      if (telemetry.track != null)
        '🎵 ${telemetry.track!.title} — ${telemetry.track!.artist}\n'
            '${telemetry.track!.url}'
      else
        '🎵 ${telemetry.trackStatus}',
      if (telemetry.speedMbps != null)
        '📶 Интернет: ${telemetry.speedMbps!.toStringAsFixed(1)} Мбит/с',
    ];
    return lines.join('\n');
  }

  Future<String> _volumeStatus() async =>
      _formatVolume(await _controls.readSnapshot());

  String _formatVolume(DesktopControlSnapshot snapshot) {
    final percent = snapshot.volumePercent;
    if (percent == null) {
      return '🔊 Громкость недоступна'
          '${snapshot.volumeError == null ? '' : ': ${snapshot.volumeError}'}';
    }
    final blocks = ((percent / 10).round()).clamp(0, 10);
    final bar = List<String>.generate(
      10,
      (index) => index < blocks ? '🔵' : '⚪',
    ).join();
    final mute = snapshot.volumeMuted == true ? ' · 🔇 без звука' : '';
    return '🔊 Громкость: $bar $percent%$mute';
  }

  String _formatWeather(HostWeather weather) {
    return '🌦 ${weather.location}: ${weather.description}, '
        '${weather.temperatureCelsius.round()}°C, '
        'ощущается ${weather.apparentTemperatureCelsius.round()}°C, '
        'влажность ${weather.humidityPercent}%, '
        'ветер ${weather.windKilometersPerHour.round()} км/ч';
  }

  String _formatDateTime(DateTime value) {
    String twoDigits(int number) => number.toString().padLeft(2, '0');
    return '${twoDigits(value.day)}.${twoDigits(value.month)}.${value.year} '
        '${twoDigits(value.hour)}:${twoDigits(value.minute)}';
  }

  static Uri _parseRelayUri(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        !{'http', 'https'}.contains(uri.scheme) ||
        (uri.scheme != 'https' &&
            !{'localhost', '127.0.0.1'}.contains(uri.host))) {
      throw const FormatException(
        'Укажите HTTPS-адрес Cloudflare Worker.',
      );
    }
    return uri.replace(path: '', query: '');
  }

  String _readableError(Object error) {
    final text = error.toString();
    for (final prefix in ['Exception: ', 'HttpException: ']) {
      if (text.startsWith(prefix)) return text.substring(prefix.length);
    }
    return text;
  }
}

abstract interface class HostSystemActions {
  Future<void> sleep();

  Future<void> lock();

  Future<void> toggleMediaPlayback();

  Future<void> previousTrack();

  Future<void> nextTrack();
}

class SystemHostSystemActions implements HostSystemActions {
  SystemHostSystemActions({DesktopProcessRunner? runProcess})
      : _runProcess = runProcess ?? Process.run;

  final DesktopProcessRunner _runProcess;

  @override
  Future<void> sleep() async {
    if (Platform.isMacOS) {
      await _run('/usr/bin/pmset', ['sleepnow']);
    } else if (Platform.isWindows) {
      await _run('rundll32.exe', ['powrprof.dll,SetSuspendState', '0,1,0']);
    } else {
      throw UnsupportedError('Спящий режим не поддерживается.');
    }
  }

  @override
  Future<void> lock() async {
    if (Platform.isMacOS) {
      await _run(
        '/usr/bin/osascript',
        [
          '-e',
          'tell application "System Events" to keystroke "q" using {control down, command down}',
        ],
      );
    } else if (Platform.isWindows) {
      await _run('rundll32.exe', ['user32.dll,LockWorkStation']);
    } else {
      throw UnsupportedError('Блокировка не поддерживается.');
    }
  }

  @override
  Future<void> toggleMediaPlayback() => _runMediaAction('playpause');

  @override
  Future<void> previousTrack() => _runMediaAction('previous track');

  @override
  Future<void> nextTrack() => _runMediaAction('next track');

  Future<void> _runMediaAction(String action) async {
    if (Platform.isMacOS) {
      final script = '''
tell application "System Events"
  set musicRunning to (exists process "Music")
  set spotifyRunning to (exists process "Spotify")
end tell
set musicPlaying to false
set spotifyPlaying to false
if musicRunning then
  tell application "Music" to set musicPlaying to (player state is playing)
end if
if spotifyRunning then
  tell application "Spotify" to set spotifyPlaying to (player state is playing)
end if
if musicPlaying then
  tell application "Music" to $action
else if spotifyPlaying then
  tell application "Spotify" to $action
else if musicRunning then
  tell application "Music" to $action
else if spotifyRunning then
  tell application "Spotify" to $action
else
  error "Откройте Music или Spotify перед управлением плеером."
end if
''';
      await _run('/usr/bin/osascript', ['-e', script]);
      return;
    }
    if (Platform.isWindows) {
      final virtualKey = switch (action) {
        'playpause' => '0xB3',
        'previous track' => '0xB1',
        'next track' => '0xB0',
        _ => throw UnsupportedError('Неизвестная команда плеера.'),
      };
      const script = r'''
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class MediaKeySender {
  [DllImport("user32.dll")]
  private static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extraInfo);
  public static void Press(byte key) {
    keybd_event(key, 0, 0, UIntPtr.Zero);
    keybd_event(key, 0, 2, UIntPtr.Zero);
  }
}
"@
[MediaKeySender]::Press(__VIRTUAL_KEY__)
''';
      await _run('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        script.replaceFirst('__VIRTUAL_KEY__', virtualKey),
      ]);
      return;
    }
    throw UnsupportedError('Управление плеером не поддерживается.');
  }

  Future<void> _run(String executable, List<String> arguments) async {
    final result = await _runProcess(executable, arguments);
    if (result.exitCode != 0) {
      final details = result.stderr.toString().trim();
      throw ProcessException(
        executable,
        arguments,
        details.isEmpty
            ? 'Системное действие завершилось с кодом ${result.exitCode}.'
            : details,
      );
    }
  }
}

typedef DesktopProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);
