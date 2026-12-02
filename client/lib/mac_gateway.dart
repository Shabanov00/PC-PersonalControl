import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'desktop_controls.dart';
import 'host_telemetry.dart';
import 'telegram_bot_api.dart';

class MacGatewayService {
  MacGatewayService({
    required SharedPreferences preferences,
    required TelegramApi Function(String token) apiFactory,
    DesktopControls? controls,
    HostTelemetry? telemetry,
    this.hostDeviceId,
    this.hostPlatform = 'macOS',
    this.port = 47821,
  })  : _preferences = preferences,
        _apiFactory = apiFactory,
        _controls = controls ?? SystemDesktopControls(),
        _telemetry = telemetry ?? SystemHostTelemetry();

  static const _ownerKey = 'telegram_owner_id';
  static const _devicesKey = 'registered_devices';
  static const _offsetKey = 'telegram_update_offset';
  static const _dashboardMessageIdKey = 'telegram_dashboard_message_id';
  static const _dashboardChatIdKey = 'telegram_dashboard_chat_id';
  static const _speedTestKey = 'host_speed_test_mbps';

  final SharedPreferences _preferences;
  final TelegramApi Function(String token) _apiFactory;
  final DesktopControls _controls;
  final HostTelemetry _telemetry;
  final String? hostDeviceId;
  final String hostPlatform;
  final int port;
  final StreamController<String?> _statusController =
      StreamController<String?>.broadcast();
  final Map<String, _PendingPairing> _pending = {};
  final Map<String, List<DateTime>> _requestTimes = {};
  HttpServer? _server;
  StreamSubscription<HttpRequest>? _httpSubscription;
  Timer? _dashboardTimer;
  TelegramApi? _api;
  Future<void>? _polling;
  bool _stopping = false;
  String? _lastError;
  String? _botUsername;
  int? _offset;

  Stream<String?> get statusChanges => _statusController.stream;
  String? get lastError => _lastError;
  String? get botUsername => _botUsername;
  bool get isRunning => _server != null;
  int? get listeningPort => _server?.port;
  String? get ownerId => _preferences.getString(_ownerKey);

  Future<List<String>> get localAddresses async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    return interfaces
        .expand((interface) => interface.addresses)
        .where(_isPrivateLanAddress)
        .map((address) => address.address)
        .toSet()
        .toList();
  }

  String _formatWeather(HostWeather weather) {
    return '🌦 ${_escapeHtml(weather.location)}: '
        '${_escapeHtml(weather.description)}, '
        '${weather.temperatureCelsius.round()}°C '
        '(ощущается ${weather.apparentTemperatureCelsius.round()}°C), '
        'влажность ${weather.humidityPercent}%, '
        'ветер ${weather.windKilometersPerHour.round()} км/ч';
  }

  String _formatTrack(TrackInfo track) {
    final uri = Uri.tryParse(track.url);
    if (uri == null || !{'http', 'https'}.contains(uri.scheme)) {
      return '🎵 ${_escapeHtml(track.title)} — ${_escapeHtml(track.artist)}';
    }
    return '<a href="${_escapeHtml(uri.toString())}">🎵 '
        '${_escapeHtml(track.title)}</a> — ${_escapeHtml(track.artist)}';
  }

  String _escapeHtml(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');

  Future<void> start(String token) async {
    if (isRunning) return;
    if (!RegExp(r'^\d{5,15}:[A-Za-z0-9_-]{20,}$').hasMatch(token)) {
      throw const FormatException('Проверьте токен Telegram-бота.');
    }
    final api = _apiFactory(token);
    try {
      final me = await api.invoke('getMe', const {});
      if (me is! Map<String, dynamic> || me['id'] == null) {
        throw const FormatException('Telegram не вернул данные бота.');
      }
      _botUsername = me['username'] is String ? me['username'] as String : null;

      final webhookInfo = await api.invoke('getWebhookInfo', const {});
      if (webhookInfo is Map<String, dynamic> &&
          webhookInfo['url'] is String &&
          (webhookInfo['url'] as String).isNotEmpty) {
        throw StateError(
          'Для этого бота настроен webhook. Отключите его в прежнем хосте '
          'перед запуском polling на $hostPlatform.',
        );
      }

      _offset = _preferences.getInt(_offsetKey);
      _api = api;
      _stopping = false;
      _server = await HttpServer.bind(
        InternetAddress.anyIPv4,
        port,
        shared: false,
      );
      _httpSubscription = _server!.listen(
        (request) => unawaited(_handleHttpRequest(request)),
        onError: (Object error) => _publishError(error),
      );
      _publishError(null);
      _polling = _pollLoop();
      _dashboardTimer = Timer.periodic(
        const Duration(hours: 1),
        (_) => unawaited(_refreshDashboard()),
      );
      if (ownerId != null) unawaited(_refreshDashboard());
    } on Object {
      api.close();
      _api = null;
      await _server?.close(force: true);
      _server = null;
      rethrow;
    }
  }

  Future<void> stop() async {
    if (!isRunning && _api == null) return;
    _stopping = true;
    _dashboardTimer?.cancel();
    _dashboardTimer = null;
    await _httpSubscription?.cancel();
    _httpSubscription = null;
    await _server?.close(force: true);
    _server = null;
    _api?.close();
    _api = null;
    _botUsername = null;
    await _polling;
    _polling = null;
    _publishError(null);
  }

  Future<void> dispose() async {
    await stop();
    await _statusController.close();
  }

  Future<void> _pollLoop() async {
    while (!_stopping) {
      try {
        final result = await _api!.invoke('getUpdates', {
          if (_offset != null) 'offset': _offset,
          'timeout': 20,
          'allowed_updates': ['message', 'callback_query'],
        });
        if (result is! List) {
          throw const FormatException(
              'Telegram вернул некорректный список обновлений.');
        }
        _publishError(null);
        for (final item in result) {
          if (_stopping) break;
          if (item is! Map<String, dynamic>) continue;
          try {
            await _processUpdate(item);
            final updateId = item['update_id'];
            if (updateId is int) {
              _offset = updateId + 1;
              await _preferences.setInt(_offsetKey, _offset!);
            }
          } on Object catch (error) {
            _publishError(error);
            if (!_stopping) {
              await Future<void>.delayed(const Duration(seconds: 2));
            }
            break;
          }
        }
      } on Object catch (error) {
        if (!_stopping) {
          _publishError(error);
          await Future<void>.delayed(const Duration(seconds: 3));
        }
      }
    }
  }

  Future<void> _processUpdate(Map<String, dynamic> update) async {
    final message = update['message'];
    if (message is Map<String, dynamic>) {
      await _processMessage(message);
      return;
    }
    final callback = update['callback_query'];
    if (callback is Map<String, dynamic>) {
      await _processCallback(callback);
    }
  }

  Future<void> _processMessage(Map<String, dynamic> message) async {
    final from = message['from'];
    final chat = message['chat'];
    if (from is! Map<String, dynamic> || chat is! Map<String, dynamic>) return;
    final userId = from['id']?.toString();
    final chatId = chat['id']?.toString();
    final chatType = chat['type'];
    final text = message['text'];
    if (userId == null ||
        chatId == null ||
        chatId != userId ||
        chatType != 'private' ||
        text is! String) {
      return;
    }

    final pairMatch = RegExp(
      r'^/pair(?:@\w+)?\s+([A-Fa-f0-9]{12})$',
    ).firstMatch(text.trim());
    if (pairMatch != null) {
      await _claimPairing(pairMatch.group(1)!, userId, chatId);
      return;
    }
    if (RegExp(r'^/devices(?:@\w+)?$').hasMatch(text.trim())) {
      if (ownerId != userId) {
        await _sendMessage(
            chatId, 'Управление доступно только владельцу бота.');
      } else {
        await _upsertDashboard(chatId, showDevices: true);
      }
      return;
    }
    final renameMatch = RegExp(
      r'^/rename(?:@\w+)?\s+([A-Fa-f0-9]{8})\s+(.+)$',
    ).firstMatch(text.trim());
    if (renameMatch != null) {
      if (ownerId != userId) {
        await _sendMessage(chatId, 'Управление доступно только владельцу.');
      } else {
        await _renameDevice(
          chatId,
          renameMatch.group(1)!.toLowerCase(),
          renameMatch.group(2)!,
        );
      }
      return;
    }
    if (RegExp(r'^/(?:start|menu|status)(?:@\w+)?$').hasMatch(text.trim())) {
      if (ownerId != userId) {
        await _sendMessage(
          chatId,
          'Сначала привяжите устройство через приложение: получите код и '
          'подтвердите /pair КОД в личном чате бота.',
        );
      } else {
        await _upsertDashboard(chatId);
      }
    }
  }

  Future<void> _claimPairing(
    String code,
    String userId,
    String chatId,
  ) async {
    final currentOwner = ownerId;
    if (currentOwner != null && currentOwner != userId) {
      await _sendMessage(
          chatId, 'Доступ запрещён: бот уже привязан к владельцу.');
      return;
    }
    final codeHash = sha256.convert(utf8.encode(code.toUpperCase())).toString();
    _PendingPairing? match;
    for (final pairing in _pending.values) {
      if (pairing.codeHash == codeHash &&
          pairing.expiresAt.isAfter(DateTime.now())) {
        match = pairing;
        break;
      }
    }
    if (match == null || match.claimedByUserId != null) {
      await _sendMessage(
        chatId,
        'Код неверный, уже использован или истёк. Запросите новый в приложении.',
      );
      return;
    }

    final suffix = match.deviceId.substring(match.deviceId.length - 8);
    await _sendMessage(
      chatId,
      'Новое устройство просит доступ:\n'
      '🖥 ${match.deviceName}\n'
      '💻 ${match.platform}\n'
      '🔑 ID …$suffix\n\n'
      'Сверьте ID в приложении и подтвердите только своё устройство.',
      replyMarkup: {
        'inline_keyboard': [
          [
            {
              'text': '✅ Подтвердить',
              'callback_data': 'pair:approve:${match.deviceId}',
            },
            {
              'text': '✖️ Отклонить',
              'callback_data': 'pair:reject:${match.deviceId}',
            },
          ],
        ],
      },
    );
    match.claimedByUserId = userId;
    match.claimedAt = DateTime.now();
  }

  Future<void> _processCallback(Map<String, dynamic> callback) async {
    final from = callback['from'];
    final message = callback['message'];
    if (from is! Map<String, dynamic> || message is! Map<String, dynamic>) {
      return;
    }
    final userId = from['id']?.toString();
    final chat = message['chat'];
    final chatId = chat is Map<String, dynamic> ? chat['id']?.toString() : null;
    final chatType = chat is Map<String, dynamic> ? chat['type'] : null;
    final callbackId = callback['id'];
    final data = callback['data'];
    if (userId == null ||
        chatId == null ||
        chatId != userId ||
        chatType != 'private' ||
        callbackId is! String ||
        data is! String) {
      return;
    }

    final match =
        RegExp(r'^pair:(approve|reject):([A-Fa-f0-9]{32})$').firstMatch(data);
    if (match == null) {
      await _processDashboardCallback(
        callbackId: callbackId,
        chatId: chatId,
        message: message,
        data: data,
      );
      return;
    }
    final deviceId = match.group(2)!.toLowerCase();
    final pairing = _pending[deviceId];
    if (pairing == null ||
        pairing.claimedByUserId != userId ||
        pairing.expiresAt.isBefore(DateTime.now()) ||
        (ownerId != null && ownerId != userId)) {
      await _answerCallback(callbackId, 'Запрос истёк или больше недоступен.');
      return;
    }

    if (match.group(1) == 'reject') {
      _pending.remove(deviceId);
      await _answerCallback(callbackId, 'Запрос отклонён.');
      await _sendMessage(chatId, 'Запрос привязки отклонён.');
      return;
    }

    if (ownerId == null) {
      await _preferences.setString(_ownerKey, userId);
    }
    final devices = _registeredDevices();
    devices.removeWhere((device) => device['deviceId'] == deviceId);
    devices.add({
      'deviceId': deviceId,
      'name': pairing.deviceName,
      'platform': pairing.platform,
      'addedAtUtc': DateTime.now().toUtc().toIso8601String(),
    });
    await _preferences.setString(_devicesKey, jsonEncode(devices));
    _pending.remove(deviceId);
    await _answerCallback(callbackId, 'Устройство добавлено.');
    await _sendMessage(
      chatId,
      '✅ Устройство добавлено: ${pairing.deviceName} (${pairing.platform}).',
    );
    await _upsertDashboard(chatId);
  }

  Future<void> _processDashboardCallback({
    required String callbackId,
    required String chatId,
    required Map<String, dynamic> message,
    required String data,
  }) async {
    if (ownerId != chatId) {
      await _answerCallback(
          callbackId, 'Управление доступно только владельцу.');
      return;
    }

    final messageId = message['message_id'];
    if (messageId is! int) {
      await _answerCallback(callbackId, 'Не удалось обновить панель.');
      return;
    }
    if (data == 'speedtest:run') {
      await _answerCallback(callbackId, 'Тестирую скорость…');
      try {
        final speed = await _telemetry.runSpeedTest();
        await _preferences.setDouble(_speedTestKey, speed);
        await _upsertDashboard(chatId, messageId: messageId);
      } on Object catch (error) {
        await _upsertDashboard(
          chatId,
          messageId: messageId,
          notice: '⚠️ Тест скорости не выполнен: ${_safeMessage(error)}',
        );
      }
      return;
    }

    String? notice;
    try {
      switch (data) {
        case 'dashboard:refresh':
        case 'dashboard:back':
          break;
        case 'dashboard:devices':
          await _answerCallback(callbackId, 'Список устройств');
          await _upsertDashboard(
            chatId,
            messageId: messageId,
            showDevices: true,
          );
          return;
        case 'volume:up':
          await _controls.adjustVolume(1);
          break;
        case 'volume:down':
          await _controls.adjustVolume(-1);
          break;
        case 'volume:mute':
          await _controls.toggleMute();
          break;
        default:
          await _answerCallback(callbackId, 'Неизвестная кнопка.');
          return;
      }
      await _answerCallback(callbackId, 'Готово');
    } on Object catch (error) {
      notice = '⚠️ Не удалось выполнить действие: ${_safeMessage(error)}';
      await _answerCallback(callbackId, 'Не удалось выполнить действие.');
    }

    await _upsertDashboard(
      chatId,
      messageId: messageId,
      notice: notice,
    );
  }

  Future<void> _upsertDashboard(
    String chatId, {
    int? messageId,
    bool showDevices = false,
    String? notice,
  }) async {
    final text =
        showDevices ? _devicesSummary() : await _dashboardText(notice: notice);
    final markup = showDevices ? _backKeyboard : _dashboardKeyboard;
    final savedChatId = _preferences.getString(_dashboardChatIdKey);
    final savedMessageId = _preferences.getInt(_dashboardMessageIdKey);
    final targetMessageId =
        messageId ?? (savedChatId == chatId ? savedMessageId : null);

    if (targetMessageId != null) {
      try {
        await _api!.invoke('editMessageText', {
          'chat_id': chatId,
          'message_id': targetMessageId,
          'text': text,
          'reply_markup': markup,
          if (!showDevices) 'parse_mode': 'HTML',
        });
        await _saveDashboardMessage(chatId, targetMessageId);
        return;
      } on HttpException catch (error) {
        final message = error.message.toLowerCase();
        if (!message.contains('message is not modified') &&
            !message.contains('message to edit not found')) {
          rethrow;
        }
      }
    }

    final result = await _sendMessage(
      chatId,
      text,
      replyMarkup: markup,
      parseMode: showDevices ? null : 'HTML',
    );
    if (result is Map<String, dynamic> && result['message_id'] is int) {
      await _saveDashboardMessage(chatId, result['message_id'] as int);
    }
  }

  Future<void> _saveDashboardMessage(String chatId, int messageId) async {
    await _preferences.setString(_dashboardChatIdKey, chatId);
    await _preferences.setInt(_dashboardMessageIdKey, messageId);
  }

  Future<void> _refreshDashboard() async {
    final chatId = ownerId;
    if (chatId == null || _stopping) return;
    try {
      await _upsertDashboard(
        chatId,
        messageId: _preferences.getString(_dashboardChatIdKey) == chatId
            ? _preferences.getInt(_dashboardMessageIdKey)
            : null,
      );
    } on Object catch (error) {
      _publishError(error);
    }
  }

  Future<String> _dashboardText({String? notice}) async {
    final snapshot = await _controls.readSnapshot();
    final telemetry = await _telemetry.read(
      speedMbps: _preferences.getDouble(_speedTestKey),
    );
    final now = DateTime.now();
    final deviceName = _hostDisplayName;
    final deviceCount = _registeredDevices().length;
    final lines = <String>[
      '🖥 ${_escapeHtml(deviceName)} · ${_escapeHtml(hostPlatform)}',
      '🟢 Бот подключён',
      '🕒 ${_formatDateTime(now)}',
      '💻 Привязано устройств: $deviceCount',
      '',
      _formatControlLine(
        title: 'Громкость',
        percent: snapshot.volumePercent,
        segments: snapshot.volumeSegment,
        totalSegments: 17,
        filled: '🔵',
        error: snapshot.volumeError,
      ),
      if (snapshot.volumeMuted == true) '🔇 Звук выключен',
      '',
      if (telemetry.weather != null)
        _formatWeather(telemetry.weather!)
      else
        '🌦 Погода: ${_escapeHtml(telemetry.weatherError ?? 'недоступна')}',
      '🔋 Батарея: ${_escapeHtml(telemetry.battery)}',
      if (telemetry.track != null)
        _formatTrack(telemetry.track!)
      else
        '🎵 ${_escapeHtml(telemetry.trackStatus)}',
      '📶 Интернет: ${telemetry.speedMbps == null ? 'нажми «Тест скорости»' : '${telemetry.speedMbps!.toStringAsFixed(1)} Мбит/с'}',
    ];
    if (now.month == 1 && now.day == 1) {
      lines.insert(0, '🎉 С Новым годом!');
    } else if (now.month == 12 || now.month <= 2) {
      lines.insert(0, '❄️');
    }
    if (notice != null) lines.add('\n${_escapeHtml(notice)}');
    lines.add('\nВыбери действие ниже.');
    return lines.join('\n');
  }

  String _formatControlLine({
    required String title,
    required int? percent,
    required int? segments,
    required int totalSegments,
    required String filled,
    required String? error,
  }) {
    if (percent == null || segments == null) {
      final reason = error == null ? 'недоступно' : 'ошибка: $error';
      return '$title: ${_escapeHtml(reason)}';
    }
    final active = segments.clamp(0, totalSegments);
    final bar = List<String>.generate(
      totalSegments,
      (index) => index < active ? filled : '⚪',
    ).join();
    return '$title: $bar $percent% ($active/$totalSegments)';
  }

  String _formatDateTime(DateTime value) {
    String twoDigits(int number) => number.toString().padLeft(2, '0');
    return '${twoDigits(value.day)}.${twoDigits(value.month)}.${value.year} '
        '${twoDigits(value.hour)}:${twoDigits(value.minute)}';
  }

  String get _hostDisplayName {
    final id = hostDeviceId;
    if (id != null) {
      for (final device in _registeredDevices()) {
        if (device['deviceId'] == id) {
          final name = device['name'];
          if (name is String && name.trim().isNotEmpty) return name.trim();
        }
      }
    }
    final hostname = Platform.localHostname.trim();
    return hostname.isEmpty ? 'Этот компьютер' : hostname;
  }

  Future<void> _renameDevice(
    String chatId,
    String idSuffix,
    String value,
  ) async {
    final name = value.replaceAll(RegExp(r'[\x00-\x1F]'), '').trim();
    if (name.isEmpty || name.length > 32) {
      await _sendMessage(
        chatId,
        'Имя должно содержать от 1 до 32 символов.',
      );
      return;
    }

    final devices = _registeredDevices();
    final matches = devices.where((device) {
      final id = device['deviceId'];
      return id is String &&
          id.toLowerCase().endsWith(idSuffix) &&
          id.length >= idSuffix.length;
    }).toList();
    if (matches.length != 1) {
      await _sendMessage(
        chatId,
        matches.isEmpty
            ? 'Устройство не найдено. Проверьте последние 8 символов ID.'
            : 'Этот короткий ID неоднозначен. Используйте уникальные последние 8 символов.',
      );
      return;
    }

    matches.single['name'] = name;
    await _preferences.setString(_devicesKey, jsonEncode(devices));
    await _sendMessage(chatId, '✅ Имя устройства изменено: $name');
    await _upsertDashboard(chatId);
  }

  String _safeMessage(Object error) {
    final message = error.toString();
    return message.startsWith('Exception: ')
        ? message.substring('Exception: '.length)
        : message;
  }

  Map<String, Object?> get _dashboardKeyboard => {
        'inline_keyboard': [
          [
            {'text': '🔄 Обновить', 'callback_data': 'dashboard:refresh'},
            {'text': '💻 Устройства', 'callback_data': 'dashboard:devices'},
          ],
          [
            {'text': '🔉 −', 'callback_data': 'volume:down'},
            {'text': '🔊 +', 'callback_data': 'volume:up'},
            {'text': '🔇 Mute', 'callback_data': 'volume:mute'},
          ],
          [
            {'text': '📶 Тест скорости', 'callback_data': 'speedtest:run'},
          ],
        ],
      };

  Map<String, Object?> get _backKeyboard => {
        'inline_keyboard': [
          [
            {'text': '⬅️ К панели', 'callback_data': 'dashboard:back'},
          ],
        ],
      };

  Future<void> _handleHttpRequest(HttpRequest request) async {
    try {
      if (!_isPrivateRemoteAddress(request.connectionInfo?.remoteAddress)) {
        await _writeResponse(request.response, 403, {
          'error': 'Доступ разрешён только из локальной сети.',
        });
        return;
      }
      if (!_allowRequest(request.connectionInfo!.remoteAddress.address)) {
        await _writeResponse(request.response, 429, {
          'error': 'Слишком много запросов. Подождите минуту.',
        });
        return;
      }

      final path = request.uri.path;
      if (request.method == 'POST' && path == '/v1/pair/start') {
        await _handlePairStart(request);
      } else if (request.method == 'GET' && path == '/v1/pair/status') {
        await _handlePairStatus(request);
      } else {
        await _writeResponse(request.response, 404, {
          'error': 'Неизвестный адрес шлюза.',
        });
      }
    } on Object {
      try {
        await _writeResponse(request.response, 500, {
          'error': 'Внутренняя ошибка шлюза.',
        });
      } on Object {
        await request.response.close();
      }
    }
  }

  Future<void> _handlePairStart(HttpRequest request) async {
    final now = DateTime.now();
    _pending.removeWhere((_, pairing) => !pairing.expiresAt.isAfter(now));
    if (request.contentLength < 0) {
      await _writeResponse(request.response, 411, {
        'error': 'Не указан размер запроса.',
      });
      return;
    }
    if (request.contentLength > 4096) {
      await _writeResponse(request.response, 413, {
        'error': 'Слишком большой запрос.',
      });
      return;
    }

    final builder = BytesBuilder();
    var length = 0;
    await for (final chunk in request) {
      length += chunk.length;
      if (length > 4096) {
        await _writeResponse(request.response, 413, {
          'error': 'Слишком большой запрос.',
        });
        return;
      }
      builder.add(chunk);
    }

    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(builder.takeBytes()));
    } on FormatException {
      await _writeResponse(request.response, 400, {
        'error': 'Некорректный JSON запроса.',
      });
      return;
    }
    if (decoded is! Map<String, dynamic>) {
      await _writeResponse(request.response, 400, {
        'error': 'Некорректные данные устройства.',
      });
      return;
    }
    final deviceId = decoded['deviceId'];
    final name = decoded['deviceName'];
    final platform = decoded['platform'];
    if (deviceId is! String ||
        !RegExp(r'^[A-Fa-f0-9]{32}$').hasMatch(deviceId) ||
        name is! String ||
        name.trim().isEmpty ||
        name.length > 64 ||
        platform is! String ||
        !{'macOS', 'Windows'}.contains(platform)) {
      await _writeResponse(request.response, 400, {
        'error': 'Некорректные данные устройства.',
      });
      return;
    }
    final normalizedName = name.replaceAll(RegExp(r'[\x00-\x1F]'), '').trim();
    if (normalizedName.isEmpty) {
      await _writeResponse(request.response, 400, {
        'error': 'Имя устройства не может быть пустым.',
      });
      return;
    }
    final devices = _registeredDevices();
    if (devices.any((device) => device['deviceId'] == deviceId.toLowerCase())) {
      await _writeResponse(request.response, 409, {
        'error': 'Это устройство уже привязано.',
      });
      return;
    }

    final code = _newCode();
    final expiresAt = DateTime.now().toUtc().add(const Duration(minutes: 5));
    _pending[deviceId.toLowerCase()] = _PendingPairing(
      deviceId: deviceId.toLowerCase(),
      deviceName: normalizedName,
      platform: platform,
      codeHash: sha256.convert(utf8.encode(code)).toString(),
      expiresAt: expiresAt,
    );
    await _writeResponse(request.response, 200, {
      'code': code,
      'expiresAt': expiresAt.toIso8601String(),
    });
  }

  Future<void> _handlePairStatus(HttpRequest request) async {
    final deviceId = request.uri.queryParameters['deviceId'];
    if (deviceId == null || !RegExp(r'^[A-Fa-f0-9]{32}$').hasMatch(deviceId)) {
      await _writeResponse(request.response, 400, {
        'error': 'Некорректный идентификатор устройства.',
      });
      return;
    }
    final canonicalId = deviceId.toLowerCase();
    if (_registeredDevices()
        .any((device) => device['deviceId'] == canonicalId)) {
      await _writeResponse(request.response, 200, {'state': 'paired'});
      return;
    }
    final pending = _pending[canonicalId];
    if (pending != null && pending.expiresAt.isAfter(DateTime.now())) {
      await _writeResponse(request.response, 200, {'state': 'pending'});
      return;
    }
    if (pending != null) _pending.remove(canonicalId);
    await _writeResponse(request.response, 200, {'state': 'expired'});
  }

  Future<void> _writeResponse(
    HttpResponse response,
    int status,
    Map<String, Object?> payload,
  ) async {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(payload));
    await response.close();
  }

  bool _allowRequest(String address) {
    final now = DateTime.now();
    final cutoff = now.subtract(const Duration(minutes: 1));
    _requestTimes.removeWhere(
      (_, times) => times.every((time) => !time.isAfter(cutoff)),
    );
    final recent = (_requestTimes[address] ?? [])
        .where((time) => time.isAfter(cutoff))
        .toList();
    if (recent.length >= 30) return false;
    recent.add(now);
    _requestTimes[address] = recent;
    return true;
  }

  List<Map<String, dynamic>> _registeredDevices() {
    final raw = _preferences.getString(_devicesKey);
    if (raw == null) return [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) {
      throw const FormatException('Реестр устройств повреждён.');
    }
    return decoded
        .whereType<Map<String, dynamic>>()
        .map((device) => Map<String, dynamic>.from(device))
        .toList();
  }

  String _devicesSummary() {
    final devices = _registeredDevices();
    if (devices.isEmpty) {
      return 'Пока нет привязанных устройств. Запустите привязку в приложении '
          'и отправьте боту /pair КОД.';
    }
    final lines = <String>['💻 Сопряжённые устройства:'];
    for (final device in devices.take(30)) {
      final id = device['deviceId'] as String? ?? '';
      final suffix = id.length > 8 ? id.substring(id.length - 8) : id;
      lines.add('• ${device['name']} (${device['platform']}) · $suffix');
    }
    if (devices.length > 30) {
      lines.add('Показаны первые 30 из ${devices.length} устройств.');
    }
    lines.add('\nПереименовать: /rename ПОСЛЕДНИЕ8СИМВОЛОВ Новое имя');
    return lines.join('\n');
  }

  Future<Object?> _sendMessage(
    String chatId,
    String text, {
    Map<String, Object?>? replyMarkup,
    String? parseMode,
  }) async {
    return _api!.invoke('sendMessage', {
      'chat_id': chatId,
      'text': text,
      if (replyMarkup != null) 'reply_markup': replyMarkup,
      if (parseMode != null) 'parse_mode': parseMode,
    });
  }

  Future<void> _answerCallback(String callbackId, String text) async {
    await _api!.invoke('answerCallbackQuery', {
      'callback_query_id': callbackId,
      'text': text,
    });
  }

  String _newCode() {
    final random = Random.secure();
    final bytes = List<int>.generate(6, (_) => random.nextInt(256));
    return bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join()
        .toUpperCase();
  }

  void _publishError(Object? error) {
    _lastError = error?.toString();
    if (!_statusController.isClosed) _statusController.add(_lastError);
  }

  bool _isPrivateRemoteAddress(InternetAddress? address) {
    if (address == null) return false;
    if (address.isLoopback || address.isLinkLocal) return true;
    final bytes = address.rawAddress;
    if (address.type == InternetAddressType.IPv4) {
      return bytes[0] == 10 ||
          (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
          (bytes[0] == 192 && bytes[1] == 168) ||
          (bytes[0] == 169 && bytes[1] == 254);
    }
    return bytes[0] == 0xfc || bytes[0] == 0xfd;
  }

  bool _isPrivateLanAddress(InternetAddress address) =>
      _isPrivateRemoteAddress(address);
}

class _PendingPairing {
  _PendingPairing({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.codeHash,
    required this.expiresAt,
  });

  final String deviceId;
  final String deviceName;
  final String platform;
  final String codeHash;
  final DateTime expiresAt;
  String? claimedByUserId;
  DateTime? claimedAt;
}
