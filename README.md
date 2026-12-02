# PC Companion

PC Companion is a Mac/Windows device agent for one Telegram bot. The bot webhook
and device registry live in a Cloudflare Worker; each desktop opens an
authenticated outbound WebSocket, so both computers can be reached from any
network without exposing a home router port. The app stores only its per-device
token in the system secure store; the bot token belongs in a Cloudflare Worker
secret, never in a desktop client.

## Relay

The relay source, tests, and setup instructions are in [`relay/`](relay/README.md).
It uses Workers Free and SQLite-backed Durable Objects; free-tier daily limits
apply. Deployment needs a Cloudflare account and the bot token entered as a
Worker secret. A single webhook replaces local `getUpdates` polling, so stop
legacy Mac/Windows bot workers before cutover.

## Pair Mac and Windows

1. Deploy the relay and configure its Telegram webhook (see `relay/README.md`).
2. Open PC Companion on each Mac/Windows computer and enter the deployed
   `https://<worker>.workers.dev` address.
3. Request a pairing code, then send `/pair CODE` to the bot and approve the
   device in Telegram. Repeat for the second computer.
4. Choose a device from the Telegram keyboard. Both devices connect
   independently and show their online state.

The app does not ask for the bot token. The relay stores device tokens as hashes
and sends only a fixed set of actions; it does not accept arbitrary shell
commands. Current desktop-agent actions are status, volume, sleep, lock, and an
on-demand speed test. Wake-on-LAN and shutdown timers are not yet available.
Shutdown and restart are intentionally blocked until an update-aware
system-action flow is implemented.

The bot's persistent reply keyboard contains the computer controls and device
selector. Telegram sends a button's label as a message when tapped; the bot
updates its dashboard in place for command results. The compact keyboard groups
power controls, a three-button previous/play-pause/next media row, and volume
controls. Help and wake buttons are hidden because they are not useful until
their underlying flows are available. Volume status uses 17 compact markers
and shows the exact percentage; brightness is omitted because it is not
reliable across supported displays.

The relay client supports exact 0–100% volume entry, mute, and media
play/pause/previous/next controls. macOS media commands target a running Music
or Spotify app; Windows sends standard media-key events to the active user
session. Locking macOS uses the system Control-Command-Q shortcut and may
require granting the app Accessibility permission. Remote account unlock is
not supported because it would bypass the operating system's sign-in security.

Wake-on-LAN requires a compatible network adapter and a sender on the same
local network; the Cloudflare relay cannot send LAN broadcast packets. Shutdown
and restart remain disabled until a safe, update-aware workflow is available.

## Build and validate

```sh
cd relay
npm install
npm test
npx wrangler deploy --dry-run
```

```sh
cd client
flutter pub get
flutter analyze
flutter test
flutter run -d macos
```

Use `flutter run -d windows` for the Windows client. The Cloudflare relay must
be deployed and its URL entered in the desktop app before pairing works.
