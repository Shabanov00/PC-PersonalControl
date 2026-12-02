import 'dart:convert';
import 'dart:io';

class PairingRequest {
  const PairingRequest({required this.code, required this.expiresAt});

  final String code;
  final DateTime expiresAt;
}

class PairingApi {
  PairingApi(String gatewayAddress)
      : _baseUri = _parseGatewayAddress(gatewayAddress);

  final Uri _baseUri;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5);

  Future<PairingRequest> startPairing({
    required String deviceId,
    required String deviceName,
    required String platform,
  }) async {
    final response = await _request(
      'POST',
      '/v1/pair/start',
      body: {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform,
      },
    );
    final code = response['code'];
    final expiry = response['expiresAt'];
    if (code is! String || !RegExp(r'^[A-Fa-f0-9]{12}$').hasMatch(code)) {
      throw const FormatException('Шлюз вернул некорректный код привязки.');
    }
    if (expiry is! String) {
      throw const FormatException('Шлюз не вернул срок действия кода.');
    }
    return PairingRequest(
      code: code.toUpperCase(),
      expiresAt: DateTime.parse(expiry).toLocal(),
    );
  }

  Future<bool> isPaired(String deviceId) async {
    final response = await _request(
      'GET',
      '/v1/pair/status?deviceId=${Uri.encodeQueryComponent(deviceId)}',
    );
    return response['state'] == 'paired';
  }

  void close() {
    _client.close(force: true);
  }

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, Object?>? body,
  }) async {
    final request = await _client.openUrl(method, _baseUri.resolve(path));
    request.headers.contentType = ContentType.json;
    if (body != null) {
      final bytes = utf8.encode(jsonEncode(body));
      request.contentLength = bytes.length;
      request.add(bytes);
    }

    final response = await request.close();
    final responseText = await response.transform(utf8.decoder).join();
    final decoded = jsonDecode(responseText);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Шлюз вернул некорректный ответ.');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = decoded['error'];
      throw HttpException(
        message is String ? message : 'Ошибка шлюза (${response.statusCode}).',
        uri: _baseUri,
      );
    }
    return decoded;
  }

  static Uri _parseGatewayAddress(String input) {
    final value = input.trim();
    if (value.isEmpty) {
      throw const FormatException('Укажите адрес Windows-шлюза.');
    }

    final uri = Uri.parse(value.contains('://') ? value : 'http://$value');
    if (uri.scheme != 'http' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const FormatException(
        'Введите локальный адрес Windows-ПК, например 192.168.1.20:47821.',
      );
    }
    return uri.replace(
      port: uri.hasPort ? uri.port : 47821,
      path: '/',
    );
  }
}
