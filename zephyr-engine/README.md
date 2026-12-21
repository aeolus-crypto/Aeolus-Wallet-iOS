# zephyr-engine

Builds the Zephyr wallet engine for iOS devices and the simulator (arm64) as `ZephyrIOS.xcframework`,
with a C interface in `engine/zephyr_ios.h`.

## Sources

- Upstream commits are pinned in `pins.env`: zephyr v2.3.0 and zephyr-cpp.
- Dependencies are checksum-pinned in `deps/versions.env`.
- `patches/ios/` is always applied. It fixes the iOS build and turns off the RandomX JIT, because iOS
  kills apps that run generated code.
- `patches/backports/` holds security fixes. CI applies it on every push; locally set `ZIOS_BACKPORTS=1`.

`NO_AES=ON` is required: the ARMv8 hash path gives unstable results with Apple clang, which makes saved
wallets impossible to reopen. The app runs `zios_selftest()` before opening a wallet.

## Build

`<platform>` is `iphoneos` or `iphonesimulator`.

```
scripts/setup_tree.sh
deps/build_deps.sh <platform>
scripts/build_zephyr.sh <platform>
scripts/build_engine.sh <platform>
scripts/run_smoke_simulator.sh
```

## Licences

zephyr: BSD-3-Clause. zephyr-cpp: MIT.
