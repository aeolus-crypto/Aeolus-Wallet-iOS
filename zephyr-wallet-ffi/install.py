#!/usr/bin/env python3
"""Check and unpack the engine into the native plugin. Usage: install.py <Frameworks dir>"""
import hashlib
import pathlib
import plistlib
import shutil
import sys
import zipfile

HERE = pathlib.Path(__file__).resolve().parent
HEADER = HERE.parent / "app/plugins/aeolus-native/ios/Sources/CZephyrWallet/include/zephyr_wallet_ffi.h"
NAME = "ZephyrWalletFFI.xcframework"

want, name = (HERE / "SHA256SUMS").read_text().split()
data = (HERE / name).read_bytes()
if hashlib.sha256(data).hexdigest() != want:
    sys.exit("checksum mismatch: " + name)

out = pathlib.Path(sys.argv[1])
shutil.rmtree(out / NAME, ignore_errors=True)
with zipfile.ZipFile(HERE / name) as z:
    z.extractall(out)

plist = out / NAME / "Info.plist"
info = plistlib.loads(plist.read_bytes())
for lib in info["AvailableLibraries"]:
    headers = out / NAME / lib["LibraryIdentifier"] / lib.pop("HeadersPath")
    if (headers / "zephyr_wallet_ffi.h").read_bytes() != HEADER.read_bytes():
        sys.exit("the C header in CZephyrWallet is not the one this engine was built with")
    shutil.rmtree(headers)
plist.write_bytes(plistlib.dumps(info))
print("engine ready:", name)
