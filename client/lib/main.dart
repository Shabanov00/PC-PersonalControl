import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'pairing_api.dart';
import 'relay_host_page.dart';

void main() {
  runApp(const PcCompanionApp());
}

class PcCompanionApp extends StatelessWidget {
  const PcCompanionApp({super.key});

  @override
  Widget build(BuildContext context) {
    const seedColor = Color(0xFF4263EB);

    return MaterialApp(
      title: 'PC Companion',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: seedColor,
          brightness: Brightness.light,
        ),
        scaffoldBackgroundColor: const Color(0xFFF6F7FB),
      ),
      home: Platform.isMacOS || Platform.isWindows
          ? const HostPage()
          : const PairingPage(),
    );
  }
}

class PairingPage extends StatefulWidget {
  const PairingPage({super.key});

  @override
  State<PairingPage> createState() => _PairingPageState();
}

class _PairingPageState extends State<PairingPage> {
  final TextEditingController _gatewayController = TextEditingController();
  String? _deviceId;
  String? _pairCode;
  DateTime? _expiresAt;
  String? _error;
  Timer? _pollTimer;
  PairingApi? _pairingApi;
  bool _isReady = false;
  bool _isWorking = false;
  bool _isPaired = false;
  bool _pollInProgress = false;

  String get _platformName {
    if (Platform.isMacOS) return 'macOS';
    if (Platform.isWindows) return 'Windows';
    return 'Компьютер';
  }

  String get _deviceName {
    final hostname = Platform.localHostname.trim();
    return hostname.isEmpty ? 'Это устройство' : hostname;
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadSavedPairing());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _pairingApi?.close();
    _gatewayController.dispose();
    super.dispose();
  }

  Future<void> _loadSavedPairing() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      var deviceId = preferences.getString('device_id');
      if (deviceId == null) {
        deviceId = _newDeviceId();
        await preferences.setString('device_id', deviceId);
      }
      final gatewayAddress = preferences.getString('gateway_address') ?? '';
      _gatewayController.text = gatewayAddress;
      var paired = false;
      String? gatewayError;
      if (gatewayAddress.isNotEmpty) {
        PairingApi? api;
        try {
          api = PairingApi(gatewayAddress);
          paired = await api.isPaired(deviceId);
          _pairingApi = api;
        } on Object catch (error) {
          gatewayError = _readableError(error);
          api?.close();
        }
      }
      if (mounted) {
        setState(() {
          _deviceId = deviceId;
          _isPaired = paired;
          _error = gatewayError;
          _isReady = true;
        });
      }
    } on Object catch (error) {
      final deviceId = _deviceId ?? _newDeviceId();
      if (mounted) {
        setState(() {
          _deviceId = deviceId;
          _isReady = true;
          _error = 'Не удалось загрузить сохранённое состояние: $error';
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

  Future<void> _startPairing() async {
    if (_isWorking || !_isReady) return;
    setState(() {
      _isWorking = true;
      _error = null;
      _pairCode = null;
      _expiresAt = null;
    });
    _pollTimer?.cancel();
    _pairingApi?.close();
    _pairingApi = null;

    PairingApi? api;
    try {
      final preferences = await SharedPreferences.getInstance();
      final gatewayAddress = _gatewayController.text.trim();
      await preferences.setString('gateway_address', gatewayAddress);
      api = PairingApi(gatewayAddress);
      final request = await api.startPairing(
        deviceId: _deviceId!,
        deviceName: _deviceName,
        platform: _platformName,
      );
      _pairingApi?.close();
      _pairingApi = api;
      if (!mounted) {
        api.close();
        return;
      }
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
      api?.close();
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
      if (mounted) {
        setState(() => _error = _readableError(error));
      }
    } finally {
      _pollInProgress = false;
    }
  }

  String _readableError(Object error) {
    final value = error.toString();
    return value.startsWith('Exception: ')
        ? value.substring('Exception: '.length)
        : value;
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
    final colors = Theme.of(context).colorScheme;
    final status = _isPaired
        ? 'Привязано'
        : _pairCode != null
            ? 'Ожидает подтверждения'
            : 'Не привязано';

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
                          color: colors.primary,
                          borderRadius: BorderRadius.circular(15),
                        ),
                        child: const Icon(
                          Icons.devices_rounded,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(width: 14),
                      const Column(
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
                            'Привязка к Telegram',
                            style: TextStyle(color: Color(0xFF687083)),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 36),
                  Text(
                    'Подключите компьютер',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.5,
                        ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'После привязки устройство появится в списке вашего бота.',
                    style: TextStyle(
                      fontSize: 15,
                      height: 1.5,
                      color: Color(0xFF687083),
                    ),
                  ),
                  const SizedBox(height: 22),
                  _DeviceCard(
                    platformName: _platformName,
                    deviceName: _deviceName,
                    deviceId: _deviceId ?? '—',
                    status: status,
                  ),
                  const SizedBox(height: 18),
                  _PairingCard(
                    gatewayController: _gatewayController,
                    isReady: _isReady,
                    isWorking: _isWorking,
                    isPaired: _isPaired,
                    pairCode: _pairCode,
                    expiresAt: _expiresAt,
                    error: _error,
                    onStart: _startPairing,
                    onCopyCode: _copyPairCommand,
                  ),
                  const SizedBox(height: 18),
                  const _PairingSteps(),
                  const SizedBox(height: 20),
                  const Center(
                    child: Text(
                      'Токен бота остаётся на Windows-шлюзе. Не открывайте '
                      'его порт для доступа из интернета.',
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

class _DeviceCard extends StatelessWidget {
  const _DeviceCard({
    required this.platformName,
    required this.deviceName,
    required this.deviceId,
    required this.status,
  });

  final String platformName;
  final String deviceName;
  final String deviceId;
  final String status;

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
        padding: const EdgeInsets.all(20),
        child: Row(
          children: [
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: const Color(0xFFF0F2FF),
                borderRadius: BorderRadius.circular(15),
              ),
              child: Icon(
                platformName == 'macOS'
                    ? Icons.laptop_mac_rounded
                    : Icons.desktop_windows_rounded,
                color: Theme.of(context).colorScheme.primary,
              ),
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
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    platformName,
                    style: const TextStyle(
                      color: Color(0xFF687083),
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    'ID …${deviceId.length >= 8 ? deviceId.substring(deviceId.length - 8).toUpperCase() : deviceId}',
                    style: const TextStyle(
                      color: Color(0xFF8A91A0),
                      fontSize: 11,
                      letterSpacing: 0.4,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            _StatusPill(
              label: status,
              icon: status == 'Привязано'
                  ? Icons.check_circle_outline_rounded
                  : Icons.circle_outlined,
            ),
          ],
        ),
      ),
    );
  }
}

class _PairingCard extends StatelessWidget {
  const _PairingCard({
    required this.gatewayController,
    required this.isReady,
    required this.isWorking,
    required this.isPaired,
    required this.pairCode,
    required this.expiresAt,
    required this.error,
    required this.onStart,
    required this.onCopyCode,
  });

  final TextEditingController gatewayController;
  final bool isReady;
  final bool isWorking;
  final bool isPaired;
  final String? pairCode;
  final DateTime? expiresAt;
  final String? error;
  final VoidCallback onStart;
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
                  'Привязка Telegram',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            const SizedBox(height: 18),
            TextField(
              controller: gatewayController,
              enabled: isReady && !isWorking && !isPaired,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: 'Адрес Windows-ПК',
                hintText: '192.168.1.20:47821',
                helperText: 'Mac и Windows должны быть в одной сети Wi-Fi.',
                prefixIcon: const Icon(Icons.router_outlined),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(13),
                ),
              ),
            ),
            if (pairCode != null) ...[
              const SizedBox(height: 18),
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
              const SizedBox(height: 14),
              Text(
                error!,
                style: const TextStyle(
                  height: 1.4,
                  color: Color(0xFFB42318),
                ),
              ),
            ],
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: !isReady || isWorking || isPaired ? null : onStart,
                icon: isWorking
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.key_rounded),
                label: Text(
                  isPaired
                      ? 'Устройство привязано'
                      : pairCode == null
                          ? 'Получить код привязки'
                          : 'Запросить новый код',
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

class _PairingSteps extends StatelessWidget {
  const _PairingSteps();

  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 0,
      color: const Color(0xFFEFF3FF),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: const Padding(
        padding: EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Как привязать устройство',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            SizedBox(height: 14),
            _StepRow(
              number: '1',
              text: 'Укажите адрес Windows-ПК, где работает бот.',
            ),
            SizedBox(height: 12),
            _StepRow(
              number: '2',
              text: 'Получите код и отправьте /pair <код> боту.',
            ),
            SizedBox(height: 12),
            _StepRow(
              number: '3',
              text: 'Сверьте последние 8 символов ID, подтвердите запрос '
                  'в боте; устройство появится в /devices.',
            ),
          ],
        ),
      ),
    );
  }
}

class _StepRow extends StatelessWidget {
  const _StepRow({required this.number, required this.text});

  final String number;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CircleAvatar(
          radius: 12,
          backgroundColor: const Color(0xFFDCE5FF),
          child: Text(
            number,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: Color(0xFF2949B8),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(height: 1.4, color: Color(0xFF414B60)),
          ),
        ),
      ],
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.label, required this.icon});

  final String label;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: const Color(0xFFF1F2F5),
        borderRadius: BorderRadius.circular(30),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: const Color(0xFF7A8292)),
          const SizedBox(width: 6),
          Text(
            label,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: Color(0xFF596174),
            ),
          ),
        ],
      ),
    );
  }
}
