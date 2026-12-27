# Installing with SideStore

Each person signs Aeolus with their own Apple ID, on their own iPhone. Never give your Apple ID password
to anyone, and never install a wallet signed by someone else.

Source URL:
`https://github.com/aeolus-crypto/Aeolus-Wallet-iOS/releases/download/test-build/source.json`

## First install (needs a computer)

1. On the iPhone, install **LocalDevVPN** from the App Store.
2. On the computer, install **iLoader** (github.com/nab138/iloader). On Windows, also install iTunes from
   apple.com, not the Microsoft Store.
3. Connect and unlock the iPhone and tap **Trust**. In iLoader, sign in and choose **Install SideStore**.
4. On the iPhone, turn on Settings → Privacy & Security → **Developer Mode**. Then trust your Apple ID in
   Settings → General → VPN & Device Management.
5. Open SideStore and sign in with the same Apple ID.
6. Turn on LocalDevVPN. In SideStore → **Sources** → **+**, paste the source URL, add **Aeolus Wallet** and
   tap **Get**.

## Refreshing

At least every 7 days: LocalDevVPN on, then SideStore → **My Apps** → **Refresh All**. Updates appear in
the same tab.

If you miss a refresh the app won't open until you refresh or reinstall over it; the wallet is kept.
**Deleting the app deletes the wallet. Keep your seed phrase.**

If SideStore doesn't offer an update, open **Sources** → **Aeolus Wallet** and tap **Update** there. If it only says
**Open**, download `Aeolus-unsigned.ipa` from the [test-build release](https://github.com/aeolus-crypto/Aeolus-Wallet-iOS/releases/tag/test-build)
on the iPhone and add it in SideStore → **My Apps** → **+**, or install it with iLoader as you did the first time. Use the
same Apple ID and install it **over** the app you have. **Never delete Aeolus first: that erases the wallet.**

Free Apple IDs allow 3 sideloaded apps at once and 10 new app IDs per week.

## Versions and updates

The version is set in `app/ios/version.xcconfig` and is the same as on Android. The build number is the CI run number.

SideStore reads `1.3.1` as a semantic version and then only offers a higher one: not 1.3.1 to someone with the older
1.3.41, and not a second build of 1.3.1. If it can't read the version that way, it offers whatever differs in version or
build number. So CI puts a space after the version in the `.ipa` (`"1.3.1 "`). `source.json` takes it over from there,
because SideStore and AltStore refuse an app whose version differs from the source. It only shows as
a wider gap before the build number.

## Anisette server (optional)

SideStore uses an anisette server to sign in to Apple. To host one you need a public machine with a
domain, Docker, and ports 80 and 443 open:

```
cd distribution/anisette
cp .env.example .env        # set ANISETTE_DOMAIN
docker compose up -d
```

Users add `https://<domain>` under SideStore → Settings → **Anisette server**.
