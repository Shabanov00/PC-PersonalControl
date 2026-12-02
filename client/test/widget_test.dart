import 'dart:io' show Platform;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pc_companion/relay_host_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('the host app connects to the shared relay for pairing', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      MaterialApp(
        home: HostPage(tokenStorage: _UnusedRelayTokenStorage()),
      ),
    );
    await tester.pumpAndSettle();

    final hostName = Platform.isMacOS ? 'Mac' : 'Windows';
    expect(find.text('Привязка $hostName к Telegram'), findsOneWidget);
    expect(find.text('Адрес relay-сервера'), findsOneWidget);
    expect(find.text('Токен существующего бота'), findsNothing);
    expect(find.text('Windows-ПК'), findsNothing);
    expect(find.byType(Slider), findsNothing);
    expect(find.byType(TextField), findsOneWidget);

    final pairButton = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Получить код привязки'),
    );
    expect(pairButton.onPressed, isNotNull);
  });
}

class _UnusedRelayTokenStorage implements RelayTokenStorage {
  @override
  Future<String?> read() async => null;

  @override
  Future<void> write(String token) async {}
}
