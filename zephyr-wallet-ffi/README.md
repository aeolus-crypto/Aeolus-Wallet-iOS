# zephyr-wallet-ffi 0.9.5 (iOS)

The wallet engine, as released for iOS by its author. `install.py` checks the checksum and unpacks it into the
native plugin. It leaves the framework's own headers out, because a second `module.modulemap` clashes with the one
in `ZephyrIOS.xcframework`; the plugin's `CZephyrWallet` target holds the C header instead.

To update: replace the zip, `SHA256SUMS` and `app/plugins/aeolus-native/ios/Sources/CZephyrWallet/include/zephyr_wallet_ffi.h`.
