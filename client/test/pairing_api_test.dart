import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pc_companion/pairing_api.dart';

void main() {
  test('pair start sends device details and parses a short-lived code',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final api = PairingApi('127.0.0.1:${server.port}');
    final responseFuture = server.first.then((request) async {
      expect(request.method, 'POST');
      expect(request.uri.path, '/v1/pair/start');
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      expect(body, {
        'deviceId': 'a' * 32,
        'deviceName': 'MacBook',
        'platform': 'macOS',
      });
      request.response
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'code': 'a1b2c3d4e5f6',
            'expiresAt': '2026-12-02T18:00:00Z',
          }),
        );
      await request.response.close();
    });

    try {
      final result = await api.startPairing(
        deviceId: 'a' * 32,
        deviceName: 'MacBook',
        platform: 'macOS',
      );
      await responseFuture;
      expect(result.code, 'A1B2C3D4E5F6');
      expect(
          result.expiresAt, DateTime.parse('2026-12-02T18:00:00Z').toLocal());
    } finally {
      api.close();
      await server.close(force: true);
    }
  });

  test('pair status reports whether a device was approved', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final api = PairingApi('127.0.0.1:${server.port}');
    final responseFuture = server.first.then((request) async {
      expect(request.method, 'GET');
      expect(request.uri.path, '/v1/pair/status');
      expect(request.uri.queryParameters['deviceId'], 'b' * 32);
      request.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'state': 'paired'}));
      await request.response.close();
    });

    try {
      expect(await api.isPaired('b' * 32), isTrue);
      await responseFuture;
    } finally {
      api.close();
      await server.close(force: true);
    }
  });
}
