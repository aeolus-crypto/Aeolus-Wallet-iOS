# Aeolus Wallet for iOS

Non-custodial Zephyr wallet for iPhone.

| Path | Contents |
|---|---|
| `app/` | Capacitor app: web UI (`www/`), Xcode project (`ios/`), native plugins (`plugins/aeolus-native/`) |
| `zephyr-engine/` | Builds the Zephyr wallet engine and Tor into `ZephyrIOS.xcframework` |
| `distribution/` | SideStore source and optional anisette server |

## Build

CI (`.github/workflows/engine.yml`) builds the engine, runs its simulator tests and produces an unsigned
`.ipa`. Every green build on `main` is published to the `test-build` release. See
[distribution/README.md](distribution/README.md) to install it.

## Background payment alerts

iOS wakes the app when it chooses, roughly every 15 minutes to a few hours. It stops when the app is
swiped away, when Background App Refresh is off, or in Low Power Mode.

Wake-ups sync a separate view-only wallet that holds no seed or spend key. Alerts show no amount or
address. Turning Background Sync off, or deleting the wallet, deletes the view-only wallet.

## Tor

Settings → Node → Aeolus.Onion connects through the built-in Tor. The first connection takes 10–60 seconds.

## Face ID / Touch ID

Send and Swap ask for Face ID or Touch ID once the exact fee is known. The send PIN is the fallback.
