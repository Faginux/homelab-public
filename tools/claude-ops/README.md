# claude-ops: Komodo updates with rollback

`Invoke-ClaudeOps.ps1` is the one path for updates of Komodo stacks by the weekly task
`Docker e Container Update (V4)`. The skill `claude-ops` (`~/.claude/skills/claude-ops/SKILL.md`)
tells Claude how to use it. The plan and the approval are in `PLANS/PLAN-CLAUDE-OPS.md`. The exception
to the Regola numero uno (rule number one) is in `CLAUDE.md`.

## Actions

| Action | What it does | Changes |
|---|---|---|
| `Status` | Lists each service of each stack: image, update flag of Komodo, container status, and if the script can update it | Nothing |
| `Update` | Backup tag on the running image, PullStack and DeployStack of one service, watch for 180 s, automatic rollback if the check fails | Only with `-Execute` |
| `BumpPin` | Patch bump of one **pinned** image. It makes a backup, changes one line of the compose file, commits and pushes to `main`, and updates the-grid. Then it runs PullStack and DeployStack and watches for 180 s. If the check fails, it reverts the commit. `-ToTag` is required. Approved: `uptime-kuma` only (`$PinBumpAllowed`) | Only with `-Execute` |
| `Rollback` | Puts the image of the last saved update back on the tag and deploys the service again | Only with `-Execute` |
| `Restart` | One RestartStack of one service that the script changed in the last 24 h | Only with `-Execute` |

Without `-Execute`, the script does a dry run: it does the checks and shows the steps.

## Why the rollback works without a compose edit

All approved stacks have `auto_pull: false` in Komodo (read on 2026-12-02). Thus DeployStack does
not pull. It uses the image that the local tag points to. The rollback puts the tag back on the
old image ID and deploys the service again. The compose file and the deployed config of Komodo do
not change, so there is no drift. The script refuses a stack with `auto_pull: true`.

Before the pull, the script puts the tag `<repo>:claude-ops-rollback-<yyyyMMddHHmm>` on the old
image, so that the daily image prune of Komodo cannot delete it during the update. The prune
deletes these tags later, because no container uses them.

## Limits in the code

- Komodo requests: `ListStacks`, `GetStack`, `ListStackServices`, `GetUpdate`, `PullStack`,
  `DeployStack` and `RestartStack`. Each execute request has exactly one service. There is no
  Destroy and no write request.
- Only the stacks and services in `$AllowedServices`. Never `bitwarden`, `caveau` or `tdarr`
  (the Tdarr server and node must have the same version).
- Never a database or cache image (postgres, mariadb, mysql, redis, mongo, valkey).
- `Update` takes only images with the tag `latest`. A pinned version or digest goes to `BumpPin`
  (patch bump of an approved image) or into the report as "da aggiornare a mano".
- `BumpPin` needs a clean clone on `main`, in sync with `origin`, on ARCADE and on the-grid, and a
  Komodo stack that runs from the clone on the-grid. It never uses `--force`. It changes exactly one
  line (it checks `git diff --numstat`). A backup command for the stack must run first. The backup
  of `uptime-kuma` is a consistent SQLite copy in `/srv/docker/uptime-kuma/pre-bump/`. Nothing
  deletes these copies: delete the old ones by hand.
- One action at a time: a lock file in `%LOCALAPPDATA%\claude-ops\state`.
- After an automatic rollback, the state file keeps the image ID that failed. The next `Update`
  refuses that same image.
- The container check uses `docker inspect --format` with fixed fields only (status, health,
  restart count, start time, image ID), never the environment.

## Known risk

An app with an internal database can change its schema at the first start of a new version. The
image rollback does not undo that change. Then the restore is from the backup: V4 `dvb-local`
(Monday and Thursday 02:15), the-grid `dvb-local` (Tuesday and Friday 03:00).

## Exit codes

`0` OK (also "no newer image" and dry run), `1` refused or failed before a change, `2` update
failed and rollback OK, `3` rollback failed: Faginux must act.
