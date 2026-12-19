# Aeolus Wallet for iOS

The iPhone version of Aeolus Wallet, a non-custodial Zephyr wallet.

| Folder | What it is |
|---|---|
| `zephyr-engine/` | Builds the Zephyr wallet engine (the same pinned sources as the Android app's library) for iOS, with a C interface for Swift. Built by `.github/workflows/engine.yml`. |

The app itself (Capacitor iOS shell, Swift plugins) follows once the engine builds and passes
its Simulator test.

## Background payment alerts

Settings → Background Sync + Payment Alerts. iOS has no always-on service like Android's, so this works
differently, and honestly less often:

- iOS wakes the app now and then (app refresh, about 30 s; processing, a few minutes, mostly while
  charging) when it decides to: roughly every 15 minutes to a few hours. Never after you swipe the app
  away, and not with Background App Refresh off or Low Power Mode on.
- A separate **view-only watch wallet** (address + private view key, no seed, no spend key) syncs in those
  wake-ups, starting at the chain tip when you switch it on. The real wallet stays fully locked while the
  phone is locked.
- A payment shows as "Payment received": no amount, no address. Your own sends and swaps never alert.
- No push server, no Apple Push: nothing leaves the phone except the node requests the wallet already makes.
- Switching Background Sync off, or deleting the wallet, deletes the watch wallet and its Keychain item.

Code: `app/plugins/aeolus-native/ios/Sources/AeolusNative/BackgroundSync.swift` (watcher),
`PaymentFilter.swift` (which transactions alert; tested in CI).

## Built-in Tor (Aeolus.Onion)

Settings → Node → **Aeolus.Onion** connects to the Aeolus node's Tor hidden service, as on Android.
Tor is built into the app; no Orbot or other app is needed.

- tor 0.4.9.6 and libevent 2.1.12 are built by `zephyr-engine/deps/build_deps.sh` against the engine's
  own OpenSSL and merged into `ZephyrIOS.xcframework`, so the app has one OpenSSL.
  `scripts/build_engine.sh` fails if tor or libevent define a symbol the engine already has.
- `engine/zephyr_ios_tor.c` runs tor on its own thread (`tor_run_main`) and asks it, over an owning
  control socket (no control port), for its bootstrap progress and its SOCKS port (`127.0.0.1:auto`).
- `Tor.swift`: `TorService` (the page's `torStart` / `torStatus`: OFF, STARTING, ON) and
  `OnionForwarder`, a local port per onion node that forwards through tor's SOCKS5. The wallet engine,
  node HTTP, prices and background runs all talk to `http://127.0.0.1:<port>`; only tor sees the .onion.
- The first connection takes about 10–60 s; tor keeps its directory cache in
  Application Support/tor (not backed up), so later starts are faster. Background runs on the onion
  node wait up to 20 s for tor before syncing.

## Face ID / Touch ID on Send and Swap

The send and swap review opens Face ID / Touch ID by itself once the exact fee is ready, gives one
more try, then shows the PIN pad (as the fingerprint prompt on Android). Only a prompt opened for a
send arms a one-time native grant (60 s) that `authorizeSend({bio:true})` spends; the send PIN stays
the fallback and its lock-out still applies.
