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

Free Apple IDs allow 3 sideloaded apps at once and 10 new app IDs per week.

## Anisette server (optional)

SideStore uses an anisette server to sign in to Apple. To host one you need a public machine with a
domain, Docker, and ports 80 and 443 open:

```
cd distribution/anisette
cp .env.example .env        # set ANISETTE_DOMAIN
docker compose up -d
```

Users add `https://<domain>` under SideStore → Settings → **Anisette server**.
