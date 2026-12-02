import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class HostWeather {
  const HostWeather({
    required this.location,
    required this.description,
    required this.temperatureCelsius,
    required this.apparentTemperatureCelsius,
    required this.humidityPercent,
    required this.windKilometersPerHour,
  });

  final String location;
  final String description;
  final double temperatureCelsius;
  final double apparentTemperatureCelsius;
  final int humidityPercent;
  final double windKilometersPerHour;
}

class TrackInfo {
  const TrackInfo({
    required this.title,
    required this.artist,
    required this.url,
  });

  final String title;
  final String artist;
  final String url;
}

class HostTelemetrySnapshot {
  const HostTelemetrySnapshot({
    required this.weather,
    required this.weatherError,
    required this.battery,
    required this.track,
    required this.trackStatus,
    required this.speedMbps,
  });

  final HostWeather? weather;
  final String? weatherError;
  final String battery;
  final TrackInfo? track;
  final String trackStatus;
  final double? speedMbps;
}

abstract interface class HostTelemetry {
  Future<HostTelemetrySnapshot> read({double? speedMbps});

  Future<double> runSpeedTest();
}

class SystemHostTelemetry implements HostTelemetry {
  static const _speedTestBytes = 1000000;

  @override
  Future<HostTelemetrySnapshot> read({double? speedMbps}) async {
    final weatherResult = await _readWeather();
    final trackResult = await _readTrack();
    return HostTelemetrySnapshot(
      weather: weatherResult.$1,
      weatherError: weatherResult.$2,
      battery: await _readBattery(),
      track: trackResult.$1,
      trackStatus: trackResult.$2,
      speedMbps: speedMbps,
    );
  }

  @override
  Future<double> runSpeedTest() async {
    final client = _newHttpClient();
    final stopwatch = Stopwatch()..start();
    var receivedBytes = 0;
    try {
      final request = await client
          .getUrl(
            Uri.https(
              'speed.cloudflare.com',
              '/__down',
              {'bytes': '$_speedTestBytes'},
            ),
          )
          .timeout(const Duration(seconds: 10));
      final response = await request.close().timeout(
            const Duration(seconds: 15),
          );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException('Сервис теста скорости недоступен.');
      }
      await for (final chunk in response.timeout(const Duration(seconds: 15))) {
        receivedBytes += chunk.length;
        if (receivedBytes > _speedTestBytes * 2) {
          throw const FormatException('Ответ теста скорости слишком большой.');
        }
      }
      stopwatch.stop();
      if (receivedBytes == 0 || stopwatch.elapsedMilliseconds == 0) {
        throw const FormatException('Получены некорректные данные теста.');
      }
      return receivedBytes * 8 / stopwatch.elapsedMilliseconds / 1000;
    } finally {
      client.close(force: true);
    }
  }

  Future<(HostWeather?, String?)> _readWeather() async {
    final client = _newHttpClient();
    try {
      final location = await _getJson(
        client,
        Uri.https('ipapi.co', '/json/'),
      );
      final latitude = _readNumber(location['latitude']);
      final longitude = _readNumber(location['longitude']);
      final city = location['city'];
      if (latitude == null ||
          longitude == null ||
          latitude < -90 ||
          latitude > 90 ||
          longitude < -180 ||
          longitude > 180 ||
          city is! String ||
          city.trim().isEmpty ||
          city.length > 96) {
        throw const FormatException('Не удалось определить город по IP.');
      }

      final forecast = await _getJson(
        client,
        Uri.https('api.open-meteo.com', '/v1/forecast', {
          'latitude': latitude.toString(),
          'longitude': longitude.toString(),
          'current':
              'temperature_2m,relative_humidity_2m,apparent_temperature,weather_code,wind_speed_10m',
          'timezone': 'auto',
        }),
      );
      final current = forecast['current'];
      if (current is! Map<String, dynamic>) {
        throw const FormatException('Сервис погоды не вернул текущие данные.');
      }
      final temperature = _readNumber(current['temperature_2m']);
      final feelsLike = _readNumber(current['apparent_temperature']);
      final humidity = _readNumber(current['relative_humidity_2m']);
      final wind = _readNumber(current['wind_speed_10m']);
      final code = current['weather_code'];
      if (temperature == null ||
          feelsLike == null ||
          humidity == null ||
          wind == null ||
          code is! num) {
        throw const FormatException('Сервис погоды вернул неполные данные.');
      }

      final country = location['country_name'];
      final displayLocation = country is String && country.isNotEmpty
          ? '${city.trim()}, $country'
          : city.trim();
      return (
        HostWeather(
          location: displayLocation,
          description: _weatherDescription(code.toInt()),
          temperatureCelsius: temperature,
          apparentTemperatureCelsius: feelsLike,
          humidityPercent: humidity.round(),
          windKilometersPerHour: wind,
        ),
        null,
      );
    } on Object {
      return (null, 'не удалось получить погоду по IP-адресу');
    } finally {
      client.close(force: true);
    }
  }

  Future<String> _readBattery() async {
    if (Platform.isMacOS) {
      try {
        final result = await Process.run('/usr/bin/pmset', ['-g', 'batt'])
            .timeout(const Duration(seconds: 5));
        if (result.exitCode != 0) {
          return 'Состояние батареи недоступно';
        }
        final output = result.stdout.toString();
        final match = RegExp(r'(\d{1,3})%;').firstMatch(output);
        if (match == null) return 'Питание от сети';
        final state = output.contains('discharging')
            ? 'разряд'
            : output.contains('charging')
                ? 'зарядка'
                : 'заряжена';
        return '${match.group(1)}% · $state';
      } on Object {
        return 'Состояние батареи недоступно';
      }
    }
    if (Platform.isWindows) {
      try {
        const script =
            r'$b=Get-CimInstance -ClassName Win32_Battery; if($b){ "{0}|{1}" -f $b.EstimatedChargeRemaining,$b.BatteryStatus }';
        final result = await Process.run(
          'powershell.exe',
          ['-NoProfile', '-NonInteractive', '-Command', script],
        ).timeout(const Duration(seconds: 8));
        if (result.exitCode != 0) return 'Состояние батареи недоступно';
        final output = result.stdout.toString().trim();
        final match = RegExp(r'^(\d{1,3})\|(\d+)$').firstMatch(output);
        if (match == null) return 'Питание от сети';
        final state = match.group(2) == '2' ? 'зарядка' : 'от батареи';
        return '${match.group(1)}% · $state';
      } on Object {
        return 'Состояние батареи недоступно';
      }
    }
    return 'Состояние батареи не поддерживается';
  }

  Future<(TrackInfo?, String)> _readTrack() async {
    if (!Platform.isMacOS) return (null, 'не поддерживается на этой платформе');
    const script = '''
tell application "System Events"
  set musicRunning to (exists process "Music")
end tell
if musicRunning then
  tell application "Music"
    if player state is playing then
      return (name of current track) & "¶" & (artist of current track) & "¶" & (URL of current track)
    end if
  end tell
end if
return ""
''';
    try {
      final result = await Process.run(
        '/usr/bin/osascript',
        ['-e', script],
      ).timeout(const Duration(seconds: 5));
      if (result.exitCode != 0) {
        return (null, 'не удалось получить данные Music');
      }
      final output = result.stdout.toString().trim();
      if (output.isEmpty) return (null, 'ничего не воспроизводится');
      final parts = output.split('¶');
      if (parts.length != 3 || parts.any((part) => part.trim().isEmpty)) {
        return (null, 'не удалось прочитать текущий трек');
      }
      final uri = Uri.tryParse(parts[2].trim());
      if (uri == null || !{'http', 'https'}.contains(uri.scheme)) {
        return (null, 'у трека нет безопасной веб-ссылки');
      }
      return (
        TrackInfo(
          title: parts[0].trim(),
          artist: parts[1].trim(),
          url: uri.toString(),
        ),
        'воспроизводится',
      );
    } on Object {
      return (null, 'не удалось прочитать текущий трек');
    }
  }

  HttpClient _newHttpClient() {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    return client;
  }

  Future<Map<String, dynamic>> _getJson(
    HttpClient client,
    Uri uri,
  ) async {
    final request = await client.getUrl(uri).timeout(
          const Duration(seconds: 8),
        );
    final response = await request.close().timeout(
          const Duration(seconds: 8),
        );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException('Сервис телеметрии вернул ошибку.');
    }
    final bytes = BytesBuilder();
    await for (final chunk in response) {
      bytes.add(chunk);
      if (bytes.length > 65536) {
        throw const FormatException(
            'Ответ сервиса телеметрии слишком большой.');
      }
    }
    final decoded = jsonDecode(utf8.decode(bytes.takeBytes()));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException(
          'Сервис телеметрии вернул некорректный JSON.');
    }
    return decoded;
  }

  double? _readNumber(Object? value) =>
      value is num && value.isFinite ? value.toDouble() : null;

  String _weatherDescription(int code) => switch (code) {
        0 => 'Ясно',
        1 => 'Преимущественно ясно',
        2 => 'Переменная облачность',
        3 => 'Пасмурно',
        45 || 48 => 'Туман',
        51 || 53 || 55 => 'Морось',
        56 || 57 => 'Ледяная морось',
        61 || 63 || 65 => 'Дождь',
        66 || 67 => 'Ледяной дождь',
        71 || 73 || 75 || 77 => 'Снег',
        80 || 81 || 82 => 'Ливень',
        85 || 86 => 'Снегопад',
        95 || 96 || 99 => 'Гроза',
        _ => 'Погодные условия',
      };
}
