import { env } from 'cloudflare:workers';
import { describe, expect, it } from 'vitest';

import worker, {
  createMainKeyboard,
  getKeyboardAction,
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
    expect(labels).toEqual(expect.arrayContaining([
      '📊 Статус',
      '🌙 Сон',
      '🔒 Заблокировать',
      '⏻ Выключить',
      '🔄 Перезагрузить',
      '⏱ Таймер',
      '✖️ Отменить таймер',
      '🌅 Разбудить',
      '🔉 −2%',
      '🔊 +2%',
      '🎚 Громкость',
      '🔢 Своя громкость',
      '🔇 Вкл/выкл звук',
      '⏯ Плей/пауза',
      '⏮ Предыдущий трек',
      '⏭ Следующий трек',
      '📶 Тест скорости',
      '❔ Подсказка',
    ]));
    expect(getKeyboardAction('📊 Статус')).toBe('status');
    expect(getKeyboardAction('🔉 −2%')).toBe('volume_down');
    expect(getKeyboardAction('🔢 Своя громкость')).toBe('volume_set');
    expect(getKeyboardAction('🔇 Вкл/выкл звук')).toBe('volume_mute');
    expect(getKeyboardAction('⏯ Плей/пауза')).toBe('media_play_pause');
    expect(getKeyboardAction('⏮ Предыдущий трек')).toBe('media_previous');
    expect(getKeyboardAction('⏭ Следующий трек')).toBe('media_next');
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
