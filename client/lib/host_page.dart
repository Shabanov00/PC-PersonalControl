import 'dart:async';
import 'dart:io';
import 'dart:math';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'mac_gateway.dart';
import 'pairing_api.dart';
import 'telegram_bot_api.dart';

abstract interface class BotTokenStorage {
  Future<String?> read();

  Future<void> write(String token);
}

class SecureBotTokenStorage implements BotTokenStorage {
  SecureBotTokenStorage()
      : _storage = Platform.isMacOS
            ? const FlutterSecureStorage(
                mOptions: MacOsOptions(usesDataProtectionKeychain: false),
              )
            : const FlutterSecureStorage();

  final FlutterSecureStorage _storage;
  static const _tokenKey = 'telegram_bot_token';

  @override
  Future<String?> read() => _storage.read(key: _tokenKey);

  @override
  Future<void> write(String token) =>
      _storage.write(key: _tokenKey, value: token);
}

class HostPage extends StatefulWidget {
  const HostPage({
    super.key,
    this.tokenStorage,
    this.gatewayFactory,
  });

  final BotTokenStorage? tokenStorage;
  final MacGatewayService Function(SharedPreferences preferences)?
      gatewayFactory;

  @override
  State<HostPage> createState() => _HostPageState();
}

class _HostPageState extends State<HostPage> {
  final TextEditingController _tokenController = TextEditingController();
  final BotTokenStorage _defaultTokenStorage = SecureBotTokenStorage();
  String? _deviceId;
  String? _botUsername;
  String? _pairCode;
  DateTime? _expiresAt;
  String? _error;
  List<String> _localAddresses = [];
  Timer? _pollTimer;
  StreamSubscription<String?>? _gatewaySubscription;
  PairingApi? _pairingApi;
  MacGatewayService? _gateway;
  bool _isReady = false;
  bool _isWorking = false;
  bool _isBotRunning = false;
  bool _isPaired = false;
  bool _pollInProgress = false;
  bool _obscureToken = true;

  String get _hostName => Platform.isMacOS ? 'Mac' : 'Windows';
  String get _platformName => Platform.isMacOS ? 'macOS' : 'Windows';

  BotTokenStorage get _tokenStorage =>
      widget.tokenStorage ?? _defaultTokenStorage;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _gatewaySubscription?.cancel();
    _pairingApi?.close();
    unawaited(_gateway?.dispose());
    _tokenController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      var deviceId = preferences.getString('device_id');
      if (deviceId == null) {
        deviceId = _newDeviceId();
        await preferences.setString('device_id', deviceId);
      }
      _deviceId = deviceId;
      _tokenController.text = await _tokenStorage.read() ?? '';
      if (mounted) setState(() => _isReady = true);
      if (_tokenController.text.isNotEmpty) {
        await _connectBot(_tokenController.text, saveToken: false);
      }
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _isReady = true;
          _error = _readableError(error);
        });
      }
    }
  }

  String _newDeviceId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  Future<void> _connectBot(String value, {bool saveToken = true}) async {
    if (_isWorking) return;
    final token = value.trim();
    if (token.isEmpty) {
      setState(() => _error = 'Введите токен существующего Telegram-бота.');
      return;
    }
    setState(() {
      _isWorking = true;
      _error = null;
    });

    try {
      final preferences = await SharedPreferences.getInstance();
      _gateway ??= widget.gatewayFactory?.call(preferences) ??
          MacGatewayService(
            preferences: preferences,
            apiFactory: (token) => TelegramBotApi(token),
            hostDeviceId: _deviceId,
            hostPlatform: _platformName,
          );
      _gatewaySubscription ??= _gateway!.statusChanges.listen((error) {
        if (mounted) setState(() => _error = error);
      });
      await _gateway!.start(token);
      if (saveToken) await _tokenStorage.write(token);
      _pairingApi?.close();
      _pairingApi = PairingApi('127.0.0.1:${_gateway!.listeningPort}');
      final localAddresses = await _gateway!.localAddresses;
      final paired = await _pairingApi!.isPaired(_deviceId!);
      final me = _gateway!.botUsername;
      if (!mounted) return;
      setState(() {
        _isBotRunning = true;
        _botUsername = me;
        _localAddresses = localAddresses;
        _isPaired = paired;
        _isWorking = false;
        _error = null;
      });
    } on Object catch (error) {
      await _gateway?.stop();
      if (mounted) {
        setState(() {
          _isBotRunning = false;
          _isWorking = false;
          _error = _readableError(error);
        });
      }
    }
  }

  Future<void> _stopBot() async {
    _pollTimer?.cancel();
    _pairingApi?.close();
    _pairingApi = null;
    await _gateway?.stop();
    if (mounted) {
      setState(() {
        _isBotRunning = false;
        _pairCode = null;
        _expiresAt = null;
        _error = null;
      });
    }
  }

  Future<void> _startPairing() async {
    if (_isWorking || !_isReady || !_isBotRunning) return;
    setState(() {
      _isWorking = true;
      _error = null;
      _pairCode = null;
      _expiresAt = null;
    });
    _pollTimer?.cancel();
    try {
      final request = await _pairingApi!.startPairing(
        deviceId: _deviceId!,
        deviceName: Platform.localHostname,
        platform: _platformName,
      );
      if (!mounted) return;
      setState(() {
        _pairCode = request.code;
        _expiresAt = request.expiresAt;
        _isWorking = false;
      });
      _pollTimer = Timer.periodic(
        const Duration(seconds: 3),
        (_) => unawaited(_pollPairing()),
      );
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _error = _readableError(error);
          _isWorking = false;
        });
      }
    }
  }

  Future<void> _pollPairing() async {
    if (_pollInProgress || _pairingApi == null || _deviceId == null) return;
    if (_expiresAt != null && DateTime.now().isAfter(_expiresAt!)) {
      _pollTimer?.cancel();
      if (mounted) {
        setState(() {
          _error = 'Код истёк. Запросите новый.';
          _pairCode = null;
        });
      }
      return;
    }
    _pollInProgress = true;
    try {
      final paired = await _pairingApi!.isPaired(_deviceId!);
      if (paired && mounted) {
        _pollTimer?.cancel();
        setState(() {
          _isPaired = true;
          _error = null;
        });
      }
    } on Object catch (error) {
      if (mounted) setState(() => _error = _readableError(error));
    } finally {
      _pollInProgress = false;
    }
  }

  String _readableError(Object error) {
    final value = error.toString();
    for (final prefix in ['Exception: ', 'HttpException: ']) {
      if (value.startsWith(prefix)) return value.substring(prefix.length);
    }
    return value;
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

  @override
  Widget build(BuildContext context) {
    final status = _isPaired
        ? 'Привязано'
        : _pairCode != null
            ? 'Ожидает подтверждения'
            : 'Не привязано';
    final deviceId = _deviceId ?? '—';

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
                  _HostHeader(hostName: _hostName),
                  const SizedBox(height: 32),
                  Text(
                    'Подключите этот компьютер к боту',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.5,
                        ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Бот будет работать прямо на $_hostName — сервер и роутер не нужны.',
                    style: TextStyle(
                      fontSize: 15,
                      height: 1.5,
                      color: Color(0xFF687083),
                    ),
                  ),
                  const SizedBox(height: 20),
                  _HostDeviceCard(
                    deviceName: Platform.localHostname,
                    deviceId: deviceId,
                    platformName: _platformName,
                    status: status,
                  ),
                  const SizedBox(height: 18),
                  _HostConnectionCard(
                    tokenController: _tokenController,
                    obscureToken: _obscureToken,
                    isReady: _isReady,
                    isWorking: _isWorking,
                    isRunning: _isBotRunning,
                    botUsername: _botUsername,
                    localAddresses: _localAddresses,
                    pairCode: _pairCode,
                    expiresAt: _expiresAt,
                    error: _error,
                    isPaired: _isPaired,
                    hostName: _hostName,
                    onToggleTokenVisibility: () =>
                        setState(() => _obscureToken = !_obscureToken),
                    onConnect: () => unawaited(
                      _connectBot(_tokenController.text),
                    ),
                    onStop: () => unawaited(_stopBot()),
                    onStartPairing: () => unawaited(_startPairing()),
                    onCopyCode: _copyPairCommand,
                  ),
                  const SizedBox(height: 18),
                  _HostInstructions(hostName: _hostName),
                  const SizedBox(height: 18),
                  const Center(
                    child: Text(
                      'Токен хранится в защищённом системном хранилище. '
                      'Бот и локальный шлюз работают, пока PC Companion открыт.',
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

class _HostHeader extends StatelessWidget {
  const _HostHeader({required this.hostName});

  final String hostName;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Row(
      children: [
        Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            color: colors.primary,
            borderRadius: BorderRadius.circular(15),
          ),
          child: Icon(
            hostName == 'Mac'
                ? Icons.laptop_mac_rounded
                : Icons.desktop_windows_rounded,
            color: Colors.white,
          ),
        ),
        const SizedBox(width: 14),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'PC Companion',
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.4,
              ),
            ),
            SizedBox(height: 2),
            Text(
              '$hostName как Telegram-шлюз',
              style: TextStyle(color: Color(0xFF687083)),
            ),
          ],
        ),
      ],
    );
  }
}

class _HostDeviceCard extends StatelessWidget {
  const _HostDeviceCard({
    required this.deviceName,
    required this.deviceId,
    required this.platformName,
    required this.status,
  });

  final String deviceName;
  final String deviceId;
  final String platformName;
  final String status;

  @override
  Widget build(BuildContext context) {
    final suffix = deviceId.length >= 8
        ? deviceId.substring(deviceId.length - 8).toUpperCase()
        : deviceId;
    return Card(
      elevation: 0,
      color: Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: const BorderSide(color: Color(0xFFE7E9F0)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          children: [
            Icon(
              platformName == 'macOS'
                  ? Icons.laptop_mac_rounded
                  : Icons.desktop_windows_rounded,
              color: Color(0xFF4263EB),
              size: 32,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    deviceName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  Text(
                    '$platformName · ID …$suffix',
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xFF687083),
                    ),
                  ),
                ],
              ),
            ),
            Text(
              status,
              style: const TextStyle(
                color: Color(0xFF596174),
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HostConnectionCard extends StatelessWidget {
  const _HostConnectionCard({
    required this.tokenController,
    required this.obscureToken,
    required this.isReady,
    required this.isWorking,
    required this.isRunning,
    required this.botUsername,
    required this.localAddresses,
    required this.pairCode,
    required this.expiresAt,
    required this.error,
    required this.isPaired,
    required this.hostName,
    required this.onToggleTokenVisibility,
    required this.onConnect,
    required this.onStop,
    required this.onStartPairing,
    required this.onCopyCode,
  });

  final TextEditingController tokenController;
  final bool obscureToken;
  final bool isReady;
  final bool isWorking;
  final bool isRunning;
  final String? botUsername;
  final List<String> localAddresses;
  final String? pairCode;
  final DateTime? expiresAt;
  final String? error;
  final bool isPaired;
  final String hostName;
  final VoidCallback onToggleTokenVisibility;
  final VoidCallback onConnect;
  final VoidCallback onStop;
  final VoidCallback onStartPairing;
  final VoidCallback onCopyCode;

  @override
  Widget build(BuildContext context) {
    return Card(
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
            const Row(
              children: [
                Icon(Icons.send_rounded, color: Color(0xFF4263EB)),
                SizedBox(width: 10),
                Text(
                  'Подключение к Telegram',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            const SizedBox(height: 16),
            TextField(
              controller: tokenController,
              enabled: isReady && !isWorking && !isRunning,
              obscureText: obscureToken,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'Токен существующего бота',
                helperText:
                    'Введите токен из BotFather. Не отправляйте его в чат.',
                prefixIcon: const Icon(Icons.key_rounded),
                suffixIcon: IconButton(
                  tooltip: obscureToken ? 'Показать токен' : 'Скрыть токен',
                  onPressed: onToggleTokenVisibility,
                  icon: Icon(
                    obscureToken
                        ? Icons.visibility_rounded
                        : Icons.visibility_off_rounded,
                  ),
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(13),
                ),
              ),
            ),
            if (isRunning) ...[
              const SizedBox(height: 12),
              Text(
                botUsername == null
                    ? 'Бот подключён'
                    : 'Подключён: @$botUsername',
                style: const TextStyle(
                  color: Color(0xFF287A45),
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (localAddresses.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  'Шлюз для устройств в этой сети: '
                  '${localAddresses.first}:47821',
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFF687083),
                  ),
                ),
              ],
            ],
            if (pairCode != null) ...[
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
                    const Text(
                      'Отправьте боту команду',
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF414B60),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: SelectableText(
                            '/pair $pairCode',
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
                          onPressed: onCopyCode,
                          icon: const Icon(Icons.copy_rounded),
                        ),
                      ],
                    ),
                    if (expiresAt != null)
                      Text(
                        'Код действует до ${TimeOfDay.fromDateTime(expiresAt!).format(context)}',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF687083),
                        ),
                      ),
                  ],
                ),
              ),
            ],
            if (error != null) ...[
              const SizedBox(height: 12),
              Text(
                error!,
                style: const TextStyle(
                  height: 1.4,
                  color: Color(0xFFB42318),
                ),
              ),
            ],
            const SizedBox(height: 16),
            if (isRunning)
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: isWorking || isPaired ? null : onStartPairing,
                      icon: isWorking
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.link_rounded),
                      label: Text(
                        isPaired
                            ? '$hostName привязан'
                            : pairCode == null
                                ? 'Получить код привязки'
                                : 'Запросить новый код',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: 'Остановить хост',
                    onPressed: isWorking ? null : onStop,
                    icon: const Icon(Icons.stop_circle_outlined),
                  ),
                ],
              )
            else
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: !isReady || isWorking ? null : onConnect,
                  icon: isWorking
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.cloud_sync_rounded),
                  label: Text(
                    isWorking
                        ? 'Подключение…'
                        : 'Запустить бота на этом $hostName',
                  ),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(13),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _HostInstructions extends StatelessWidget {
  const _HostInstructions({required this.hostName});

  final String hostName;

  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 0,
      color: const Color(0xFFEFF3FF),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Как подключиться',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 12),
            Text(
              '1. Вставьте токен существующего бота и запустите его на $hostName.\n'
              '2. Получите код и отправьте /pair КОД в личный чат бота.\n'
              '3. Сверьте ID и подтвердите запрос кнопкой в Telegram.\n\n'
              'Первый подтверждённый аккаунт станет владельцем этого хоста.\n\n'
              'Не запускайте этого же бота на другом компьютере одновременно. '
              'Для привязки дополнительных устройств укажите им локальный IP '
              'этого компьютера.',
              style: const TextStyle(height: 1.5, color: Color(0xFF414B60)),
            ),
          ],
        ),
      ),
    );
  }
}
