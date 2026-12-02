import { DurableObject } from 'cloudflare:workers';

const DEVICE_ID = /^[a-f0-9]{32}$/;
const PAIR_CODE = /^[A-Z0-9]{10}$/;
const MAX_DEVICES = 12;
const PAIRING_TTL_MS = 10 * 60 * 1000;
const COMMAND_TIMEOUT_MS = 30 * 1000;
const MAX_PAIRING_REQUESTS_PER_HOUR = 6;
const MAX_PAIR_CLAIMS_PER_HOUR = 10;
const HOLIDAY_TIME_ZONE = 'Europe/Berlin';
const HOLIDAY_CRON_ACTIONS = new Map([
  ['0 23 30 12 *', 'activate'],
  ['0 23 31 12 *', 'greeting'],
  ['0 23 14 1 *', 'deactivate'],
]);
const KEYBOARD_ACTIONS = new Map([
  ['📊 Статус', 'status'],
  ['🌙 Сон', 'sleep'],
  ['🔒 Заблокировать', 'lock'],
  ['⏻ Выключить', 'shutdown'],
  ['🔄 Перезагрузить', 'restart'],
  ['⏱ Таймер', 'timer'],
  ['✖️ Отменить таймер', 'cancel'],
  ['🌅 Разбудить', 'wake'],
  ['🔉 −2%', 'volume_down'],
  ['🔊 +2%', 'volume_up'],
  ['🎚 Громкость', 'volume_status'],
  ['🔢 Задать %', 'volume_set'],
  ['🔇 Звук', 'volume_mute'],
  ['⏮ Назад', 'media_previous'],
  ['⏭ Вперёд', 'media_next'],
  ['⏮ Предыдущий трек', 'media_previous'],
  ['⏭ Следующий трек', 'media_next'],
  ['🔢 Своя громкость', 'volume_set'],
  ['🔇 Вкл/выкл звук', 'volume_mute'],
  ['⏯ Плей/пауза', 'media_play_pause'],
  ['📶 Тест скорости', 'speed_test'],
  ['❔ Подсказка', 'help'],
]);
const HOLIDAY_LABELS = new Map([
  ['📊 Статус', '🎄 Статус'],
  ['🌙 Сон', '🌙 Сон ❄️'],
  ['🔒 Заблокировать', '🔒 Заблокировать 🎀'],
  ['⏻ Выключить', '⏻ Выключить 🎁'],
  ['🔄 Перезагрузить', '🔄 Перезагрузить ✨'],
  ['⏱ Таймер', '⏱ Таймер ❄️'],
  ['✖️ Отменить таймер', '✖️ Отменить таймер 🎀'],
  ['🔉 −2%', '🔉 −2% 🎶'],
  ['🔊 +2%', '🔊 +2% 🎶'],
  ['🎚 Громкость', '🎚 Громкость 🎶'],
  ['🔢 Задать %', '🔢 Задать % 🎶'],
  ['🔇 Звук', '🔇 Звук 🎶'],
  ['⏮ Назад', '⏮ Назад 🎶'],
  ['⏭ Вперёд', '⏭ Вперёд 🎶'],
  ['⏯ Плей/пауза', '⏯ Плей/пауза 🎶'],
  ['📶 Тест скорости', '📶 Тест скорости ❄️'],
]);
const HOLIDAY_KEYBOARD_ACTIONS = new Map(
  [...HOLIDAY_LABELS].flatMap(([label, holidayLabel]) => {
    const action = KEYBOARD_ACTIONS.get(label);
    return action ? [[holidayLabel, action]] : [];
  }),
);
const LEGACY_HOLIDAY_KEYBOARD_ACTIONS = new Map([
  ['🌅 Разбудить 🌟', 'wake'],
  ['🔢 Своя громкость 🎶', 'volume_set'],
  ['🔇 Вкл/выкл звук 🎶', 'volume_mute'],
  ['❔ Подсказка 🎁', 'help'],
  ['⏮ Предыдущий трек 🎶', 'media_previous'],
  ['⏭ Следующий трек 🎶', 'media_next'],
]);
const DEVICE_BUTTON = /^(?:✅ )?💻 .+ \[([a-f0-9]{12})\] (?:🟢|⚪)$/u;

export function createMainKeyboard(holiday = false) {
  const keyboard = [
    [{ text: '📊 Статус' }, { text: '📱 Устройства' }],
    [{ text: '🌙 Сон' }, { text: '🔒 Заблокировать' }],
    [{ text: '⏻ Выключить' }, { text: '🔄 Перезагрузить' }],
    [{ text: '⏱ Таймер' }, { text: '✖️ Отменить таймер' }],
    [{ text: '⏮ Назад' }, { text: '⏯ Плей/пауза' }, { text: '⏭ Вперёд' }],
    [{ text: '🔉 −2%' }, { text: '🔊 +2%' }, { text: '🎚 Громкость' }],
    [{ text: '🔢 Задать %' }, { text: '🔇 Звук' }],
    [{ text: '📶 Тест скорости' }],
  ];
  return {
    keyboard: holiday
      ? keyboard.map((row) => row.map(({ text }) => ({
          text: HOLIDAY_LABELS.get(text) ?? text,
        })))
      : keyboard,
    resize_keyboard: true,
    is_persistent: true,
    input_field_placeholder: 'Выберите действие',
  };
}

export function getKeyboardAction(text) {
  return KEYBOARD_ACTIONS.get(text)
    ?? HOLIDAY_KEYBOARD_ACTIONS.get(text)
    ?? LEGACY_HOLIDAY_KEYBOARD_ACTIONS.get(text)
    ?? null;
}

export function getNewYearGreetingYear(scheduledTime) {
  const parts = new Intl.DateTimeFormat('en', {
    timeZone: HOLIDAY_TIME_ZONE,
    year: 'numeric',
  }).formatToParts(new Date(scheduledTime));
  return Number(parts.find((part) => part.type === 'year')?.value);
}

export function isHolidayDate(timestamp) {
  const parts = new Intl.DateTimeFormat('en', {
    timeZone: HOLIDAY_TIME_ZONE,
    month: 'numeric',
    day: 'numeric',
  }).formatToParts(new Date(timestamp));
  const month = Number(parts.find((part) => part.type === 'month')?.value);
  const day = Number(parts.find((part) => part.type === 'day')?.value);
  return (month === 12 && day === 31) || (month === 1 && day <= 14);
}

export function isUneditableTelegramMessageError(error) {
  const message = error instanceof Error ? error.message.toLowerCase() : '';
  return [
    'message to edit not found',
    "message can't be edited",
    'message can not be edited',
  ].some((reason) => message.includes(reason));
}
const ALLOWED_ACTIONS = new Set([
  'status',
  'sleep',
  'lock',
  'shutdown',
  'restart',
  'wake',
  'timer',
  'cancel',
  'volume_up',
  'volume_down',
  'volume_set',
  'volume_status',
  'volume_mute',
  'media_play_pause',
  'media_previous',
  'media_next',
  'speed_test',
]);

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === '/health' && request.method === 'GET') {
      return Response.json({ status: 'ok' });
    }
    if (url.pathname !== '/telegram/webhook') {
      if (
        url.pathname !== '/v1/pair/start' &&
        url.pathname !== '/v1/device/connect' &&
        url.pathname !== '/admin/setup-webhook'
      ) {
        return new Response('Not found', { status: 404 });
      }
    }

    const household = env.HOUSEHOLD.get(env.HOUSEHOLD.idFromName('primary'));
    return household.fetch(request);
  },
  async scheduled(controller, env) {
    const action = HOLIDAY_CRON_ACTIONS.get(controller.cron);
    if (!action) return;
    const household = env.HOUSEHOLD.get(env.HOUSEHOLD.idFromName('primary'));
    const response = await household.fetch(
      new Request(`https://relay.internal/internal/seasonal/${action}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ scheduledTime: controller.scheduledTime }),
      }),
    );
    if (!response.ok) {
      throw new Error(`Holiday task failed (${response.status}): ${await response.text()}`);
    }
  },
};

export class Household extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS devices (
        device_id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        platform TEXT NOT NULL,
        token_hash TEXT NOT NULL,
        state TEXT NOT NULL,
        online INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS pairings (
        code TEXT PRIMARY KEY,
        device_id TEXT NOT NULL,
        expires_at INTEGER NOT NULL,
        claimed_by TEXT
      );
      CREATE TABLE IF NOT EXISTS rate_limits (
        source TEXT PRIMARY KEY,
        window_start INTEGER NOT NULL,
        count INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS pending_commands (
        request_id TEXT PRIMARY KEY,
        device_id TEXT NOT NULL,
        chat_id TEXT NOT NULL,
        message_id INTEGER NOT NULL,
        created_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS processed_updates (
        update_id INTEGER PRIMARY KEY,
        processed_at INTEGER NOT NULL
      );
    `);
    this.connections = new Map();
    for (const socket of this.ctx.getWebSockets()) {
      const attachment = socket.deserializeAttachment();
      if (attachment?.deviceId) this.connections.set(attachment.deviceId, socket);
    }
  }

  async fetch(request) {
    const url = new URL(request.url);
    const seasonalAction = /^\/internal\/seasonal\/(activate|greeting|deactivate)$/.exec(
      url.pathname,
    );
    if (seasonalAction && request.method === 'POST') {
      return this.handleSeasonalAction(seasonalAction[1], request);
    }
    if (url.pathname === '/telegram/webhook' && request.method === 'POST') {
      if (!this.isWebhookAuthorized(request)) {
        return new Response('Unauthorized', { status: 401 });
      }
      const update = await request.json();
      const updateId = update.update_id;
      if (!Number.isInteger(updateId)) {
        return new Response('Invalid update.', { status: 400 });
      }
      if (this.sqlOne('SELECT update_id FROM processed_updates WHERE update_id = ?', updateId)) {
        return new Response('ok');
      }
      await this.processTelegramUpdate(update);
      this.ctx.storage.sql.exec(
        'INSERT OR IGNORE INTO processed_updates (update_id, processed_at) VALUES (?, ?)',
        updateId,
        Date.now(),
      );
      return new Response('ok');
    }
    if (url.pathname === '/admin/setup-webhook' && request.method === 'POST') {
      const supplied = request.headers.get('Authorization') ?? '';
      const setupKey = this.env.SETUP_KEY ?? '';
      if (!setupKey || !constantTimeEqual(supplied, `Bearer ${setupKey}`)) {
        return new Response('Unauthorized', { status: 401 });
      }
      if (!this.env.WEBHOOK_SECRET) {
        return Response.json({ error: 'WEBHOOK_SECRET is not configured.' }, { status: 500 });
      }
      const result = await this.telegram('setWebhook', {
        url: `${url.origin}/telegram/webhook`,
        secret_token: this.env.WEBHOOK_SECRET,
        allowed_updates: ['message', 'callback_query'],
      });
      await this.telegram('deleteMyCommands', {});
      return Response.json({ configured: result === true });
    }
    if (url.pathname === '/v1/pair/start' && request.method === 'POST') {
      return this.startPairing(request);
    }
    if (url.pathname === '/v1/device/connect' && request.method === 'GET') {
      return this.connectDevice(request);
    }
    return new Response('Not found', { status: 404 });
  }

  isWebhookAuthorized(request) {
    const supplied = request.headers.get('X-Telegram-Bot-Api-Secret-Token');
    return Boolean(
      this.env.WEBHOOK_SECRET &&
        supplied &&
        constantTimeEqual(supplied, this.env.WEBHOOK_SECRET),
    );
  }

  async startPairing(request) {
    const source = request.headers.get('CF-Connecting-IP') ?? 'unknown';
    if (!this.takeRateLimit(source)) {
      return Response.json({ error: 'Too many pairing requests.' }, { status: 429 });
    }
    let body;
    try {
      body = await request.json();
    } catch {
      return Response.json({ error: 'Invalid JSON.' }, { status: 400 });
    }
    const deviceId = String(body.deviceId ?? '').toLowerCase();
    const name = sanitizeName(body.name);
    const platform = body.platform;
    if (!DEVICE_ID.test(deviceId) || !name || !['macOS', 'Windows'].includes(platform)) {
      return Response.json({ error: 'Invalid device details.' }, { status: 400 });
    }
    const existing = this.sqlOne(
      'SELECT state FROM devices WHERE device_id = ?',
      deviceId,
    );
    if (existing?.state === 'approved') {
      return Response.json({ error: 'Device is already paired.' }, { status: 409 });
    }
    if (!existing && this.sqlOne('SELECT COUNT(*) AS count FROM devices').count >= MAX_DEVICES) {
      return Response.json({ error: 'Device limit reached.' }, { status: 409 });
    }

    const token = randomToken();
    const code = await this.uniquePairCode();
    const now = Date.now();
    this.ctx.storage.sql.exec(
      `INSERT INTO devices (device_id, name, platform, token_hash, state, online, created_at)
       VALUES (?, ?, ?, ?, 'pending', 0, ?)
       ON CONFLICT(device_id) DO UPDATE SET
         name = excluded.name,
         platform = excluded.platform,
         token_hash = excluded.token_hash,
         state = 'pending',
         online = 0`,
      deviceId,
      name,
      platform,
      await sha256(token),
      now,
    );
    this.ctx.storage.sql.exec(
      'DELETE FROM pairings WHERE device_id = ?',
      deviceId,
    );
    this.ctx.storage.sql.exec(
      'INSERT INTO pairings (code, device_id, expires_at) VALUES (?, ?, ?)',
      code,
      deviceId,
      now + PAIRING_TTL_MS,
    );
    return Response.json({
      deviceId,
      code,
      deviceToken: token,
      expiresInSeconds: PAIRING_TTL_MS / 1000,
    });
  }

  takeRateLimit(source, limit = MAX_PAIRING_REQUESTS_PER_HOUR) {
    const now = Date.now();
    const row = this.sqlOne('SELECT window_start, count FROM rate_limits WHERE source = ?', source);
    if (!row || now - row.window_start >= 60 * 60 * 1000) {
      this.ctx.storage.sql.exec(
        `INSERT INTO rate_limits (source, window_start, count) VALUES (?, ?, 1)
         ON CONFLICT(source) DO UPDATE SET window_start = excluded.window_start, count = 1`,
        source,
        now,
      );
      return true;
    }
    if (row.count >= limit) return false;
    this.ctx.storage.sql.exec(
      'UPDATE rate_limits SET count = count + 1 WHERE source = ?',
      source,
    );
    return true;
  }

  async uniquePairCode() {
    for (let attempt = 0; attempt < 8; attempt++) {
      const code = randomCode();
      if (!this.sqlOne('SELECT code FROM pairings WHERE code = ?', code)) return code;
    }
    throw new Error('Unable to allocate a pairing code.');
  }

  async connectDevice(request) {
    if (request.headers.get('Upgrade')?.toLowerCase() !== 'websocket') {
      return new Response('WebSocket upgrade required.', { status: 426 });
    }
    const deviceId = new URL(request.url).searchParams.get('deviceId')?.toLowerCase() ?? '';
    const authorization = request.headers.get('Authorization') ?? '';
    const token = authorization.startsWith('Bearer ') ? authorization.slice(7) : '';
    if (!DEVICE_ID.test(deviceId) || token.length < 40) {
      return new Response('Unauthorized', { status: 401 });
    }
    const device = this.sqlOne(
      'SELECT token_hash, state FROM devices WHERE device_id = ?',
      deviceId,
    );
    if (
      !device ||
      device.state !== 'approved' ||
      !constantTimeEqual(await sha256(token), device.token_hash)
    ) {
      return new Response('Unauthorized', { status: 401 });
    }

    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    this.ctx.acceptWebSocket(server);
    server.serializeAttachment({ deviceId });
    this.connections.set(deviceId, server);
    this.ctx.storage.sql.exec(
      'UPDATE devices SET online = 1 WHERE device_id = ?',
      deviceId,
    );
    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(socket, message) {
    const attachment = socket.deserializeAttachment();
    if (!attachment?.deviceId || typeof message !== 'string' || message.length > 32_000) {
      socket.close(1008, 'Invalid message');
      return;
    }
    let payload;
    try {
      payload = JSON.parse(message);
    } catch {
      socket.close(1008, 'Invalid JSON');
      return;
    }
    if (payload.type !== 'response' || typeof payload.id !== 'string') {
      socket.close(1008, 'Unsupported message');
      return;
    }
    const pending = this.sqlOne(
      'SELECT chat_id, message_id, device_id FROM pending_commands WHERE request_id = ?',
      payload.id,
    );
    if (!pending || pending.device_id !== attachment.deviceId) return;
    this.ctx.storage.sql.exec(
      'DELETE FROM pending_commands WHERE request_id = ?',
      payload.id,
    );
    await this.scheduleCommandTimeout();
    const resultText = sanitizeMessage(payload.text);
    await this.upsertDashboard(
      pending.chat_id,
      resultText || (payload.ok ? '✅ Готово.' : '⚠️ Команда не выполнена.'),
      null,
      pending.message_id,
    );
  }

  async webSocketClose(socket, code, reason) {
    const deviceId = socket.deserializeAttachment()?.deviceId;
    if (deviceId && this.connections.get(deviceId) === socket) {
      this.connections.delete(deviceId);
      this.ctx.storage.sql.exec(
        'UPDATE devices SET online = 0 WHERE device_id = ?',
        deviceId,
      );
    }

    if (code >= 1000 && code < 5000 && ![1004, 1005, 1006, 1015].includes(code)) {
      socket.close(code, reason);
    } else {
      socket.close();
    }
  }

  async alarm() {
    const expired = this.rows(
      'SELECT request_id, chat_id, message_id FROM pending_commands WHERE created_at <= ?',
      Date.now() - COMMAND_TIMEOUT_MS,
    );
    for (const command of expired) {
      this.ctx.storage.sql.exec(
        'DELETE FROM pending_commands WHERE request_id = ?',
        command.request_id,
      );
      await this.upsertDashboard(
        command.chat_id,
        '⚠️ Компьютер не ответил вовремя.',
        null,
        command.message_id,
      );
    }
    await this.scheduleCommandTimeout();
  }

  async processTelegramUpdate(update) {
    const callback = update.callback_query;
    if (callback) {
      await this.processCallback(callback);
      return;
    }
    const message = update.message;
    const chat = message?.chat;
    const from = message?.from;
    if (
      !chat ||
      !from ||
      chat.type !== 'private' ||
      String(chat.id) !== String(from.id) ||
      typeof message.text !== 'string'
    ) {
      return;
    }
    const chatId = String(chat.id);
    const text = message.text.trim();
    const command = text.split(/\s+/, 1)[0].split('@', 1)[0].toLowerCase();
    const argument = text.slice(command.length).trim();
    const keyboardAction = getKeyboardAction(text);
    console.info('Telegram private message received', {
      command: command.startsWith('/') ? command : null,
      keyboardAction,
      owner: this.isOwner(chatId),
    });
    if (command === '/pair' && PAIR_CODE.test(argument.toUpperCase())) {
      await this.claimPairing(chatId, argument.toUpperCase());
      return;
    }
    if (!this.isOwner(chatId)) {
      if (command === '/start') {
        await this.sendMessage(chatId, 'Введите код привязки, полученный в приложении: /pair КОД');
      }
      return;
    }
    await this.sendPendingNewYearGreeting(chatId);
    if (text === '📱 Устройства' || command === '/devices') {
      await this.upsertDashboard(
        chatId,
        'Выберите устройство:',
        await this.deviceKeyboard(),
      );
      return;
    }
    if (text === '⬅️ Главное меню') {
      await this.upsertDashboard(
        chatId,
        this.dashboardTitle(),
        await this.mainKeyboard(chatId),
      );
      return;
    }
    const deviceButton = DEVICE_BUTTON.exec(text);
    if (deviceButton) {
      const matches = this.rows(
        `SELECT device_id, name FROM devices
         WHERE state = 'approved' AND substr(device_id, -12) = ?`,
        deviceButton[1],
      );
      if (matches.length === 1) {
        this.setSetting('selected_device', matches[0].device_id);
        await this.upsertDashboard(
          chatId,
          `Выбрано устройство: ${matches[0].name}`,
          await this.mainKeyboard(chatId),
        );
      } else {
        await this.upsertDashboard(
          chatId,
          'Не удалось однозначно определить устройство. Выберите его ещё раз.',
          await this.deviceKeyboard(),
        );
      }
      return;
    }
    if (keyboardAction) {
      await this.handleKeyboardAction(chatId, keyboardAction);
      return;
    }
    switch (command) {
      case '/start':
      case '/menu':
      case '/help':
        await this.upsertDashboard(
          chatId,
          this.dashboardTitle(),
          await this.mainKeyboard(chatId),
        );
        break;
      case '/devices':
        await this.upsertDashboard(chatId, 'Выберите устройство:', await this.deviceKeyboard());
        break;
      case '/status':
      case '/volume_status':
        await this.sendCommand(chatId, this.dashboardMessageId(chatId), 'status');
        break;
      case '/volume_up':
        await this.sendCommand(chatId, this.dashboardMessageId(chatId), 'volume_up');
        break;
      case '/volume_down':
        await this.sendCommand(chatId, this.dashboardMessageId(chatId), 'volume_down');
        break;
      case '/volume':
        this.setSetting(`volume_prompt:${chatId}`, String(Date.now() + 10 * 60 * 1000));
        await this.upsertDashboard(chatId, 'Введите громкость от 0 до 100:');
        break;
      case '/shutdown':
      case '/restart':
      case '/timer':
      case '/cancel':
        await this.upsertDashboard(
          chatId,
          '⛔ Выключение, перезагрузка и таймер пока отключены до внедрения обязательной установки обновлений.',
        );
        break;
      default:
        if (/^(?:100|[1-9]?\d)$/.test(text)) {
          const expiresAt = Number(this.getSetting(`volume_prompt:${chatId}`));
          if (expiresAt >= Date.now()) {
            this.setSetting(`volume_prompt:${chatId}`, '');
            await this.sendCommand(chatId, this.dashboardMessageId(chatId), 'volume_set', {
              value: Number(text),
            });
          }
        }
    }
  }

  async handleKeyboardAction(chatId, action) {
    if (action === 'help') {
        await this.upsertDashboard(
          chatId,
          'Используйте кнопки клавиатуры для управления устройством.',
        );
        return;
    }
    if (action === 'volume_set') {
        this.setSetting(`volume_prompt:${chatId}`, String(Date.now() + 10 * 60 * 1000));
        await this.upsertDashboard(chatId, 'Введите громкость от 0 до 100:');
        return;
    }
    if (['shutdown', 'restart', 'timer', 'cancel'].includes(action)) {
        await this.upsertDashboard(
          chatId,
          '⛔ Выключение, перезагрузка и таймер пока отключены до внедрения обязательной установки обновлений.',
        );
        return;
    }
    await this.sendCommand(chatId, this.dashboardMessageId(chatId), action);
  }

  async claimPairing(chatId, code) {
    if (!this.takeRateLimit(`pair-claim:${chatId}`, MAX_PAIR_CLAIMS_PER_HOUR)) {
      await this.sendMessage(
        chatId,
        'Слишком много попыток. Попробуйте позже.',
      );
      return;
    }
    const pairing = this.sqlOne(
      `SELECT p.device_id, p.expires_at, d.name, d.platform
       FROM pairings p JOIN devices d ON d.device_id = p.device_id
       WHERE p.code = ?`,
      code,
    );
    if (!pairing || pairing.expires_at < Date.now()) {
      await this.sendMessage(chatId, 'Код неверный или истёк. Запросите новый в приложении.');
      return;
    }
    this.ctx.storage.sql.exec(
      'UPDATE pairings SET claimed_by = ? WHERE code = ?',
      chatId,
      code,
    );
    await this.sendMessage(
      chatId,
      `Добавить устройство ${escapeHtml(pairing.name)} (${escapeHtml(pairing.platform)})?`,
      {
        reply_markup: {
          inline_keyboard: [[
            { text: '✅ Подтвердить', callback_data: `pair:approve:${pairing.device_id}` },
            { text: '✖️ Отклонить', callback_data: `pair:reject:${pairing.device_id}` },
          ]],
        },
      },
    );
  }

  async processCallback(callback) {
    const chatId = String(callback.message?.chat?.id ?? '');
    if (
      !chatId ||
      callback.message?.chat?.type !== 'private' ||
      String(callback.from?.id) !== chatId
    ) {
      await this.telegram('answerCallbackQuery', {
        callback_query_id: callback.id,
        text: 'Доступ запрещён.',
        show_alert: true,
      });
      return;
    }
    const data = String(callback.data ?? '');
    const pairingMatch = /^pair:(approve|reject):([a-f0-9]{32})$/.exec(data);
    if (pairingMatch) {
      await this.finishPairing(callback, chatId, pairingMatch[1], pairingMatch[2]);
      return;
    }
    if (!this.isOwner(chatId)) {
      await this.telegram('answerCallbackQuery', {
        callback_query_id: callback.id,
        text: 'Доступ только владельцу.',
        show_alert: true,
      });
      return;
    }
    const selectMatch = /^device:([a-f0-9]{32})$/.exec(data);
    if (selectMatch) {
      const device = this.sqlOne(
        'SELECT device_id FROM devices WHERE device_id = ? AND state = ?',
        selectMatch[1],
        'approved',
      );
      if (device) {
        this.setSetting('selected_device', device.device_id);
        await this.telegram('answerCallbackQuery', {
          callback_query_id: callback.id,
          text: 'Устройство выбрано.',
        });
        await this.upsertDashboard(
          chatId,
          this.dashboardTitle(),
          await this.mainKeyboard(chatId),
          callback.message.message_id,
        );
      }
      return;
    }
    if (data === 'devices') {
      await this.telegram('answerCallbackQuery', { callback_query_id: callback.id });
      await this.upsertDashboard(
        chatId,
        'Выберите устройство:',
        await this.deviceKeyboard(),
        callback.message.message_id,
      );
      return;
    }
    if (data === 'menu' || data === 'help') {
      await this.telegram('answerCallbackQuery', { callback_query_id: callback.id });
      await this.upsertDashboard(
        chatId,
        this.dashboardTitle(),
        await this.mainKeyboard(chatId),
        callback.message.message_id,
      );
      return;
    }
    if (data === 'action:volume_set') {
      this.setSetting(`volume_prompt:${chatId}`, String(Date.now() + 10 * 60 * 1000));
      await this.telegram('answerCallbackQuery', { callback_query_id: callback.id });
      await this.upsertDashboard(
        chatId,
        'Введите громкость от 0 до 100:',
        await this.mainKeyboard(chatId),
        callback.message.message_id,
      );
      return;
    }
    const action = data.startsWith('action:') ? data.slice(7) : '';
    if (!ALLOWED_ACTIONS.has(action)) {
      await this.telegram('answerCallbackQuery', {
        callback_query_id: callback.id,
        text: 'Неизвестная команда.',
      });
      return;
    }
    if (action === 'shutdown' || action === 'restart') {
      await this.telegram('answerCallbackQuery', {
        callback_query_id: callback.id,
        text: 'Недоступно: сначала нужен безопасный сценарий установки обновлений.',
        show_alert: true,
      });
      await this.upsertDashboard(
        chatId,
        this.dashboardTitle(),
        await this.mainKeyboard(chatId),
        callback.message.message_id,
      );
      return;
    }
    if (action === 'timer') {
      await this.telegram('answerCallbackQuery', {
        callback_query_id: callback.id,
        text: 'Таймер выключения появится вместе с безопасной установкой обновлений.',
        show_alert: true,
      });
      await this.upsertDashboard(
        chatId,
        this.dashboardTitle(),
        await this.mainKeyboard(chatId),
        callback.message.message_id,
      );
      return;
    }
    await this.telegram('answerCallbackQuery', { callback_query_id: callback.id });
    const dashboard = await this.upsertDashboard(
      chatId,
      this.dashboardTitle(),
      await this.mainKeyboard(chatId),
      callback.message.message_id,
    );
    await this.sendCommand(chatId, dashboard?.message_id, action);
  }

  async finishPairing(callback, chatId, action, deviceId) {
    const device = this.sqlOne(
      `SELECT d.name FROM devices d
       JOIN pairings p ON p.device_id = d.device_id
       WHERE d.device_id = ? AND d.state = 'pending' AND p.claimed_by = ? AND p.expires_at >= ?`,
      deviceId,
      chatId,
      Date.now(),
    );
    if (!device) {
      await this.telegram('answerCallbackQuery', {
        callback_query_id: callback.id,
        text: 'Запрос истёк или больше недоступен.',
      });
      return;
    }
    if (action === 'reject') {
      this.ctx.storage.sql.exec('DELETE FROM devices WHERE device_id = ?', deviceId);
      this.ctx.storage.sql.exec('DELETE FROM pairings WHERE device_id = ?', deviceId);
      await this.telegram('answerCallbackQuery', {
        callback_query_id: callback.id,
        text: 'Отклонено.',
      });
      await this.editMessage(chatId, callback.message.message_id, 'Запрос привязки отклонён.');
      return;
    }
    const currentOwner = this.getSetting('owner_chat_id');
    if (currentOwner && currentOwner !== chatId) {
      await this.telegram('answerCallbackQuery', {
        callback_query_id: callback.id,
        text: 'Уже привязано к другому владельцу.',
        show_alert: true,
      });
      return;
    }
    this.setSetting('owner_chat_id', chatId);
    await this.sendPendingNewYearGreeting(chatId);
    this.ctx.storage.sql.exec(
      "UPDATE devices SET state = 'approved' WHERE device_id = ?",
      deviceId,
    );
    this.ctx.storage.sql.exec('DELETE FROM pairings WHERE device_id = ?', deviceId);
    await this.telegram('answerCallbackQuery', {
      callback_query_id: callback.id,
      text: 'Устройство добавлено.',
    });
    if (!this.getSetting('selected_device')) {
      this.setSetting('selected_device', deviceId);
    }
    this.setSetting(`dashboard_message_id:${chatId}`, String(callback.message.message_id));
    await this.upsertDashboard(
      chatId,
      'Устройство добавлено.',
      await this.mainKeyboard(chatId),
      callback.message.message_id,
    );
  }

  async sendCommand(chatId, messageId, action, payload = {}) {
    const deviceId = this.getSetting('selected_device');
    const socket = deviceId ? this.connections.get(deviceId) : null;
    if (!deviceId || !socket || socket.readyState !== WebSocket.OPEN) {
      if (messageId) {
        await this.upsertDashboard(
          chatId,
          'Устройство не выбрано или не в сети.',
          null,
          messageId,
        );
      } else {
        await this.upsertDashboard(chatId, 'Устройство не выбрано или не в сети.');
      }
      return;
    }
    if (messageId == null) {
      const sent = await this.upsertDashboard(
        chatId,
        '⏳ Выполняю…',
      );
      messageId = sent?.message_id;
    }
    if (!Number.isInteger(messageId)) {
      await this.sendMessage(chatId, 'Не удалось создать сообщение для ответа.');
      return;
    }
    const requestId = crypto.randomUUID();
    this.ctx.storage.sql.exec(
      'INSERT INTO pending_commands (request_id, device_id, chat_id, message_id, created_at) VALUES (?, ?, ?, ?, ?)',
      requestId,
      deviceId,
      chatId,
      Number(messageId),
      Date.now(),
    );
    try {
      socket.send(JSON.stringify({ type: 'command', id: requestId, action, ...payload }));
    } catch {
      this.ctx.storage.sql.exec(
        'DELETE FROM pending_commands WHERE request_id = ?',
        requestId,
      );
      await this.upsertDashboard(
        chatId,
        '⚠️ Устройство отключилось. Повторите попытку.',
        null,
        messageId,
      );
      return;
    }
    await this.scheduleCommandTimeout();
  }

  async scheduleCommandTimeout() {
    const next = this.sqlOne(
      'SELECT MIN(created_at) AS created_at FROM pending_commands',
    )?.created_at;
    if (typeof next === 'number') {
      await this.ctx.storage.setAlarm(next + COMMAND_TIMEOUT_MS);
    }
  }

  async mainKeyboard() {
    return createMainKeyboard(isHolidayDate(Date.now()));
  }

  dashboardTitle() {
    return isHolidayDate(Date.now())
      ? 'Новогоднее управление компьютерами'
      : 'Управление компьютерами';
  }

  dashboardText(text) {
    if (!isHolidayDate(Date.now()) || text.startsWith('🎄 ')) {
      return text;
    }
    return `🎄 ${text} ❄️`;
  }

  async handleSeasonalAction(action, request) {
    if (action === 'activate' || action === 'deactivate') {
      const enabled = isHolidayDate(Date.now());
      const ownerChatId = this.getSetting('owner_chat_id');
      if (ownerChatId) {
        await this.upsertDashboard(
          ownerChatId,
          this.dashboardTitle(),
          await this.mainKeyboard(),
        );
      }
      return Response.json({ status: enabled ? 'activated' : 'deactivated' });
    }

    const { scheduledTime } = await request.json();
    if (!Number.isFinite(scheduledTime)) {
      return Response.json({ error: 'Invalid scheduled time.' }, { status: 400 });
    }
    const year = getNewYearGreetingYear(scheduledTime);
    await this.sendNewYearGreeting(year);
    return Response.json({ status: 'greeting processed', year });
  }

  async sendPendingNewYearGreeting(chatId) {
    const year = Number(this.getSetting('pending_new_year_greeting'));
    if (Number.isInteger(year) && year > 0) {
      await this.sendNewYearGreeting(year, chatId);
    }
  }

  async sendNewYearGreeting(year, chatId = this.getSetting('owner_chat_id')) {
    if (this.getSetting(`new_year_greeting_sent:${year}`) === '1') return;
    if (!chatId) {
      this.setSetting('pending_new_year_greeting', String(year));
      return;
    }
    await this.sendMessage(
      chatId,
      'С Новым годом! 🎄🎉 Желаю счастья, здоровья, радости и исполнения желаний в новом году! ✨',
    );
    this.setSetting(`new_year_greeting_sent:${year}`, '1');
    this.setSetting('pending_new_year_greeting', '');
  }

  async deviceKeyboard() {
    const devices = this.rows(
      "SELECT device_id, name, online FROM devices WHERE state = 'approved' ORDER BY name",
    );
    const selected = this.getSetting('selected_device');
    const keyboard = devices.map((device) => [{
      text: `${device.device_id === selected ? '✅ ' : ''}💻 ${device.name} [${device.device_id.slice(-12)}] ${device.online ? '🟢' : '⚪'}`,
    }]);
    keyboard.push([{ text: '⬅️ Главное меню' }]);
    return {
      keyboard,
      resize_keyboard: true,
      is_persistent: true,
      input_field_placeholder: 'Выберите устройство',
    };
  }

  async editMessage(chatId, messageId, text, replyMarkup) {
    const response = await this.telegram('editMessageText', {
      chat_id: chatId,
      message_id: messageId,
      text: this.dashboardText(text),
      ...(replyMarkup ? { reply_markup: replyMarkup } : {}),
    });
    return response;
  }

  async upsertDashboard(chatId, text, replyMarkup, messageId) {
    text = this.dashboardText(text);
    const targetId = messageId ?? this.dashboardMessageId(chatId);
    if (replyMarkup) {
      const sent = await this.sendMessage(chatId, text, {
        reply_markup: replyMarkup,
      });
      if (Number.isInteger(sent?.message_id)) {
        this.setSetting(
          `dashboard_message_id:${chatId}`,
          String(sent.message_id),
        );
        if (targetId != null && targetId !== sent.message_id) {
          try {
            await this.telegram('deleteMessage', {
              chat_id: chatId,
              message_id: targetId,
            });
          } catch (error) {
            console.warn('Unable to remove the previous dashboard message.', error);
          }
        }
      }
      return sent;
    }
    if (targetId != null) {
      try {
        await this.editMessage(chatId, targetId, text);
        this.setSetting(`dashboard_message_id:${chatId}`, String(targetId));
        return { message_id: targetId };
      } catch (error) {
        const message = error instanceof Error ? error.message.toLowerCase() : '';
        if (message.includes('message is not modified')) {
          return { message_id: targetId };
        }
        if (!isUneditableTelegramMessageError(error)) throw error;
        this.setSetting(`dashboard_message_id:${chatId}`, '');
      }
    }
    const sent = await this.sendMessage(chatId, text, {
      reply_markup: await this.mainKeyboard(chatId),
    });
    if (Number.isInteger(sent?.message_id)) {
      this.setSetting(`dashboard_message_id:${chatId}`, String(sent.message_id));
    }
    return sent;
  }

  dashboardMessageId(chatId) {
    const value = Number(this.getSetting(`dashboard_message_id:${chatId}`));
    return Number.isInteger(value) && value > 0 ? value : null;
  }

  async sendMessage(chatId, text, options = {}) {
    const result = await this.telegram('sendMessage', {
      chat_id: chatId,
      text,
      ...options,
    });
    console.info('Telegram sendMessage succeeded', {
      messageId: result?.message_id,
    });
    return result;
  }

  async telegram(method, body) {
    if (!this.env.BOT_TOKEN) throw new Error('Relay bot token is not configured.');
    const response = await fetch(
      `https://api.telegram.org/bot${this.env.BOT_TOKEN}/${method}`,
      {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(body),
      },
    );
    const payload = await response.json();
    if (!response.ok || !payload.ok) {
      throw new Error(
        `Telegram API ${method} failed (${response.status}): ${payload.description ?? 'unknown error'}`,
      );
    }
    return payload.result;
  }

  isOwner(chatId) {
    return this.getSetting('owner_chat_id') === chatId;
  }

  getSetting(key) {
    return this.sqlOne('SELECT value FROM settings WHERE key = ?', key)?.value ?? null;
  }

  setSetting(key, value) {
    this.ctx.storage.sql.exec(
      `INSERT INTO settings (key, value) VALUES (?, ?)
       ON CONFLICT(key) DO UPDATE SET value = excluded.value`,
      key,
      value,
    );
  }

  sqlOne(query, ...values) {
    return this.ctx.storage.sql.exec(query, ...values).toArray()[0] ?? null;
  }

  rows(query, ...values) {
    return this.ctx.storage.sql.exec(query, ...values).toArray();
  }
}

function randomToken() {
  const bytes = crypto.getRandomValues(new Uint8Array(32));
  return [...bytes].map((byte) => byte.toString(16).padStart(2, '0')).join('');
}

function randomCode() {
  const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  const bytes = crypto.getRandomValues(new Uint8Array(10));
  return [...bytes].map((byte) => alphabet[byte % alphabet.length]).join('');
}

async function sha256(value) {
  const bytes = new TextEncoder().encode(value);
  const digest = await crypto.subtle.digest('SHA-256', bytes);
  return [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, '0')).join('');
}

function constantTimeEqual(left, right) {
  if (left.length !== right.length) return false;
  let result = 0;
  for (let index = 0; index < left.length; index++) {
    result |= left.charCodeAt(index) ^ right.charCodeAt(index);
  }
  return result === 0;
}

function sanitizeName(value) {
  if (typeof value !== 'string') return '';
  return value.replace(/[\u0000-\u001f\u007f]/g, '').trim().slice(0, 40);
}

function sanitizeMessage(value) {
  if (typeof value !== 'string') return '';
  return value.replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/g, '').slice(0, 3500);
}

function escapeHtml(value) {
  return String(value)
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');
}
