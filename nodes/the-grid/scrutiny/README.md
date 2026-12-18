# Scrutiny (the-grid): disk health of the homelab

Scrutiny keeps the S.M.A.R.T. history of each disk and compares it with the failure rates of
Backblaze. It is the "disks" part of Sauron (`PLANS/PLAN-SAURON.md`). Beszel watches the hosts and
Uptime Kuma watches the services.

| Item | Value |
|---|---|
| Image | `ghcr.io/analogj/scrutiny:v0.11.0-omnibus` (pinned by digest) |
| Web and API | `198.51.100.20:8085` (Tailscale IP only), route `scrutiny.homelab.example` (private, `remote_ip`) |
| Data | `/srv/docker/scrutiny/config`, `/srv/docker/scrutiny/influxdb` |
| Login | **None.** The API can delete a device. Never publish the port on another IP. |
| Telegram | `notify-telegram.sh`, shared bot "Ops", uniform header (`CENSIMENTO-BOT-TELEGRAM.md`) |

## The three collectors

All collectors send their data to the hub once a day. The hub groups the disks by host ID.

| Host | Host ID | Collector | Time | Disks |
|---|---|---|---|---|
| the-grid | `the-grid` | inside this omnibus container | 11:12 | 1 NVMe (`/dev/nvme0`) |
| scope | `scope` | `nodes/scope/scrutiny-collector/` (container) | 11:34 | 1 SATA SSD behind a USB bridge (`-d sat`) |
| ARCADE | `ARCADE` | `tools/scrutiny-windows/` (Windows binary, Scheduled Task as SYSTEM) | 11:41 | 10 disks (4 SATA, 3 NVMe, 3 USB) |

The host ID is also the key of the host emoji in `notify-telegram.sh`. If you change an ID, change
the script too.

## Alerts

Scrutiny sends a notification for these events (`SCRUTINY_FAILURE_TYPE`):

| Event | Status | Meaning |
|---|---|---|
| `SmartFailure` | 🔴 | The disk failed its own S.M.A.R.T. test. Replace it. |
| `ScrutinyFailure` | ⚠️ | An attribute is above the Backblaze failure threshold. Watch the disk and make sure of the backup. |
| `CollectorError` | ⚠️ | smartctl cannot read a disk. Look at the log of the collector. |
| `MissedUpload` | ⚠️ | A collector did not send data in time (`notify.on_missed_upload`, default on). Example: ARCADE was off at 11:41. |

The bot token is never in the environment of the container. The notify URL is
`script:///opt/scrutiny/notify/notify-telegram.sh`. The script reads the token and the chat ID from
`/run/secrets/telegram` (read-only bind of `/srv/docker/_secrets/telegram`). It gives them to `curl`
on stdin, not in the arguments. Reason: a `telegram://` URL holds the token, and
`docker inspect` shows each variable. The image also writes its full environment to `/env.sh` for
cron.

Test of the notification (it sends a message with the status ℹ️):

```bash
# On the-grid. POST with an empty body to the health check of the notifications.
curl -fsS -X POST http://198.51.100.20:8085/api/health/notify
```

## Operations

```bash
# On the-grid, in /home/ops/github/homelab/nodes/the-grid/scrutiny.
# Validate the compose. The output is the exit code only.
docker compose config --quiet
# Logs of the web app and of the collector of the-grid.
docker logs --tail 100 scrutiny
```

Komodo manages the stack (`scrutiny`, Run Directory = this folder). Each Deploy, Restart or
Destroy needs the OK of Faginux (Regola numero uno, rule number one).

`dvb-local` stops the container during the backup (label `stop-during-backup`): InfluxDB must not be
copied while it runs.
