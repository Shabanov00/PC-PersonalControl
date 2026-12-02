# PC Personal Control relay

This Cloudflare Worker is the single Telegram webhook receiver and routes
allowlisted commands to paired desktop agents over authenticated outbound
WebSockets. SQLite-backed Durable Objects keep device registrations and pairing
state; device tokens are stored as SHA-256 hashes.

## Cost and limits

The design uses only Workers Free and SQLite-backed Durable Objects. Cloudflare's
published free limits include 100,000 Worker requests per day, 100,000 Durable
Object requests per day, and 13,000 GB-seconds of Durable Object compute per day.
Free-plan operations fail after a limit is reached instead of automatically
switching to paid usage. See the [Workers pricing](https://developers.cloudflare.com/workers/platform/pricing/)
and [Durable Objects pricing](https://developers.cloudflare.com/durable-objects/platform/pricing/)
before deploying; Cloudflare may change these limits.

## Deploy

You need a Cloudflare account with the Workers Free plan and Node.js. From this
directory:

```sh
npm install
npm test
npx wrangler secret put BOT_TOKEN
npx wrangler secret put WEBHOOK_SECRET
npx wrangler secret put SETUP_KEY
npm run deploy
```

Generate three different random values for `WEBHOOK_SECRET` and `SETUP_KEY`;
never commit secrets or put the bot token in source files. `wrangler secret put`
prompts for each value without adding it to this repository. The bot token is
stored as a Cloudflare secret so the Worker can call Telegram's Bot API.

After deployment, call `POST https://<worker-host>/admin/setup-webhook` with
`Authorization: Bearer <SETUP_KEY>`. This registers the Telegram webhook with
the Worker's HTTPS URL. Then remove the temporary setup credential:

```sh
npx wrangler secret delete SETUP_KEY
```

Stop any existing `getUpdates` process for this bot before registering the
webhook. Telegram supports one update delivery method at a time. Do not copy
the bot token into a desktop agent; desktop clients authenticate to the relay
with their own per-device token.

## Current implementation boundary

The Worker supports owner-only pairing, device selection, authenticated
WebSocket sessions, and routing for a fixed set of status, sleep, lock, wake,
volume, and on-demand speed-test actions. Shutdown, restart, and shutdown timers
intentionally remain unavailable until the device agents can enforce the
required operating-system update workflow. The shared Flutter client includes
macOS and Windows pairing flows, but end-to-end commands require a deployed
Worker and a client configured with its URL. The legacy PowerShell worker is
not part of this relay flow.

The bot uses a persistent Telegram reply keyboard for the device selector and
computer controls. Telegram delivers tapped reply-keyboard labels as ordinary
text messages; the Worker edits the existing dashboard for command results.
The keyboard keeps related controls together, with previous/play-pause/next on
one media row. Help and wake are hidden from the active keyboard; old labels
remain accepted for compatibility. Volume is displayed from 0% to 100% with
17 compact markers. Brightness is intentionally omitted because reported
values are not reliable across supported displays. Pairing approval remains an
inline button.

The dashboard switches to a New Year theme at midnight on December 31 and
returns to its normal appearance at midnight on January 15. The Worker sends
the owner a short New Year greeting at midnight on January 1. The local device
time zone was Europe/Berlin at setup; `HOLIDAY_TIME_ZONE` and the UTC Cron
Triggers must be updated together if that time zone changes.
