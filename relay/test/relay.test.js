import { env } from 'cloudflare:workers';
import { describe, expect, it } from 'vitest';

import worker, {
  createMainKeyboard,
  getKeyboardAction,
  getNewYearGreetingYear,
  isHolidayDate,
  isUneditableTelegramMessageError,
} from '../src/index.js';

describe('relay endpoints', () => {
  it('uses a persistent reply keyboard for computer controls', () => {
    const markup = createMainKeyboard();
    const labels = markup.keyboard.flat().map((button) => button.text);
    expect(markup).toMatchObject({
      resize_keyboard: true,
      is_persistent: true,
      input_field_placeholder: 'Выберите действие',
    });
    expect(markup.inline_keyboard).toBeUndefined();
    expect(markup.keyboard.map((row) => row.length)).toEqual([2, 2, 2, 2, 3, 3, 2, 1]);
    expect(labels).toEqual(expect.arrayContaining([
      '📊 Статус',
      '🌙 Сон',
      '🔒 Заблокировать',
      '⏻ Выключить',
      '🔄 Перезагрузить',
      '⏱ Таймер',
      '✖️ Отменить таймер',
      '🔉 −2%',
      '🔊 +2%',
      '🎚 Громкость',
      '🔢 Задать %',
      '🔇 Звук',
      '⏯ Плей/пауза',
      '⏮ Назад',
      '⏭ Вперёд',
      '📶 Тест скорости',
    ]));
    expect(labels).not.toContain('❔ Подсказка');
    expect(labels).not.toContain('🌅 Разбудить');
    expect(getKeyboardAction('📊 Статус')).toBe('status');
    expect(getKeyboardAction('🔉 −2%')).toBe('volume_down');
    expect(getKeyboardAction('🔢 Задать %')).toBe('volume_set');
    expect(getKeyboardAction('🔇 Звук')).toBe('volume_mute');
    expect(getKeyboardAction('⏯ Плей/пауза')).toBe('media_play_pause');
    expect(getKeyboardAction('⏮ Назад')).toBe('media_previous');
    expect(getKeyboardAction('⏭ Вперёд')).toBe('media_next');
    expect(getKeyboardAction('🌅 Разбудить')).toBe('wake');
    expect(getKeyboardAction('❔ Подсказка')).toBe('help');
    expect(getKeyboardAction('⏭ Следующий трек 🎶')).toBe('media_next');
    expect(getKeyboardAction('❔ Подсказка 🎁')).toBe('help');
  });

  it('uses a seasonal keyboard while keeping every holiday button actionable', () => {
    const markup = createMainKeyboard(true);
    const labels = markup.keyboard.flat().map((button) => button.text);

    expect(labels).toContain('🎄 Статус');
    expect(labels).toContain('⏯ Плей/пауза 🎶');
    expect(labels).not.toContain('❔ Подсказка');
    expect(labels).not.toContain('🌅 Разбудить');
    expect(getKeyboardAction('🎄 Статус')).toBe('status');
    expect(getKeyboardAction('⏯ Плей/пауза 🎶')).toBe('media_play_pause');
    expect(getKeyboardAction('⏭ Вперёд 🎶')).toBe('media_next');
  });

  it('uses the Berlin local year for the midnight greeting', () => {
    expect(getNewYearGreetingYear(Date.UTC(2026, 11, 31, 23))).toBe(2027);
  });

  it('switches the holiday theme on Dec 31 and removes it at Jan 15 midnight', () => {
    expect(isHolidayDate(Date.UTC(2026, 11, 30, 23))).toBe(true);
    expect(isHolidayDate(Date.UTC(2027, 0, 14, 22, 59))).toBe(true);
    expect(isHolidayDate(Date.UTC(2027, 0, 14, 23))).toBe(false);
  });

  it('recognizes only Telegram edit failures that should replace the dashboard', () => {
    expect(isUneditableTelegramMessageError(
      new Error("Telegram API editMessageText failed (400): Bad Request: message can't be edited"),
    )).toBe(true);
    expect(isUneditableTelegramMessageError(
      new Error('Telegram API editMessageText failed (400): Bad Request: message to edit not found'),
    )).toBe(true);
    expect(isUneditableTelegramMessageError(
      new Error('Telegram API editMessageText failed (429): Too Many Requests'),
    )).toBe(false);
  });

  it('dispatches only configured seasonal cron events', async () => {
    const calls = [];
    const scheduledEnv = {
      HOUSEHOLD: {
        idFromName: (name) => name,
        get: (id) => ({
          fetch: async (request) => {
            calls.push({
              id,
              path: new URL(request.url).pathname,
              payload: await request.json(),
            });
            return new Response('ok');
          },
        }),
      },
    };

    await worker.scheduled({
      cron: '0 23 30 12 *',
      scheduledTime: Date.UTC(2026, 11, 30, 23),
    }, scheduledEnv);
    await worker.scheduled({ cron: '0 0 * * *', scheduledTime: Date.now() }, scheduledEnv);

    expect(calls).toEqual([{
      id: 'primary',
      path: '/internal/seasonal/activate',
      payload: { scheduledTime: Date.UTC(2026, 11, 30, 23) },
    }]);
  });

  it('exposes a minimal health check', async () => {
    const response = await worker.fetch(new Request('https://relay.test/health'), env);
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ status: 'ok' });
  });

  it('rejects malformed pairing requests', async () => {
    const response = await worker.fetch(
      new Request('https://relay.test/v1/pair/start', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          deviceId: 'not-an-id',
          name: 'Mac',
          platform: 'macOS',
        }),
      }),
      env,
    );
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: 'Invalid device details.' });
  });

  it('creates a short-lived pairing code and one-time device token', async () => {
    const response = await worker.fetch(
      new Request('https://relay.test/v1/pair/start', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'CF-Connecting-IP': '192.0.2.10',
        },
        body: JSON.stringify({
          deviceId: 'abcdef0011223344556677881234abcd',
          name: 'Office Mac',
          platform: 'macOS',
        }),
      }),
      env,
    );
    expect(response.status).toBe(200);
    const result = await response.json();
    expect(result.code).toMatch(/^[A-Z0-9]{10}$/);
    expect(result.deviceToken).toMatch(/^[a-f0-9]{64}$/);
    expect(result.deviceId).toBe('abcdef0011223344556677881234abcd');
    expect(result.expiresInSeconds).toBe(600);
  });

  it('rejects Telegram webhook updates without Telegram’s secret header', async () => {
    const response = await worker.fetch(
      new Request('https://relay.test/telegram/webhook', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: '{}',
      }),
      env,
    );
    expect(response.status).toBe(401);
  });
});
