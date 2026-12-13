# Firefox Accounts for Pelican Panel

A [Pelican Panel](https://pelican.dev) egg and image for
[self-hosted Mozilla Accounts](https://github.com/mozilla/fxa) (Firefox
Accounts, FxA). It runs the accounts pages, auth/OAuth API, profile server,
device pairing server, MySQL 8.4, Redis and nginx in **one Pelican server**.

Use it together with the [`syncstorage-rs-pelican`](https://github.com/VoidDeficit/syncstorage-rs-pelican)
egg. Then no Mozilla service is involved in signing in or storing Sync data.

> This is an unofficial packaging of Mozilla's accounts software. Mozilla does
> not support self-hosting it. Expect a large image (about 5.7 GB) and a
> multi-service container.

---

## What it runs

One container, managed by supervisord:

- `fxa-auth` — accounts API and OAuth server, port 9000
- `fxa-content` — the accounts web pages, port 3030
- `fxa-profile`, `fxa-profile-worker`, `fxa-profile-static` — profile data and avatars
- `fxa-pairing` — the channelserver WebSocket service for QR device pairing, port 8058
- MySQL 8.4 — the four FxA databases
- Redis — sessions, tokens, rate limits
- nginx — one listener, routed by `Host` header

The egg's single allocation serves four host names:

| Host | Service |
|---|---|
| `accounts.<domain>` | accounts pages and `/.well-known/fxa-client-configuration` |
| `api.accounts.<domain>` | accounts API and OAuth |
| `profile.accounts.<domain>` | profile server and `/img/` avatars |
| `pairing.<domain>` | pairing WebSocket (`/v1/ws/...`, `__heartbeat__`) |

The Sync server is a **second** Pelican server, using the
`syncstorage-rs-pelican` egg. It calls this server's public API to verify
Firefox's OAuth tokens.

```
Firefox ── sign-in ──▶ accounts.<domain> (content)
   │                      │
   │                      ├─ API/OAuth: api.accounts.<domain>
   │                      ├─ profile: profile.accounts.<domain>
   │                      └─ device pairing: pairing.<domain>
   │
   └── encrypted Sync data ──▶ sync.<domain> (syncstorage-rs)
```

---

## Requirements

- A domain with five host names, all with valid HTTPS:
  - `accounts.<domain>`
  - `api.accounts.<domain>`
  - `profile.accounts.<domain>`
  - `pairing.<domain>` (WebSocket support required)
  - `sync.<domain>` (the separate Sync server)
- An SMTP server. FxA sends sign-up and sign-in codes by email; without SMTP,
  nobody can create or sign in to an account. Port 587 with STARTTLS or 465
  with implicit TLS both work.
- About 4 GB RAM and 10 GB disk for the FxA server; the image is about 5.7 GB.
- `linux/amd64`. ARM hosts are not tested.
- A reverse proxy for TLS. Pelican/Wings does not terminate TLS for you.

---

## Install

### 1. Import both eggs

In Pelican **Admin → Eggs → Import**:

- FxA egg:
  ```
  https://raw.githubusercontent.com/VoidDeficit/fxa-pelican/main/egg-fxa.json
  ```
- Sync egg (if you have not already):
  ```
  https://raw.githubusercontent.com/VoidDeficit/syncstorage-rs-pelican/main/pelican/egg-syncstorage-rs.json
  ```

### 2. Create the FxA server

Use the **Firefox Accounts (FxA)** egg. Suggested resources: 4 GB RAM, 10 GB
disk, 200% CPU, one TCP allocation (for example `3000`).

Set:

| Variable | Example |
|---|---|
| **Base domain** | `example.com` |
| **Sync server URL** | `https://sync.example.com` |
| **SMTP host** | `smtp.example.com` |
| **SMTP port** | `587` |
| **SMTP username** | your SMTP user |
| **SMTP password** | your SMTP password |
| **SMTP implicit TLS** | `false` for 587, `true` for 465 |
| **Email sender** | `Firefox Accounts <no-reply@example.com>` |

The egg derives `accounts.example.com`, `api.accounts.example.com`,
`profile.accounts.example.com` and `pairing.example.com` from the base domain.

Start the server. First start initialises MySQL, runs the FxA migrations,
generates the signing keys and starts the services. The console ends with:

```
Firefox Accounts ready on https://accounts.example.com
```

Keys are in `/home/container/fxa-keys`; the databases are in
`/home/container/mysql`. Back both up. Losing the keys invalidates all sessions.

### 3. Create the Sync server

Use the **Firefox Sync (syncstorage-rs)** egg. Set its **Public URL** to
`https://sync.example.com`. Then set the two FxA fields:

| Variable | Value |
|---|---|
| **FxA email domain** | `api.accounts.example.com` |
| **FxA OAuth server URL** | `https://api.accounts.example.com/v1` |

Start it. Its Sync URL must be the one configured in the FxA egg's **Sync
server URL**, otherwise the accounts pages point Firefox at the wrong place.

### 4. Reverse proxy and DNS

Point all five host names at your Pelican node. Forward the four accounts
hosts to the FxA allocation and `sync` to the Sync allocation. Preserve the
`Host` header; the FxA container routes on it. `pairing` also needs WebSocket
upgrades: forward `Upgrade`/`Connection`, disable proxy buffering, and use a
long read timeout.

Example Caddy on the Pelican node:

```caddyfile
accounts.example.com {
    reverse_proxy 127.0.0.1:3000
}

api.accounts.example.com {
    reverse_proxy 127.0.0.1:3000
}

profile.accounts.example.com {
    reverse_proxy 127.0.0.1:3000
}

pairing.example.com {
    reverse_proxy 127.0.0.1:3000
}

sync.example.com {
    request_body {
        max_size 10MB
    }
    reverse_proxy 127.0.0.1:3001
}
```

Replace `3000` with the FxA allocation and `3001` with the Sync allocation.
Caddy obtains the certificates automatically and proxies WebSockets without
extra configuration. With nginx, use one `server` block per host and
`proxy_set_header Host $host;`. For `pairing`, also set
`proxy_http_version 1.1`, `proxy_set_header Upgrade $http_upgrade`,
`proxy_set_header Connection $connection_upgrade`, `proxy_buffering off` and
`proxy_read_timeout 1h`.

Do not rewrite paths. FxA uses `/v1/...`, `/.well-known/fxa-client-configuration`
and `/img/...`; Sync uses `/1.0/sync/1.5` and `/1.5/...`.

### 5. Point Firefox at the accounts server

**Desktop:**

1. `about:config`, accept the warning.
2. Set `identity.fxaccounts.autoconfig.uri` to:
   ```
   https://accounts.example.com
   ```
3. Restart Firefox completely.
4. Sign in from the account icon or **Settings → Sync**. The sign-in page must
   be on `accounts.example.com`. Create a new account there; the code arrives
   by email.
5. Turn on Sync.

**Android:**

1. **Settings → About Firefox**, tap the logo about five times.
2. Go back and open **Sync Debug**.
3. Set **Custom Mozilla account server** to `https://accounts.example.com`.
4. Leave **Custom Sync server** empty; Firefox gets it from the accounts
   server's `/.well-known/fxa-client-configuration`.
5. Restart Firefox, sign in and enable Sync.

**iOS:** **Settings**, tap the version number five times, open **Advanced Sync
Settings**, enable **Use Custom FxA Content Server** and set it to
`https://accounts.example.com`.

The same account server must be used on every device. Mozilla accounts do not
work with a self-hosted Sync server; each person needs an account on this FxA.

**QR pairing:** after signing in on the desktop, **Settings → Sync → Connect
another device** shows a QR code that points the phone at
`wss://pairing.example.com`. The pairing service is included in this image and
runs on the same allocation; no second container is needed. Both devices must
reach `pairing.example.com` over HTTPS with a valid certificate, and the
reverse proxy must forward WebSockets. If pairing fails, sign the phone in
manually with the same account server; manual sign-in does not use the pairing
service.

### 6. Verify

```bash
# public configuration Firefox reads
curl -fsS https://accounts.example.com/.well-known/fxa-client-configuration

# services are up
curl -fsS https://api.accounts.example.com/__heartbeat__
curl -fsS https://profile.accounts.example.com/__heartbeat__
curl -fsS https://pairing.example.com/__heartbeat__

# Sync server is up
curl -fsS https://sync.example.com/__heartbeat__
```

`/1.0/sync/1.5` without a Firefox token returns `401`; that is normal.

---

## How the pieces fit

FxA stores the account, password-wrapped Sync keys and OAuth clients. The
content server's well-known file tells Firefox:

```json
{
  "auth_server_base_url": "https://api.accounts.example.com",
  "oauth_server_base_url": "https://api.accounts.example.com",
  "pairing_server_base_uri": "wss://pairing.example.com",
  "profile_server_base_url": "https://profile.accounts.example.com",
  "sync_tokenserver_base_url": "https://sync.example.com"
}
```

The Sync server's Tokenserver verifies Firefox's OAuth token with FxA at
`https://api.accounts.example.com/v1/verify`, then issues its own storage
token. The storage data stays in the Sync server's PostgreSQL database.

This was tested end to end: create an account, receive the verification code
by SMTP, verify it, obtain an OAuth token with the Firefox client ID and Sync
scope, exchange it at the Tokenserver, and write/read a bookmark. The test ran
with Pelican-style read-only root, dropped capabilities and `uid 999`.

---

## Email

FxA sends:

- sign-up verification codes
- sign-in confirmation codes
- password reset and account notices

Set `FXA_SMTP_HOST`, `FXA_SMTP_PORT`, `FXA_SMTP_USER`, `FXA_SMTP_PASS`,
`FXA_SMTP_SECURE` and `FXA_SMTP_SENDER`.

If `FXA_SMTP_SENDER` is empty, the image uses the SMTP username as the From
address. This is the safest default for mail servers that reject a sender the
authenticated account does not own. Set it explicitly if your relay requires a
different From address.

- Port 587: `FXA_SMTP_SECURE=false`, STARTTLS. The default requires STARTTLS
  when a password is sent.
- Port 465: `FXA_SMTP_SECURE=true`.
- A relay with no TLS and a password: set **Allow SMTP password without TLS**
  to `true` only if you trust the network between the container and the relay.

If email fails, account creation fails with `Failed to send email`. Check the
Pelican console for the SMTP error.

---

## Security and privacy

- **No Mozilla server is involved** in FxA or Sync when both eggs are
  self-hosted. The accounts pages, API, profile and storage are on your server.
- Sync data is encrypted in Firefox before upload; the server sees encrypted
  blobs and account metadata.
- FxA stores account identifiers, password hashes and wrapped keys. Protect
  the MySQL volume and the `fxa-keys` volume.
- Sign-ups are **open** by default. Anyone who can reach `accounts.example.com`
  can create an account and use your Sync server. Put the accounts pages behind
  an access proxy or a network allowlist if the server is public and you do not
  want that.
- Firefox's **Send Tab** uses Mozilla's push service; that is a client feature
  and is not routed through this server.
- QR phone pairing is bundled. The channelserver is copied from the
  `ghcr.io/porelli/firefox-sync` pairing image, because Mozilla's `fxa-mono`
  image does not build it. It only relays pairing messages; account data stays
  in FxA. Manual sign-in works even if the pairing host is unreachable. The
  image ships an empty GeoLite2-City database and disables IP reputation
  lookups, so no MaxMind data is redistributed.
- The base image is Mozilla's official `fxa-mono` release, with Mozilla's
  telemetry/error-reporting paths disabled through the environment. The image
  is large.

---

## Backups

Back up the whole server volume (`/home/container`). Important paths:

```
/home/container/mysql/        FxA databases
/home/container/fxa-keys/     signing, OAuth and VAPID keys
/home/container/.fxa_secrets  MySQL and service secrets
```

Restoring the database without the keys invalidates sessions and OAuth tokens;
keep both together.

For a logical dump:

```bash
docker exec -u 999:987 <container> bash -lc \
  'mysql --host=localhost --socket=/tmp/mysql.sock -uroot \
   --execute="SHOW DATABASES"' 
```

Use `mysqldump` for the `fxa`, `fxa_oauth`, `fxa_profile` and `pushbox`
databases.

---

## Updating

The image pins:

- FxA `v1.350.0` (Mozilla's official `fxa-mono` image)
- channelserver `1.6.0` (from `ghcr.io/porelli/firefox-sync`)
- MySQL 8.4 LTS

The GitHub Actions workflow rebuilds on changes and weekly. To update FxA:

1. Change `FXA_IMAGE` in the Dockerfile to the new `fxa-mono` tag.
2. Push to `main`.
3. Back up the FxA server.
4. Reinstall/recreate the Pelican server so Wings pulls the new image.

Database migrations run on every start. Do not skip the backup. Firefox 154+
requires FxA `1.338.0` or later.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| `Firefox Accounts ready` never appears | Check the console. MySQL or a FxA service failed; look for `ERROR`, `mysql`, `EADDRINUSE` or migration errors. |
| `Failed to send email` | SMTP host/port/user/password are wrong, the relay refuses the sender, the recipient does not exist on the mail server, or STARTTLS is required but unavailable. Check the Pelican console: `553 Sender address rejected` means the From address is not owned by the SMTP user (leave **Email sender** empty to use the SMTP username); `550 User unknown` means the recipient mailbox does not exist. |
| Firefox still opens `accounts.firefox.com` | `identity.fxaccounts.autoconfig.uri` was not set before sign-in, or Firefox was not restarted. Sign out, set it, restart. |
| Sign-in page loads blank | The content asset rewrite failed. Check the console for `content server preparation failed`; the volume needs write access. |
| `/.well-known/fxa-client-configuration` 404 | The reverse proxy is sending the wrong Host header or hitting the Sync allocation. |
| QR pairing fails or `pairing.<domain>/__heartbeat__` is not 200 | `pairing.<domain>` is missing from DNS, points at the wrong allocation, or the proxy drops WebSocket upgrades. Ensure it targets the FxA allocation, preserves `Host`, forwards `Upgrade`/`Connection` and has buffering off. |
| Sync returns 401 `invalid-credentials` | The Sync egg's FxA OAuth URL or email domain is wrong. It must be `https://api.accounts.example.com/v1` and `api.accounts.example.com`. |
| `initdb`/MySQL error on start | The volume is owned by another UID. Use Pelican's default 999:987, or rebuild with the matching UID. |
| `Cannot connect to MySQL` after changing settings | The `fxa` database user password is in `.fxa_secrets`; keep it. |
| Image pull `unauthorized` | The GHCR package is private. Make it public in the package settings. |

---

## Building

```bash
docker build -t ghcr.io/voiddeficit/fxa-pelican:latest .
```

Run locally with a volume:

```bash
mkdir -p /tmp/fxa-data
sudo chown -R 999:987 /tmp/fxa-data

docker run --rm -it \
  --user 999:987 \
  -p 8000:8000 \
  -e SERVER_PORT=8000 \
  -e FXA_BASE_DOMAIN=example.com \
  -e SYNC_PUBLIC_URL=https://sync.example.com \
  -e FXA_SMTP_HOST=smtp.example.com \
  -e FXA_SMTP_PORT=587 \
  -e FXA_SMTP_USER=user \
  -e FXA_SMTP_PASS=pass \
  -e FXA_SMTP_SENDER='Firefox Accounts <no-reply@example.com>' \
  -v /tmp/fxa-data:/home/container \
  ghcr.io/voiddeficit/fxa-pelican:latest
```

Add `--read-only --tmpfs /tmp:rw,exec,nosuid,size=2g` and the Wings capability
drops for a Pelican-like test. The image is designed for them.

---

## License and credits

- Mozilla Accounts: <https://github.com/mozilla/fxa>, MPL-2.0.
- channelserver: <https://github.com/mozilla-services/channelserver>, MPL-2.0.
- FxA image/config reference: <https://github.com/porelli/firefox-sync>.
- This Pelican packaging: MPL-2.0, see `LICENSE`.

This is not endorsed or supported by Mozilla.
