import 'dart:async';
import 'dart:io';
import 'dart:math';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'relay_device_client.dart';

abstract interface class RelayTokenStorage {
  Future<String?> read();

  Future<void> write(String token);
}

class SecureRelayTokenStorage implements RelayTokenStorage {
  SecureRelayTokenStorage()
      : _storage = Platform.isMacOS
            ? const FlutterSecureStorage(
                mOptions: MacOsOptions(usesDataProtectionKeychain: false),
              )
            : const FlutterSecureStorage();

  final FlutterSecureStorage _storage;
  static const _tokenKey = 'relay_device_token';

  @override
  Future<String?> read() => _storage.read(key: _tokenKey);

  @override
  Future<void> write(String token) =>
      _storage.write(key: _tokenKey, value: token);
}

class HostPage extends StatefulWidget {
  const HostPage({super.key, this.tokenStorage});

  final RelayTokenStorage? tokenStorage;

  @override
  State<HostPage> createState() => _HostPageState();
}

class _HostPageState extends State<HostPage> {
  static const _relayUrlKey = 'control_relay_url';
  static const _pairCodeKey = 'relay_pair_code';
  static const _pairExpiryKey = 'relay_pair_expiry';

  final TextEditingController _relayController = TextEditingController();
  final RelayTokenStorage _defaultTokenStorage = SecureRelayTokenStorage();
  String? _deviceId;
  String? _deviceToken;
  String? _pairCode;
  DateTime? _expiresAt;
  String? _error;
  RelayDeviceClient? _agent;
  bool _isReady = false;
  bool _isWorking = false;
  bool _isConnected = false;

  String get _hostName => Platform.isMacOS ? 'Mac' : 'Windows';
  String get _platformName => Platform.isMacOS ? 'macOS' : 'Windows';
  RelayTokenStorage get _tokenStorage =>
      widget.tokenStorage ?? _defaultTokenStorage;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    unawaited(_agent?.stop());
    _relayController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      var deviceId = preferences.getString('device_id');
      if (deviceId == null) {
        final random = Random.secure();
        deviceId = List.generate(
          16,
          (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join();
        await preferences.setString('device_id', deviceId);
      }
      _deviceId = deviceId;
      _relayController.text = preferences.getString(_relayUrlKey) ??
          'https://pc-personal-control-relay.interesnoz18.workers.dev';
      _deviceToken = await _tokenStorage.read();
      _pairCode = preferences.getString(_pairCodeKey);
      final expiry = preferences.getInt(_pairExpiryKey);
      if (expiry != null) {
        _expiresAt = DateTime.fromMillisecondsSinceEpoch(expiry);
        if (_expiresAt!.isBefore(DateTime.now())) {
          _pairCode = null;
        }
      }
      if (mounted) setState(() => _isReady = true);
      if (_deviceToken != null) await _startAgent();
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _isReady = true;
          _error = _readableError(error);
        });
      }
    }
  }

  Future<void> _createPairing() async {
    if (_isWorking || !_isReady || _isConnected) return;
    setState(() {
      _isWorking = true;
      _error = null;
    });
    try {
      final deviceId = _deviceId!;
      final relayUrl = _relayController.text.trim();
      final pairing = await RelayDeviceClient.startPairing(
        relayUrl: relayUrl,
        deviceId: deviceId,
        deviceName: Platform.localHostname,
        platform: _platformName,
      );
      final preferences = await SharedPreferences.getInstance();
      await _tokenStorage.write(pairing.deviceToken);
      await preferences.setString(_relayUrlKey, relayUrl);
      await preferences.setString(_pairCodeKey, pairing.code);
      await preferences.setInt(
        _pairExpiryKey,
        pairing.expiresAt.millisecondsSinceEpoch,
      );
      if (!mounted) return;
      setState(() {
        _deviceToken = pairing.deviceToken;
        _pairCode = pairing.code;
        _expiresAt = pairing.expiresAt;
        _isWorking = false;
      });
      await _startAgent();
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _error = _readableError(error);
          _isWorking = false;
        });
      }
    }
  }

  Future<void> _startAgent() async {
    if (_deviceToken == null || _deviceId == null) return;
    await _agent?.stop();
    final preferences = await SharedPreferences.getInstance();
    final relayUrl =
        preferences.getString(_relayUrlKey) ?? _relayController.text.trim();
    _agent = RelayDeviceClient(
      relayUrl: relayUrl,
      deviceId: _deviceId!,
      deviceToken: _deviceToken!,
      deviceName: Platform.localHostname,
      platform: _platformName,
      onConnectionChanged: (connected, error) {
        if (!mounted) return;
        setState(() {
          _isConnected = connected;
          if (connected) {
            _error = null;
            _pairCode = null;
            unawaited(preferences.remove(_pairCodeKey));
            unawaited(preferences.remove(_pairExpiryKey));
          } else if (error != null && _pairCode == null) {
            _error = error;
          }
        });
      },
    );
    await _agent!.start();
  }

  Future<void> _stopAgent() async {
    await _agent?.stop();
    if (mounted) setState(() => _isConnected = false);
  }

  Future<void> _copyPairCommand() async {
    final code = _pairCode;
    if (code == null) return;
    await Clipboard.setData(ClipboardData(text: '/pair $code'));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Команда скопирована')),
      );
    }
  }

  String _readableError(Object error) {
    final value = error.toString();
    for (final prefix in ['Exception: ', 'HttpException: ']) {
      if (value.startsWith(prefix)) return value.substring(prefix.length);
    }
    return value;
  }

  @override
  Widget build(BuildContext context) {
    final status = _isConnected
        ? 'В сети'
        : _pairCode != null
            ? 'Ожидает подтверждения в Telegram'
            : _deviceToken != null
                ? 'Подключение…'
                : 'Не привязано';
    final id = _deviceId == null ? '—' : '…${_deviceId!.substring(24)}';
    final codeExpired =
        _expiresAt != null && _expiresAt!.isBefore(DateTime.now());

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(28),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          color: Theme.of(context).colorScheme.primary,
                          borderRadius: BorderRadius.circular(15),
                        ),
                        child: Icon(
                          Platform.isMacOS
                              ? Icons.laptop_mac_rounded
                              : Icons.desktop_windows_rounded,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(width: 14),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'PC Companion',
                            style: TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            'Привязка $_hostName к Telegram',
                            style: const TextStyle(color: Color(0xFF687083)),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 32),
                  Text(
                    'Подключите компьютер',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Бот и устройства связываются через защищённый relay. '
                    'Токен бота вводить здесь не нужно.',
                    style: TextStyle(
                      fontSize: 15,
                      height: 1.5,
                      color: Color(0xFF687083),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Card(
                    elevation: 0,
                    color: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                      side: const BorderSide(color: Color(0xFFE7E9F0)),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(22),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            Platform.localHostname,
                            style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '$_platformName · ID $id · $status',
                            style: const TextStyle(
                              color: Color(0xFF687083),
                              fontSize: 13,
                            ),
                          ),
                          const SizedBox(height: 18),
                          TextField(
                            controller: _relayController,
                            enabled:
                                _isReady && !_isWorking && _deviceToken == null,
                            autocorrect: false,
                            enableSuggestions: false,
                            decoration: InputDecoration(
                              labelText: 'Адрес relay-сервера',
                              hintText: 'https://<worker>.workers.dev',
                              prefixIcon: const Icon(Icons.cloud_outlined),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(13),
                              ),
                            ),
                          ),
                          if (_pairCode != null) ...[
                            const SizedBox(height: 16),
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(16),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF0F4FF),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text('Отправьте боту команду'),
                                  Row(
                                    children: [
                                      Expanded(
                                        child: SelectableText(
                                          '/pair $_pairCode',
                                          style: const TextStyle(
                                            fontFamily: 'monospace',
                                            fontSize: 17,
                                            fontWeight: FontWeight.w700,
                                            color: Color(0xFF2949B8),
                                          ),
                                        ),
                                      ),
                                      IconButton(
                                        tooltip: 'Скопировать команду',
                                        onPressed: _copyPairCommand,
                                        icon: const Icon(Icons.copy_rounded),
                                      ),
                                    ],
                                  ),
                                  if (_expiresAt != null)
                                    Text(
                                      codeExpired
                                          ? 'Код истёк. Запросите новый.'
                                          : 'Код действует до ${TimeOfDay.fromDateTime(_expiresAt!).format(context)}',
                                      style: const TextStyle(
                                        fontSize: 12,
                                        color: Color(0xFF687083),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                          if (_error != null) ...[
                            const SizedBox(height: 12),
                            Text(
                              _error!,
                              style: const TextStyle(
                                height: 1.4,
                                color: Color(0xFFB42318),
                              ),
                            ),
                          ],
                          const SizedBox(height: 16),
                          if (_deviceToken == null || codeExpired)
                            SizedBox(
                              width: double.infinity,
                              child: FilledButton.icon(
                                onPressed: !_isReady || _isWorking
                                    ? null
                                    : _createPairing,
                                icon: _isWorking
                                    ? const SizedBox.square(
                                        dimension: 18,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : const Icon(Icons.link_rounded),
                                label: Text(
                                  _isWorking
                                      ? 'Подключение…'
                                      : _pairCode == null
                                          ? 'Получить код привязки'
                                          : 'Запросить новый код',
                                ),
                              ),
                            )
                          else
                            Row(
                              children: [
                                Expanded(
                                  child: OutlinedButton.icon(
                                    onPressed:
                                        _isConnected ? null : _startAgent,
                                    icon: const Icon(Icons.sync_rounded),
                                    label: const Text('Переподключить'),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                IconButton(
                                  tooltip: 'Отключить это устройство',
                                  onPressed: _stopAgent,
                                  icon: const Icon(Icons.link_off_rounded),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Center(
                    child: Text(
                      'Секрет устройства хранится в системном защищённом '
                      'хранилище. Не отправляйте его в Telegram.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.4,
                        color: Color(0xFF7A8292),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
