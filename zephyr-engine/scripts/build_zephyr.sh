#!/usr/bin/env bash
set -euo pipefail
. "$(dirname "$0")/env.sh" "${1:-iphoneos}"
mkdir -p "$ZB"
rm -f "$ZB/CMakeCache.txt"
# NO_AES: the ARMv8 path gives unstable hashes with Apple clang.
# FORCE_USE_HEAP: iOS threads have 512 KB stacks.
cmake -S "$Z" -B "$ZB" -G "Unix Makefiles" \
  -DCMAKE_TOOLCHAIN_FILE="$ROOT/cmake/ios.toolchain.cmake" \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_TESTS=OFF -DUSE_CCACHE=OFF -DUSE_DEVICE_TREZOR=OFF \
  -DBUILD_DOCUMENTATION=OFF -DUSE_READLINE=OFF \
  -DNO_AES=ON -DCMAKE_C_FLAGS="-DFORCE_USE_HEAP=1"
make -C "$ZB" -j"$NPROC" wallet cryptonote_protocol

MISSING=0
for LIB in $(grep -o '\${MONERO_PROJECT_BUILD}/[^)[:space:]]*\.a' "$ZCPP/CMakeLists.txt" \
             | grep -v -e '/libwallet-crypto\.a$' -e '/libblocks\.a$' | sort -u); do
  F="$ZB/${LIB#\$\{MONERO_PROJECT_BUILD\}/}"
  if [ -f "$F" ]; then echo "ok  $F"; else echo "MISSING $F" >&2; MISSING=1; fi
done
if [ -f "$ZB/src/oracle/liboracle.a" ]; then echo "ok  $ZB/src/oracle/liboracle.a"; else echo "MISSING $ZB/src/oracle/liboracle.a" >&2; MISSING=1; fi
[ "$MISSING" = 0 ]
