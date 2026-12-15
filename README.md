# Self-hosted services (VPN-only)

A Docker Compose stack on a DigitalOcean droplet, plus Cockpit running
natively on the host. All web services are reachable **only through the
WireGuard VPN**. The only port open to the
internet is UDP 51820 (WireGuard).

| Service | URL | Container | Internal port |
|---|---|---|---|
| Homepage (dashboard) | `https://home.<domain>` | `homepage` | 3000 |
| Actual Budget | `https://budget.<domain>` | `actual` | 5006 |
| Part-DB | `https://parts.<domain>` | `partdb` | 80 |
| wg-easy (VPN admin) | `https://wg.<domain>` | `wg-easy` | 51821 |
| Traefik dashboard | `https://traefik.<domain>` | `traefik` | (internal) |
| Cockpit (host admin) | `https://cockpit.<domain>` | none (runs natively on the host) | 9090 on `172.20.0.1` |
| Samba (file share) | `\\nas.<domain>\Storage` (SMB, not HTTP; no Traefik) | `samba` | 445 on `172.20.0.11` |
| dufs (read-only web view of the share) | `https://share.<domain>` | `dufs` | 5000 |
| LubeLogger (vehicle log) | `https://cars.<domain>` | `lubelogger` | 8080 |
| Karakeep (bookmarks) | `https://bookmarks.<domain>` | `karakeep` (+ `karakeep-chrome`, `karakeep-meilisearch`) | 3000 |
| Grocy (groceries / household) | `https://grocy.<domain>` | `grocy` | 80 |

> Keep this table up to date if you rename a subdomain (see
> [Changing a subdomain](#changing-a-subdomain)).

---

## Contents

1. [Architecture](#architecture)
2. [Files and folders](#files-and-folders)
3. [How a request reaches a service](#how-a-request-reaches-a-service)
4. [Networking and IP plan](#networking-and-ip-plan)
5. [DNS and certificates](#dns-and-certificates)
6. [How Traefik routing works (labels)](#how-traefik-routing-works-labels)
7. [The services in detail](#the-services-in-detail)
8. [First-time setup](#first-time-setup)
9. [Day-to-day operations](#day-to-day-operations)
10. [Backups and restore](#backups-and-restore)
11. [Troubleshooting](#troubleshooting)
12. [Security notes](#security-notes)

---

## Architecture

```
                Internet
                   │
                   │  UDP 51820 only (firewall blocks everything else except SSH)
                   ▼
   ┌──────────────────────────── Droplet ────────────────────────────┐
   │                                                                 │
   │   wg-easy  ── decrypts VPN traffic, NATs it into ──┐            │
   │                                                    ▼            │
   │   ┌────────────── Docker network "proxy" (172.20.0.0/24) ─────┐ │
   │   │                                                           │ │
   │   │   traefik (172.20.0.10)  ── routes by hostname ──►        │ │
   │   │        homepage · actual · partdb · wg-easy UI · dufs     │ │
   │   │        lubelogger · karakeep · grocy                      │ │
   │   │   samba (172.20.0.11)  ◄── direct on 445, not via Traefik │ │
   │   └───────────────────────────────────────────────────────────┘ │
   │                                                                 │
   │   ┌─── Docker network "socket" (internal, no internet) ───┐     │
   │   │   socket-proxy ◄── traefik, homepage (read-only API)  │     │
   │   └───────────────────────────────────────────────────────┘     │
   │                                                                 │
   │   karakeep ──► karakeep-meilisearch  ("karakeep", internal)     │
   │   karakeep ──► karakeep-chrome ──► internet  ("karakeep-crawl") │
   │                                                                 │
   │   cockpit (native, runs on the host, not in Docker)             │
   │        listens on 172.20.0.1:9090 ◄── traefik (file provider)   │
   └─────────────────────────────────────────────────────────────────┘
```

Key design points:

- **Traefik publishes no host ports.** It is not listening on the droplet's
  public interface at all. It's only reachable from inside the `proxy`
  Docker network, and VPN clients are routed into that network by wg-easy.
- **Split tunnel.** VPN clients only send traffic for `10.8.0.0/24` (the VPN
  itself) and `172.20.0.0/24` (the Docker network) through the tunnel. Normal
  browsing doesn't go through the droplet.
- **One wildcard certificate** (`*.<domain>`) from Let's Encrypt, obtained
  via Cloudflare DNS, so the server never needs to be publicly reachable for
  certificate issuance.
- **No container gets the raw Docker socket.** Traefik and Homepage talk to a
  filtered, read-only socket proxy instead.
- **Samba is not behind Traefik.** SMB isn't HTTP, so there are no hostname
  routes for it. The `samba` container has a fixed IP (`172.20.0.11`) on the
  `proxy` network and publishes no host ports; VPN clients reach it directly
  on port 445 through the tunnel, via the `nas.<domain>` DNS record.
- **Cockpit is the one non-Docker service.** It administers the host itself,
  so it runs natively and is bound to the `proxy` bridge gateway
  (`172.20.0.1`) instead of all interfaces. Traefik reaches it through a
  file-provider route.

---

## Files and folders

The Compose project lives in the `services` folder (Compose uses the folder
name as the project name, so **always run `docker compose` from this
folder**).

```
services/
├── docker-compose.yml     # all service definitions
├── .env                   # secrets and settings (chmod 600, never commit)
├── .env.example           # template for .env
├── README.md              # this file
├── s3-backup/             # weekly locked off-site backup (see s3-backup/README.md)
├── homepage/              # Homepage config (mounted at /app/config)
│   ├── services.yaml      # tiles shown on the dashboard
│   ├── docker.yaml        # how Homepage reaches Docker (via socket-proxy)
│   └── ...                # other files Homepage creates on first start
├── traefik-dynamic/       # Traefik file-provider routes (non-Docker services)
│   └── cockpit.yml        # routes cockpit.<domain> to the host's Cockpit
├── samba/                 # Samba config (mounted into the samba container)
│   ├── smb.conf           # global settings and the [Storage] share
│   ├── users.conf         # SMB users and passwords (chmod 600, never commit)
│   └── users.conf.example # template for users.conf
└── data/                  # all persistent data (BACK THIS UP)
    ├── wg-easy/           # WireGuard keys, clients, wg-easy database
    ├── traefik/           # acme.json (certificates)
    ├── partdb/            # uploads/, public_media/, db/ (SQLite)
    ├── actual/            # Actual Budget server files and budgets
    ├── lubelogger/        # data/ (LiteDB, uploads), keys/ (login cookie keys)
    ├── karakeep/          # data/ (SQLite, assets), meilisearch/ (search index)
    └── grocy/             # config, SQLite database
```

The Samba share's files live **outside** this folder, at `/srv/samba` on the
host (ideally a DigitalOcean block storage volume mounted there). See
[Samba](#samba-file-share).

Cockpit's own configuration lives on the host, outside this folder (see
[Cockpit](#cockpit-host-admin-ui)).

### `.env` variables

| Variable | Purpose |
|---|---|
| `DOMAIN` | Base domain; subdomains are built from it |
| `ACME_EMAIL` | Let's Encrypt account email (expiry notices) |
| `CF_DNS_API_TOKEN` | Cloudflare token (Zone → DNS → Edit) for certificate issuance |
| `WG_HOST` | Public IP of the droplet; written into client VPN configs |
| `WG_ADMIN_USER` / `WG_ADMIN_PASSWORD` | Initial wg-easy login (first start only) |
| `TZ` | Timezone for Part-DB and Homepage |
| `CURRENCY` | Part-DB base currency |
| `KARAKEEP_NEXTAUTH_SECRET` | Karakeep login session secret (random) |
| `KARAKEEP_MEILI_MASTER_KEY` | Key shared by Karakeep and its Meilisearch (random) |
| `KARAKEEP_DISABLE_SIGNUPS` | `true` once your own Karakeep account exists |

---

## How a request reaches a service

Example: opening `https://home.<domain>` with the VPN connected.

1. **DNS:** the browser looks up `home.<domain>`. The Cloudflare wildcard
   record `*` answers `172.20.0.10`.
2. **VPN routing:** `172.20.0.0/24` is in the client's WireGuard
   `AllowedIPs`, so the packet goes through the tunnel to the droplet.
3. **wg-easy:** decrypts the packet and NATs (masquerades) it out of its
   `eth0` interface into the `proxy` Docker network. Services therefore see
   wg-easy's container IP as the client address, not your VPN IP.
4. **Traefik:** receives the HTTPS request at `172.20.0.10:443`, terminates
   TLS with the wildcard certificate, and matches the hostname against its
   routers.
5. **Router match:** the router built from Homepage's labels matches
   `Host(home.<domain>)`, so Traefik forwards the request to the `homepage`
   container on port 3000.

Plain HTTP (port 80) is redirected to HTTPS by Traefik globally.

---

## Networking and IP plan

| Network | Subnet | Purpose |
|---|---|---|
| `proxy` | `172.20.0.0/24` | Traefik and every web service; VPN traffic enters here |
| `socket` | `172.20.1.0/24` | `internal: true`; only connects the socket proxy to its clients |
| `backupstatus` | `172.20.2.0/24` | `internal: true`; Homepage ↔ backup-status |
| `karakeep` | `172.20.3.0/24` | `internal: true`; Karakeep ↔ its Meilisearch |
| `karakeep-crawl` | `172.20.4.0/24` | Karakeep ↔ its headless Chrome; has internet access, not on `proxy` |
| WireGuard | `10.8.0.0/24` | VPN client addresses (wg-easy default) |

Address allocation in `proxy`:

| Range | Use |
|---|---|
| `172.20.0.1` | Docker gateway (pinned in `docker-compose.yml`). Cockpit listens here |
| `172.20.0.2`–`.127` | Reserved for fixed IPs |
| `172.20.0.10` | **Traefik (fixed)**. DNS points here, so it must never change |
| `172.20.0.11` | **Samba (fixed)**. The `nas` DNS record points here |
| `172.20.0.128`–`.254` | Automatic IPs for all other containers (`ip_range`) |

Why `ip_range` matters: without it, Docker hands out automatic addresses
from `.2` upward, and whichever container starts first can steal an address
another container is pinned to. That causes the
`failed to set up container networking: Address already in use` error.
Restricting automatic addresses to `.128/25` makes that impossible.

Why the `gateway` is pinned: when `ip_range` is set and no `gateway` is
given, Docker takes the gateway from the start of the range (here
`172.20.0.128`), not `.1`. Cockpit binds to `172.20.0.1`, so the compose
file sets `gateway: 172.20.0.1` explicitly. Changing the gateway means
recreating the network (`docker compose down`, `docker network rm proxy`,
`docker compose up -d`).

Traefik (`.10`) and Samba (`.11`) have fixed IPs. Everything else is reached
by container name.

Why every network has a pinned subnet: a network without one gets a whole
`/16` from Docker's default pool (`172.17.0.0/16`, `172.18.0.0/16`, ...).
When the stack is created from scratch, a network made before `proxy` could
take `172.20.0.0/16`, and `proxy` then fails with `networks have overlapping
IPv4`. Pinning the others to `/24`s inside `172.20.0.0/16` stops Docker
from ever allocating that `/16`. VPN clients only route `172.20.0.0/24`, so
they can't reach the other networks. **Give any new network its own `/24`
(next free: `172.20.5.0/24`).**

> **Changing the subnet** (e.g. if your home LAN also uses `172.20.x.x`):
> update all of these together:
> the `subnet`, `ip_range` and `gateway` in `docker-compose.yml` (and the
other networks' subnets, if you move away from `172.20.x.x`); Traefik's
> and Samba's `ipv4_address`; Part-DB's `TRUSTED_PROXIES`; Samba's
> `hosts allow` in `samba/smb.conf`; Cockpit's `ListenStream`
> (systemd override) and the URL in `traefik-dynamic/cockpit.yml`; the host
> firewall rule for Cockpit; the Cloudflare `*` and `nas` records;
> and the `AllowedIPs` in wg-easy's admin UI (*not* `INIT_ALLOWED_IPS`, which
> only applies on first start). Then re-download or update each client
> config. Recreate the network with `docker compose down`,
> `docker network rm proxy`, `docker compose up -d`.

---

## DNS and certificates

### Cloudflare records

| Type | Name | Value | Proxy status |
|---|---|---|---|
| A | `*` | `172.20.0.10` | **DNS only** (grey cloud) |
| A | `nas` | `172.20.0.11` | **DNS only** (grey cloud) |
| A | `vpn` *(optional)* | droplet public IP | DNS only |

- The wildcard covers every subdomain, so **new web services don't need new
  DNS records**. The exception is anything not routed by Traefik, like Samba:
  the wildcard would send `nas.<domain>` to Traefik, which doesn't speak SMB,
  so `nas` has its own record pointing straight at the Samba container.
- Publishing a private IP in public DNS is harmless: it's only reachable by
  someone on the VPN.
- If `WG_HOST` is a hostname rather than an IP, it must have its own
  specific record pointing to the public IP (a specific record overrides the
  wildcard).
- The orange-cloud proxy must stay **off**: Cloudflare can't proxy to a
  private IP.

### Certificates

Traefik obtains `<domain>` + `*.<domain>` from Let's Encrypt using the
**DNS-01 challenge**: it creates a temporary TXT record via the Cloudflare
API to prove domain ownership. This works even though the server isn't
publicly reachable. Renewal is automatic.

- Stored in `data/traefik/acme.json` (must stay `chmod 600`; Traefik
  creates it that way).
- Using one wildcard means individual subdomain names don't appear in public
  certificate transparency logs.
- Watch issuance or renewal: `docker logs traefik 2>&1 | grep -i acme`
- If the Cloudflare token is rotated, update `.env` and run
  `docker compose up -d traefik`.

---

## How Traefik routing works (labels)

Traefik watches Docker (via the socket proxy) and builds its routing table
from **labels** on each container. Example (Homepage):

```yaml
labels:
  - traefik.enable=true
  - traefik.http.routers.homepage.rule=Host(`home.${DOMAIN}`)
  - traefik.http.routers.homepage.entrypoints=websecure
  - traefik.http.services.homepage.loadbalancer.server.port=3000
```

| Label | Meaning |
|---|---|
| `traefik.enable=true` | Opt in. Traefik ignores containers without it (`exposedbydefault=false`) |
| `routers.<name>.rule` | Which requests match. **This ties the subdomain to the container** |
| `routers.<name>.entrypoints=websecure` | Listen on HTTPS (443) only |
| `services.<name>.loadbalancer.server.port` | Port *inside* the container to forward to |

- `<name>` is just an identifier; it must be unique across the stack.
- `${DOMAIN}` is substituted from `.env` by Compose.
- TLS and the certificate are applied globally to the `websecure`
  entrypoint, so services don't need TLS labels.
- Traefik only routes to containers that are **running** and, if they have a
  health check, **healthy**. A container in `health: starting` (e.g. wg-easy
  right after a restart) won't appear on the dashboard for a short while.
  That's expected.

The Traefik dashboard (`https://traefik.<domain>`) shows every router, its
rule, and which container it points to. It's the quickest way to check
routing.

The global Traefik settings (entrypoints, certificate resolver, Docker
provider) are the `command:` flags on the `traefik` service.

Things that aren't Docker containers (currently only Cockpit) are routed
with the **file provider** instead: Traefik loads every YAML file in
`traefik-dynamic/` (mounted at `/dynamic`) and watches it for changes. The
domain is written literally in these files, because Traefik doesn't
substitute `${DOMAIN}` in them.

Samba is neither: Traefik only routes HTTP(S) by hostname, and SMB has no
hostname to route on (it's TCP 445, no SNI), so it bypasses Traefik entirely.

---

## The services in detail

### wg-easy (WireGuard)

- Image: `ghcr.io/wg-easy/wg-easy:15`
- Ports: `51820/udp` public (VPN); `127.0.0.1:51821` (admin UI on localhost,
  for SSH-tunnel access only).
- `INIT_*` variables run an unattended setup **on the very first start
  only**. After that, all settings (DNS, AllowedIPs, port, etc.) live in the
  admin UI and in `data/wg-easy/`. Changing `INIT_*` later does nothing
  unless `data/wg-easy/` is deleted (which also deletes all clients and
  keys).
- `INSECURE=true` allows the UI over plain HTTP. That's acceptable because
  the UI is only ever reached via Traefik (HTTPS) or a localhost SSH tunnel.
- Client DNS is `1.1.1.1` / `1.0.0.1`.
- Needs `NET_ADMIN` and `SYS_MODULE` capabilities and IP-forwarding sysctls
  to manage the WireGuard interface and NAT.

### Traefik (reverse proxy)

- Image: `traefik:v3`, fixed IP `172.20.0.10`, no published ports.
- Talks to Docker via `tcp://socket-proxy:2375`.
- Uses the `cloudflare` certificate resolver for the wildcard certificate.
- Also loads static routes from `./traefik-dynamic` (flag
  `--providers.file.directory=/dynamic`, mounted read-only at `/dynamic`).

### socket-proxy

- Image: `tecnativa/docker-socket-proxy`
- Exposes only the read-only container-listing parts of the Docker API
  (`CONTAINERS=1`, `POST=0`) on the internal `socket` network.
- The HAProxy warnings in its logs (missing timeouts, chroot, running as
  root) are normal for this image and harmless.

### Part-DB

- Image: `jbtronics/part-db1:latest`, SQLite database in
  `data/partdb/db/app.db`.
- `DB_AUTOMIGRATE=true` runs database migrations automatically on start
  (including after upgrades).
- `TRUSTED_PROXIES=172.20.0.0/24` lets it trust Traefik's forwarded headers
  (correct HTTPS URLs and redirects).
- The initial admin password is printed in `docker logs partdb` on first
  start. To reset it:
  ```bash
  docker exec --user=www-data -it partdb php bin/console partdb:users:set-password admin
  ```

### Actual Budget

- Image: `actualbudget/actual-server:latest`, data in `data/actual/`.
- Requires HTTPS to work in the browser, which Traefik provides.
- The server password is set in the web UI on first visit.

### Homepage

- Image: `ghcr.io/gethomepage/homepage:latest`, config in `homepage/`.
- `HOMEPAGE_ALLOWED_HOSTS` **must match its subdomain**, or it rejects
  requests.
- `HOMEPAGE_VAR_DOMAIN` makes `{{HOMEPAGE_VAR_DOMAIN}}` usable in its
  YAML files, so links follow the `DOMAIN` setting.
- Container status dots come from `docker.yaml` (→ socket-proxy) plus
  `server:` / `container:` on each tile in `services.yaml`.
- Config changes are picked up automatically; just refresh the page.

### Samba (file share)

- Image: `dockurr/samba:4.22.6` (pinned), fixed IP `172.20.0.11`, **no published
  ports**. Reached by VPN clients directly on TCP 445 at `nas.<domain>`; this
  works without any client changes because `172.20.0.0/24` is already in their
  `AllowedIPs`.
- **Connect:** Windows `\\nas.<domain>\Storage`; macOS/Linux
  `smb://nas.<domain>/Storage`. Log in with a user from `samba/users.conf`.
- **Config** is two files in `samba/`, both mounted into the container:
  - `smb.conf`: global settings (SMB3 minimum, SMB encryption "desired", no
    guest access, no NetBIOS or printing, `hosts allow` limited to the proxy
    subnet) and the `[Storage]` share, which only members of the `smbusers`
    group can use.
  - `users.conf`: `username:UID:group:GID:password` per line, created from
    `users.conf.example`. It holds plaintext passwords, so `chmod 600` and
    never commit it. After editing it, run
    `docker compose up -d --force-recreate samba`.
- **Storage** is `/srv/samba` on the host, mounted at `/storage`. It's owned by
  UID/GID `1100`, matching the `smbusers` group in `users.conf`. It's
  backed up weekly with everything else on the volume by
  [`s3-backup`](s3-backup/README.md).
- **Every client looks the same.** wg-easy NATs VPN traffic, so Samba sees one
  source address for all users. Access control is by SMB login, not by IP.
- **Check the config** after editing `smb.conf`:
  `docker exec samba testparm -s`

### dufs (read-only web view of the share)

A web page for browsing the Samba share and downloading single files (or a
folder as a `.zip`), without SSH or syncing the whole share. It has a search
box too.

- Image: `sigoden/dufs:v0.47.0` (pinned), at `https://share.<domain>` via
  Traefik. No published ports.
- **No login.** The VPN is the only gate, so every device with a VPN client
  config can read the whole share. This is different from Samba, which needs
  an SMB login. To add a password later, see dufs's `--auth` option.
- **Read-only, three ways.** Each one would stop writes even if the others
  failed:
  1. dufs only accepts uploads, deletes or moves when started with
     `--allow-upload` / `--allow-delete` (or `--allow-all`). None are set.
  2. The share is mounted `:ro` at `/srv`, so the kernel refuses writes.
  3. It runs as `65534:1100` (`nobody`, in the share's group). The share is
     `2770`/`660` and owned by `1100:1100`, so group membership gives read
     access and nothing else is owned by the process. The container also has
     a read-only root filesystem, no capabilities and `no-new-privileges`.
- **Options** are the `command:` flags in `docker-compose.yml`:
  `--allow-search`, `--allow-archive` (folder zips, built on the fly) and
  `--hidden=.DS_Store,._*` (macOS clutter). Symlinks that point outside the
  share are not followed (no `--allow-symlink`).
- **Stateless:** no config files or database, so nothing to back up.
- It also answers WebDAV, read-only for the same reasons, so
  `https://share.<domain>` can be mounted in Finder (Go → Connect to Server)
  or Explorer as a read-only drive.
- A file that isn't group-readable (mode `600`, e.g. some old `._*` files) is
  hidden from listings or gives "forbidden". `sync.sh` sets `660` on
  everything it copies.

### LubeLogger (vehicle log)

- Image: `ghcr.io/hargata/lubelogger:latest`, data in `data/lubelogger/`
  (`data/` holds the LiteDB database and uploaded documents; `keys/` holds
  the ASP.NET keys that sign login cookies, so logins survive restarts).
- `LC_ALL` / `LANG` are `en_GB.UTF-8`, which sets £ and dd/mm/yyyy.
- **Login is off by default.** Open Settings → *Enable Authentication* and
  set a username and password on first visit.

### Karakeep (bookmarks)

Three containers:

- `karakeep` (`ghcr.io/karakeep-app/karakeep:release`): the app, the only
  one on the `proxy` network. Data (SQLite, saved pages, screenshots) in
  `data/karakeep/data/`.
- `karakeep-chrome` (`ghcr.io/karakeep-app/karakeep-chrome:release`):
  headless Chrome that fetches each bookmarked page for screenshots and
  archived content. It's on its own `karakeep-crawl` network, which has
  internet access but **not** the `proxy` network, so bookmarking an
  internal URL (e.g. `http://partdb`) can't make Chrome reach other services.
- `karakeep-meilisearch` (`getmeili/meilisearch:v1.55.0`, pinned): the
  full-text search index, in `data/karakeep/meilisearch/`, on the internal
  `karakeep` network only. The index can be rebuilt from Karakeep's data
  (Admin → Background jobs → reindex), so it isn't precious.
- Needs `KARAKEEP_NEXTAUTH_SECRET` and `KARAKEEP_MEILI_MASTER_KEY` in `.env`
  (`docker compose` refuses to start without them). Generate each with
  `openssl rand -base64 36 | tr -dc 'A-Za-z0-9'`.
- **Signups:** the first account created is the admin. After that, set
  `KARAKEEP_DISABLE_SIGNUPS=true` in `.env` and `docker compose up -d
  karakeep`, otherwise any VPN device can register.
- **Memory:** Chrome and Meilisearch are the heaviest containers in the
  stack (several hundred MB together). Check `docker stats` after starting.
- AI auto-tagging (`OPENAI_API_KEY` / `OLLAMA_BASE_URL`) is not set up.
- **Upgrading Meilisearch:** bump the tag deliberately, to the version
  Karakeep's own `docker-compose.yml` uses. If it won't start on the old
  index, stop it, delete `data/karakeep/meilisearch/`, start it, and
  reindex from Karakeep's admin page.

### Grocy (groceries / household)

- Image: `lscr.io/linuxserver/grocy:latest`, data in `data/grocy/`.
- **Default login is `admin` / `admin`.** Change it on first visit (user
  menu → Change password), or create your own user and delete `admin`.
- Currency, locale and other server settings live in
  `data/grocy/data/config.php` (e.g. `Setting('CURRENCY', 'GBP');`).
  Restart the container after editing it.

### Cockpit (host admin UI)

The one service that does **not** run in Docker. Cockpit is a web UI for
administering the host itself (logs, updates, storage, networking, a
terminal), so it runs natively from the Ubuntu package under systemd
(`cockpit.socket`) rather than in a container.

- **URL:** `https://cockpit.<domain>` (via Traefik), or directly at
  `https://172.20.0.1:9090` (self-signed certificate warning). The direct
  address doesn't depend on Traefik or the Docker services, so it's a handy
  fallback when something in the stack is broken.
- **Bound to `172.20.0.1:9090` only**, the host's address on the `proxy`
  bridge. It's reachable from the host, from containers on `proxy`, and from
  VPN clients (their traffic for `172.20.0.0/24` goes through the tunnel). It
  is not reachable from the LAN or the internet. Cockpit's default is all
  interfaces on port 9090, so don't remove the override below.
- **Login** is a host account. A sudo-capable user gets what is effectively a
  root shell, so use a strong password.
- **Updates** come with the host's packages (`apt upgrade`), not Docker.

Its configuration lives in three places. The first two are on the host,
outside this folder:

`/etc/systemd/system/cockpit.socket.d/override.conf` (create it with
`sudo systemctl edit cockpit.socket`):

```ini
[Socket]
ListenStream=
ListenStream=172.20.0.1:9090
FreeBind=yes
```

`FreeBind=yes` lets the socket start at boot before Docker has created the
bridge. A side effect: `ss` shows the listener even if the address doesn't
exist, so also confirm with `ip -br addr | grep 172.20.0.1`.

`/etc/cockpit/cockpit.conf` (use the real domain; `Origins` is required for
websockets behind a proxy, and `AllowUnencrypted` is needed because Traefik
talks plain HTTP to Cockpit over the bridge):

```ini
[WebService]
Origins = https://cockpit.<domain> wss://cockpit.<domain>
ProtocolHeader = X-Forwarded-Proto
AllowUnencrypted = true
```

`traefik-dynamic/cockpit.yml` (in this folder; real domain again):

```yaml
http:
  routers:
    cockpit:
      rule: Host(`cockpit.<domain>`)
      entryPoints: [websecure]
      service: cockpit
  services:
    cockpit:
      loadBalancer:
        servers:
          - url: http://172.20.0.1:9090
```

Traefik's compose entry needs `--providers.file.directory=/dynamic` in
`command:` and `- ./traefik-dynamic:/dynamic:ro` under `volumes:`.

To apply after changes:

```bash
sudo systemctl daemon-reload && sudo systemctl restart cockpit.socket
docker compose up -d traefik     # only needed when the flag/volume changed;
                                 # edits to files in traefik-dynamic/ are live
```

If the host firewall is active (e.g. ufw), the proxy subnet must be allowed
to reach Cockpit, since Traefik's requests arrive from the bridge:

```bash
sudo ufw allow from 172.20.0.0/24 to any port 9090 proto tcp
```

---

## First-time setup

For rebuilding from scratch (e.g. on a new droplet).

1. **Droplet:** install Docker with the Compose plugin. Set the firewall
   (DigitalOcean Cloud Firewall preferred) to allow inbound **22/tcp** and
   **51820/udp** only.
2. **Cloudflare:** create the DNS records above and an API token from the
   *Edit zone DNS* template, scoped to the domain.
3. **Config:** copy this folder to the droplet, then:
   ```bash
   cp .env.example .env && chmod 600 .env   # then edit .env
   docker compose up -d
   ```
4. **First VPN client:** the wg-easy UI isn't reachable before you're on the
   VPN, so tunnel to it over SSH:
   ```bash
   ssh -L 51821:127.0.0.1:51821 you@<droplet-ip>
   ```
   Open `http://localhost:51821`, log in, create a client, and scan the QR
   code or import the `.conf`.
5. **Connect** and open the service URLs. The first certificate can take a
   minute or two to issue.
6. **App setup:** set the Actual server password; log in to Part-DB with the
   password from its logs and change it. (LubeLogger, Karakeep and Grocy
   are in step 10.)
7. **Cockpit (host admin):** `sudo apt install cockpit`, then create the
   override, `cockpit.conf` and `traefik-dynamic/cockpit.yml` described in
   [Cockpit](#cockpit-host-admin-ui). These are the only parts of the
   setup outside the Compose project.

8. **Samba (file share):**
   ```bash
   sudo mkdir -p /srv/samba                  # or mount a block storage volume here first
   sudo chown 1100:1100 /srv/samba && sudo chmod 2770 /srv/samba
   cp samba/users.conf.example samba/users.conf && chmod 600 samba/users.conf
   # edit samba/users.conf: set a real username and password
   docker compose up -d samba
   ```
   `users.conf` must exist **before** `docker compose up`, or Docker creates a
   directory with that name instead. Then add the Cloudflare record
   `A nas → 172.20.0.11` (DNS only) and test from a VPN-connected device (see
   [Samba](#samba-file-share)).

9. **dufs (web view of the share):** needs nothing beyond step 8:
   `docker compose up -d dufs`, then open `https://share.<domain>`.

10. **LubeLogger, Karakeep, Grocy:** add the `KARAKEEP_*` values to `.env`
    (see [Karakeep](#karakeep-bookmarks)), `docker compose up -d`, then:
    enable authentication in LubeLogger's Settings; create your Karakeep
    account and set `KARAKEEP_DISABLE_SIGNUPS=true`; change Grocy's
    `admin` / `admin` password and set its currency in `config.php`.

When restoring from a backup instead, put `data/`, `homepage/` and `samba/` back
before step 3. Existing VPN clients keep working if `data/wg-easy/` is
restored and the droplet keeps the same public IP (otherwise update the
host in the wg-easy admin UI and re-download client configs).

---

## Day-to-day operations

### Applying changes

```bash
docker compose up -d
```

This compares the file with what's running and recreates **only** the
containers whose config changed. No `down` is needed. Use `down` only when
changing network definitions, and then also run `docker network rm proxy`
before `up`.

### Adding a VPN client

Open `https://wg.<domain>` → new client → scan the QR code or download the
config. One client per device.

### Changing a subdomain

1. Edit the `Host(...)` rule in that service's labels.
2. For Homepage, also update `HOMEPAGE_ALLOWED_HOSTS`.
3. Update the link in `homepage/services.yaml` and the table at the top of
   this file.
4. `docker compose up -d`

No DNS or certificate changes are needed: the wildcard covers it.

Cockpit is the exception to the label-based steps above: its hostname is
written literally in `traefik-dynamic/cockpit.yml` and in the `Origins`
line of `/etc/cockpit/cockpit.conf`, so update both (and restart
`cockpit.socket`).

### Adding a new service

1. Add it to `docker-compose.yml`, on the `proxy` network, **without** a
   fixed IP:
   ```yaml
     myapp:
       image: example/myapp:latest
       container_name: myapp
       restart: unless-stopped
       volumes:
         - ./data/myapp:/data
       networks:
         - proxy
       labels:
         - traefik.enable=true
         - traefik.http.routers.myapp.rule=Host(`myapp.${DOMAIN}`)
         - traefik.http.routers.myapp.entrypoints=websecure
         - traefik.http.services.myapp.loadbalancer.server.port=8080
   ```
2. Do **not** add a `ports:` section; that would expose it on the droplet's
   public IP, bypassing the VPN. (Non-HTTP services such as Samba can't use
   Traefik labels: give them a fixed IP in the `.2`-`.127` range and their own
   specific DNS record instead.)
3. If the app has a "trusted proxies" or "base URL" setting, set it
   (proxies: `172.20.0.0/24`; URL: `https://myapp.<domain>`).
4. Optionally add a tile in `homepage/services.yaml`.
5. `docker compose up -d`, then check the Traefik dashboard for the new
   router.

### Adding a Samba user

Add a line to `samba/users.conf` (same group `smbusers` and GID `1100`, a new
unique UID such as `1101`), then:

```bash
docker compose up -d --force-recreate samba
```

### Updating images

```bash
docker compose pull
docker compose up -d
docker image prune -f      # remove old image versions
```

Back up first. Check release notes for breaking changes, especially wg-easy
(pinned to major version 15) and Traefik (pinned to v3). Samba is pinned to an
exact version (`dockurr/samba:4.22.6`), so `docker compose pull` won't update
it: bump the tag in `docker-compose.yml` yourself, now and then, to pick up
Samba security fixes. dufs is pinned the same way (`sigoden/dufs:v0.47.0`),
and so is Karakeep's Meilisearch (see [Karakeep](#karakeep-bookmarks) before
bumping it). Part-DB migrates
its database automatically on start. Cockpit isn't a container; it updates
with the host (`sudo apt upgrade`).

### Backups

See [Backups and restore](#backups-and-restore) for the full guide. Quick
manual backup:

```bash
sudo systemctl start s3-backup
```

### Useful commands

```bash
docker compose ps                     # status of all services
docker compose logs -f <service>      # follow a service's logs
docker compose restart <service>      # restart one service
docker exec wg-easy wg show           # live WireGuard peers and handshakes
docker exec samba testparm -s         # validate and print the effective Samba config
ss -tlnp | grep 9090                  # Cockpit should be bound to 172.20.0.1 only
docker network inspect proxy --format '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{"\n"}}{{end}}'
```

## Backups and restore

Backups are handled by [`s3-backup/`](s3-backup/README.md): a weekly,
encrypted, full backup of `/mnt/vol_share_seblo` (app data **and** the Samba
share) to an S3 bucket in London with **Object Lock**. The droplet's keys can
only upload, so even someone with root on the droplet can't read, change or
delete existing backups. Status shows on Homepage (**Off-site backup** tile);
clicking the tile opens the service in Cockpit, where **Start** runs a backup
now.

Full setup, restore and disaster-recovery steps:
[s3-backup/README.md](s3-backup/README.md).

Quick reference:

```bash
sudo systemctl start s3-backup              # run a backup now
journalctl -u s3-backup -n 50               # its log
cat /var/lib/s3-backup/status/status.json   # what Homepage shows
```

Restores run from any machine with the **restore** keys and the age private
key (both only in the password manager), never with the droplet's keys:

```bash
./s3-backup/s3-restore.sh list    --bucket <bucket> --profile backup-restore
./s3-backup/s3-restore.sh verify  --latest --bucket <bucket> --profile backup-restore --identity key.txt
./s3-backup/s3-restore.sh restore --latest --bucket <bucket> --profile backup-restore --identity key.txt --dest /mnt/restore
```

**Not in the backup:** `.env` and `samba/users.conf` (keep copies in the
password manager), the repo itself (it's in git), and Cockpit's host config.

**Containers keep running during the backup.** A SQLite database written
mid-backup could be captured inconsistently, and tar flags changed files as
a warning on the tile. For a guaranteed-consistent copy of one app, stop it
and run a backup by hand.

**Extra layers (optional):** DigitalOcean droplet backups/snapshots give a
quick whole-machine rollback, and Actual Budget's own export (Settings →
Export data) gives a portable budget copy. Neither replaces the off-site,
locked backup.

---

## Troubleshooting

### `failed to create network proxy: ... networks have overlapping IPv4`

Another Docker network already holds an address range that overlaps
`172.20.0.0/24`. Find it:

```bash
docker network ls -q | xargs docker network inspect \
  --format '{{.Name}} {{range .IPAM.Config}}{{.Subnet}} {{end}}'
```

If it's one of this stack's networks (from before subnets were pinned),
`docker compose down`, `docker network rm <name>`, then `docker compose up -d`.
If it belongs to something else, remove it or move it to another range.

### `failed to set up container networking: Address already in use`

Usually a container IP collision on the `proxy` network.

1. See which container is stuck in `Created`: `docker compose ps -a`
2. Check the IP layout with the `network inspect` command above. Automatic
   IPs should all be **.128 or higher**; only Traefik should be below that
   (at `.10`). If other containers have low addresses, the `ip_range` isn't
   in effect:
   ```bash
   grep -n -E 'ip_range|ipv4_address|gateway' docker-compose.yml
   ```
   This should print exactly four lines: `ip_range: 172.20.0.128/25`,
   `gateway: 172.20.0.1`, and the `ipv4_address` lines for Traefik
   (`172.20.0.10`) and Samba (`172.20.0.11`). Fix the
   file, then:
   ```bash
   docker compose down && docker network rm proxy && docker compose up -d
   ```
3. If the stuck container is wg-easy and the IPs look right, check the port:
   `sudo ss -tulpn | grep -E '51820|51821'`.
4. Check for duplicate containers from another Compose project (from running
   Compose in a different folder):
   ```bash
   docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Label "com.docker.compose.project"}}'
   ```
5. Last resort: `docker compose down --remove-orphans`,
   `sudo systemctl restart docker`, `docker compose up -d`.

### A subdomain doesn't load

- **VPN connected?** Check for a recent handshake: `docker exec wg-easy wg show`
- **DNS resolves to 172.20.0.10?** `nslookup home.<domain>`. If it doesn't
  resolve on some networks, the router or DNS filter may be blocking private
  IPs in DNS answers (DNS rebind protection). The VPN's `1.1.1.1` DNS
  normally avoids this; check the device isn't overriding DNS.
- **Router on the Traefik dashboard?** If missing: check the container is
  `Up` and healthy, and its labels are present:
  ```bash
  docker inspect <container> --format '{{json .Config.Labels}}' | tr ',' '\n' | grep traefik
  ```
  A YAML indentation slip can silently drop labels: `labels:` must line up
  with `networks:`. Right after a restart, wait for health checks to pass.
- **Certificate warning?** Check `docker logs traefik 2>&1 | grep -i acme`
  for Cloudflare token or rate-limit errors.

### Cockpit doesn't load

Work from the inside out:

1. **Is the address on the host?** `ip -br addr | grep 172.20.0.1` must show
   it on a `br-...` interface. If not, the `proxy` network has a different
   gateway (`docker network inspect proxy --format '{{json .IPAM.Config}}'`),
   usually because `gateway:` isn't pinned or the network wasn't recreated
   after pinning it. `ss -tlnp | grep 9090` is **not** proof: with `FreeBind`
   it shows the listener even when the address doesn't exist.
2. **Does it answer on the host?** `curl -kI https://172.20.0.1:9090`
3. **Can containers reach it?**
   `docker run --rm --network proxy curlimages/curl -kI https://172.20.0.1:9090`.
   A timeout here (when step 2 works) means the host firewall; see the ufw
   rule in the [Cockpit](#cockpit-host-admin-ui) section.
4. **Is Traefik routing it?** The dashboard should list a `cockpit@file`
   router. If not, check the file provider flag and volume, that
   `traefik-dynamic/cockpit.yml` exists, and `docker logs traefik --tail 50`.
5. **Page loads but login or the websocket fails?** The `Origins` line in
   `/etc/cockpit/cockpit.conf` must match the hostname exactly.

### Can't connect to the Samba share

Work from the inside out:

1. **Is it running?** `docker compose ps samba` and
   `docker compose logs --tail 50 samba`. If it exited right away, check that
   `samba/users.conf` exists as a **file** (not a directory) and that
   `docker exec samba testparm -s` parses without errors.
2. **Does the name resolve to `172.20.0.11`?** `nslookup nas.<domain>`. If it
   returns `172.20.0.10`, the `nas` record is missing and the wildcard is
   answering (that's Traefik, which doesn't speak SMB).
3. **Can you reach port 445 over the VPN?** From a connected device, e.g.
   `nc -vz 172.20.0.11 445`. A timeout usually means the VPN isn't up. Also
   check that the device (or its network) doesn't block outbound 445.
4. **"Access denied" or login loops?** Check the username and password in
   `users.conf`, and that the folder is owned by `1100:1100`
   (`ls -ldn /srv/samba`). On Windows, use the user name only (no domain
   prefix) and disconnect old mappings (`net use * /delete`) before retrying.
5. **Connects but can't write?** Same ownership check, and that the user is in
   the `smbusers` group with GID `1100` in `users.conf`.

### Homepage shows "Host validation failed"

`HOMEPAGE_ALLOWED_HOSTS` doesn't match the subdomain you're using.

### Part-DB redirects to `http://` or wrong URLs

Check `TRUSTED_PROXIES` covers the `proxy` subnet.

---

## Security notes

- Only **22/tcp** and **51820/udp** should be open inbound. Docker-published
  ports bypass `ufw`, which is why no service except wg-easy publishes a
  port and the wg-easy UI binds to `127.0.0.1` only. Prefer the DigitalOcean
  Cloud Firewall, which sits outside the droplet and can't be bypassed by
  Docker.
- **Cockpit** is a native host service, so the Docker/ufw port-publishing
  issue above doesn't apply, but it must never listen on a public address
  (its default is all interfaces on 9090). It's bound to `172.20.0.1`;
  verify with `ss -tlnp | grep 9090`. A Cockpit login is effectively root on
  the host, so use a strong password.
- **Samba** must never get a `ports:` section: SMB (445) on the droplet's
  public IP would bypass `ufw`. It's only reachable at its fixed IP on the
  `proxy` network, i.e. through the VPN, and `smb.conf` has no guest access
  and allows only the proxy subnet. Treat the `users.conf` passwords like
  any other secret.
- **dufs** (`share.<domain>`) has no login, so anyone on the VPN can read
  the whole share. Keep it read-only: never add `--allow-upload`,
  `--allow-delete` or `--allow-all`, and keep the share mounted `:ro`.
- **LubeLogger** has no login until you enable it, and **Grocy** starts
  with `admin` / `admin`. Set both up straight away (anyone on the VPN can
  reach them).
- **Karakeep** lets anyone sign up until `KARAKEEP_DISABLE_SIGNUPS=true`.
  Its headless Chrome fetches arbitrary URLs from the internet, so it is
  kept off the `proxy` network; don't add it there.
- Consider restricting SSH to key-only auth (and ideally to known IPs).
- `.env`, `samba/users.conf`, `/etc/s3-backup/`, `data/wg-easy/` and `data/traefik/acme.json` contain secrets. Keep
  them out of git and out of unencrypted backups.
- Anyone with a VPN client config can reach every service. Revoke lost or
  old devices in the wg-easy UI, and keep strong passwords on each app,
  since the VPN is the outer layer, not the only one.
- All services see wg-easy's container IP as the client address (because of
  NAT), so per-user IP restrictions inside apps won't distinguish VPN
  clients.
