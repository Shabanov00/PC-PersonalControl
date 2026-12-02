import 'dart:convert';
import 'dart:io';

abstract interface class TelegramApi {
  Future<Object?> invoke(String method, Map<String, Object?> body);

  void close();
}

class TelegramBotApi implements TelegramApi {
  TelegramBotApi(
    String token, {
    HttpClient? client,
    Uri? apiBaseUri,
  })  : _token = token,
        _apiBaseUri = apiBaseUri ?? Uri.https('api.telegram.org', '/'),
        _client = client ?? HttpClient() {
    _client.connectionTimeout = const Duration(seconds: 10);
  }

  final String _token;
  final Uri _apiBaseUri;
  final HttpClient _client;

  @override
  Future<Object?> invoke(String method, Map<String, Object?> body) async {
    try {
      final request = await _client.postUrl(
        _apiBaseUri.replace(path: '/bot$_token/$method'),
      );
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
      final response = await request.close().timeout(
            const Duration(seconds: 35),
          );
      final text = await response.transform(utf8.decoder).join();
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Telegram вернул некорректный ответ.');
      }
      if (response.statusCode < 200 ||
          response.statusCode >= 300 ||
          decoded['ok'] != true) {
        final description = decoded['description'];
        throw HttpException(
          description is String
              ? description
              : 'Ошибка Telegram (${response.statusCode}).',
        );
      }
      return decoded['result'];
    } on Object catch (error) {
      final sanitized = error.toString().replaceAll(_token, '[скрыт]');
      final message = sanitized.startsWith('Exception: ')
          ? sanitized.substring('Exception: '.length)
          : sanitized;
      throw HttpException(message);
    }
  }

  @override
  void close() {
    _client.close(force: true);
  }
}
