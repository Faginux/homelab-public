# Uptime Kuma (the-grid): availability of the services

Uptime Kuma checks each service of the homelab every 60 seconds and sends a Telegram message when
a service goes down or comes back. It is the "services" part of Sauron (`PLANS/PLAN-SAURON.md`).

| Item | Value |
|---|---|
| Image | `louislam/uptime-kuma:2.5.13-rootless` (pinned by digest, user `node`, UID 1000) |
| Web | `198.51.100.20:3001` (Tailscale IP only), route `uptime.homelab.example` (private, `remote_ip`) |
| Status page | `/status/sauron`. Homepage reads it (widget `uptimekuma`). It has no login. |
| Data | `/srv/docker/uptime-kuma/data` (SQLite), owner `ops` (UID 1000) |
| Telegram | in the database of Kuma (Settings > Notifications), shared bot "Ops" |

## One owner for each alert

| What fails | Who sends the alert |
|---|---|
| A host is down, CPU, RAM, disk space, temperature | Beszel (hub on the scope) |
| A service does not answer, a public route fails | Uptime Kuma (this stack) |
| A disk shows S.M.A.R.T. errors | Scrutiny (`nodes/the-grid/scrutiny/`) |

Thus Kuma has no ping monitor for a host. If a host stops, Beszel sends one message, and Kuma
sends one message for each service of that host. Kuma on the-grid and Beszel on the scope watch each
other: monitor "Beszel" below, and the Beszel alert "Status" of the-grid.

## Monitors

The source is the `siteMonitor` list of `nodes/scope/homepage/conf/services.yaml`: when you add a
card there, add a monitor here. All monitors: type HTTP(s), interval 60 s, retries 2, Telegram
notification on. "Public" monitors go through Cloudflare and Caddy, the full path of a visitor.

| Group | Monitor | URL | Notes |
|---|---|---|---|
| Sauron | Scrutiny | `http://198.51.100.20:8085` | |
| Sauron | Beszel | `http://192.0.2.30:8090` | Kuma watches the hub that watches the-grid |
| Sauron | Homepage | `http://198.51.100.30:3000` | |
| Sauron | scope LAN | TCP port `192.0.2.30:22` | Type "TCP Port". The host answers on the LAN. DRAFT: not created yet |
| Sauron | scope Tailscale | TCP port `198.51.100.30:22` | Type "TCP Port". The host answers on the tailnet. DRAFT: not created yet |
| Infrastructure | Komodo | `http://198.51.100.20:9120` | |
| Infrastructure | Glances the-grid | `http://198.51.100.20:61208/healthz` | data of the Homepage panel (Glances 5 uses `/healthz`, not `/api/5/status`) |
| Infrastructure | Glances ARCADE | `http://198.51.100.10:18208/api/4/status` | data of the Homepage panel |
| Media | Plex | `http://192.0.2.10:32400/identity` | |
| Media | Tautulli | `http://198.51.100.20:8181` | |
| Media | Immich | `http://192.0.2.10:2283` | |
| Media | Radarr | `http://192.0.2.10:7878` | |
| Media | Sonarr | `http://192.0.2.10:8989` | |
| Media | Prowlarr | `http://192.0.2.10:9696` | |
| Media | qBittorrent | `http://192.0.2.10:8082` | |
| Media | Cleanuparr | `http://192.0.2.10:11011` | |
| Media | Tdarr | `http://192.0.2.10:8265` | |
| Media | Seerr | `http://198.51.100.20:5055` | |
| Tools | Paperless | `http://198.51.100.20:8010` | |
| Tools | Bitwarden | `http://192.0.2.20:8080/alive` | |
| Tools | Yamtrack | `http://198.51.100.20:8000` | |
| Tools | Spoolman | `http://198.51.100.20:7912` | |
| Public | vault.homelab.example | `https://vault.homelab.example/alive` | Cloudflare + Caddy + CrowdSec |
| Public | immich.homelab.example | `https://immich.homelab.example` | DNS only: checks the public IP and the certificate of Caddy. Certificate expiry alert on, 14 days. |
| Public | seerr.homelab.example | `https://seerr.homelab.example` | Cloudflare + Caddy |
| Jobs | Aggiornamenti container (V4) | push, 50 h | Since 2026-12-25. The task `Docker-Auto-Update` on ARCADE calls the push URL after each complete run (`tools/claude-ops/README.md`). Not on the status page. The push URL is a secret. |

## How to read an alert about the scope

Since 2026-12-23 the `komodo-watchdog` on the scope reaches Komodo through the LAN (split DNS,
`PROBLEMI-E-SOLUZIONI.md` §1.8). It no longer tests the Tailscale link of the scope, and it cannot
report its own host down. Kuma on the-grid watches both:

| "scope LAN" | "scope Tailscale" | Meaning |
|---|---|---|
| down | down | The scope is off, or its network is down. |
| up | down | The scope runs, but Tailscale is logged out or stopped (`PROBLEMI-E-SOLUZIONI.md` §1.6). Run `ssh scope "sudo tailscale up"`. |
| down | up | A LAN problem only. Rare. Check the switch and the cable. |

Alert after 2 failed checks (about 2 minutes). Both monitors use the Telegram notification of Kuma.

## First start (Faginux, by hand)

Do these steps after the first Deploy. The bot token goes only into the UI of Kuma: never into a
file, never in the chat. The labels are those of the English UI of Kuma 2.5. I did not see this
UI before: if a label is different, use the item with the same function and tell Claude.

1. On a device in the tailnet, open `http://198.51.100.20:3001` in the browser.
   The setup page opens. (`uptime.homelab.example` works only after the DNS record exists.)
2. At "Which database would you like to use?", select **SQLite**.
   Then click **Next**. Kuma prepares the database. This can take one minute.
3. In the form "Create your admin account", type a user name and a strong password.
   Save the password in Bitwarden. Then click **Create**. The dashboard opens.
4. Click the profile icon (top right), then **Settings**.
5. In the left menu, click **Notifications**.
6. Click **Setup Notification**. A window opens.
7. At "Notification Type", select **Telegram**.
8. At "Friendly Name", type `Telegram Ops`.
9. At "Bot Token", paste the token of the shared bot "Ops". Take it from Bitwarden.
10. At "Chat ID", type the chat ID of the bot "Ops".
11. Turn on **Default enabled** and **Apply on all existing monitors**.
12. If the form has a "message template" option, leave it off for now and tell Claude. Claude
    will write the template with the uniform header of `CENSIMENTO-BOT-TELEGRAM.md`.
13. Click **Test**. A message must arrive in the Telegram chat of "Ops". If no message
    arrives, check the token and the chat ID, then click **Test** again.
14. Click **Save**.
15. In the top menu, click **Status Pages**, then **New Status Page**.
16. At "Name", type `Sauron`. At "Slug", type `sauron`. Click **Next**.
17. The editor of the page opens. Click **Save** (the monitors come later).
18. Tell Claude when you finish these steps. Claude then makes the monitors of the table above in
    Brave, and adds them to the status page "sauron".

## Operations

```bash
# On the-grid, in /home/ops/github/homelab/nodes/the-grid/uptime-kuma.
docker compose config --quiet   # validate; the output is the exit code only
docker logs --tail 100 uptime-kuma
```

Komodo manages the stack (`uptime-kuma`). Each Deploy, Restart or Destroy needs the OK of Faginux
(Regola numero uno, rule number one). `dvb-local` stops the container during the backup (label
`stop-during-backup`), because the SQLite file must not be copied while Kuma writes to it.
Backup of Kuma 2: only the `data` folder (the JSON backup of Kuma 1 is gone).
