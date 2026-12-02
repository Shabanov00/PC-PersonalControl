import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pc_companion/telegram_bot_api.dart';

void main() {
  test('Telegram API sends JSON and returns the successful result', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final api = TelegramBotApi(
      'test-secret-token',
      apiBaseUri: Uri.parse('http://127.0.0.1:${server.port}/'),
    );
    final requestFuture = server.first.then((request) async {
      expect(request.method, 'POST');
      expect(request.uri.path, '/bottest-secret-token/getMe');
      expect(request.headers.contentType?.mimeType, 'application/json');
      expect(
          jsonDecode(await utf8.decoder.bind(request).join()), {'test': true});
      request.response
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'ok': true,
            'result': {'id': 42, 'username': 'test_bot'},
          }),
        );
      await request.response.close();
    });

    try {
      expect(await api.invoke('getMe', {'test': true}), {
        'id': 42,
        'username': 'test_bot',
      });
      await requestFuture;
    } finally {
      api.close();
      await server.close(force: true);
    }
  });

  test('Telegram API errors never expose the bot token', () async {
    const token = 'secret-token';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final api = TelegramBotApi(
      token,
      apiBaseUri: Uri.parse('http://127.0.0.1:${server.port}/'),
    );
    final responseFuture = server.first.then((request) async {
      request.response
        ..statusCode = HttpStatus.unauthorized
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'ok': false,
            'description': 'Invalid token: $token',
          }),
        );
      await request.response.close();
    });

    try {
      await expectLater(
        api.invoke('getMe', const {}),
        throwsA(
          isA<HttpException>().having(
            (error) => error.toString(),
            'message',
            isNot(contains(token)),
          ),
        ),
      );
      await responseFuture;
    } finally {
      api.close();
      await server.close(force: true);
    }
  });
}
