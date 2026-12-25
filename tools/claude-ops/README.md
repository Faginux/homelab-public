# claude-ops: Komodo updates with rollback

`Invoke-ClaudeOps.ps1` is the one path for updates of Komodo stacks by an automatic job. It is the
command line. The engine is `ClaudeOps.psm1`. The skill `claude-ops`
(`~/.claude/skills/claude-ops/SKILL.md`) tells Claude how to use it. The plans are
`PLANS/PLAN-CLAUDE-OPS.md` and `PLANS/PLAN-AUTO-UPDATE.md`. The exceptions to the Regola numero uno
(rule number one) are in `CLAUDE.md`.

## Actions

| Action | What it does | Changes |
|---|---|---|
| `Status` | Lists each service of each stack: image, update flag of Komodo, container status, and if the script can update it. It also lists an open operation | Nothing |
| `Update` | For a floating tag `latest`: PullStack, backup, DeployStack of one service, watch, probe, row counts, automatic rollback | Only with `-Execute` |
| `BumpPin` | Patch bump of one **pinned** image (`-ToTag`). It changes one line of the compose file, commits and pushes to `main`. Then it merges in the live clone, makes the backup, deploys and does the same checks as `Update`. If a step fails, it reverts the commit | Only with `-Execute` |
| `Recover` | Finishes an operation that stopped in the middle (crash, reboot, host away). Run it first in each automatic run | Only with `-Execute` |
| `Rollback` | Puts the image of the last complete update back. The engine then refuses the new image. A service with data also needs `-Data` | Only with `-Execute` |
| `Restart` | One RestartStack of one service that the script changed in the last 24 h | Only with `-Execute` |

`-Digest sha256:...` (`Update` and `BumpPin`) makes the script refuse if the tag now has another image.

Without `-Execute`, the script does a dry run: it does the checks and shows the steps.

## How the script judges an update

1. **Before the change** the container must be healthy, and its HTTP probe must pass. If not, the script refuses.
2. **The watch** takes 180 s for each service (`WatchSeconds` in the catalog). The container must stay `running`, with no restart and with the expected image. If the health is still `starting` or the probe fails, the script waits 120 s more.
3. **The probe** is a test from outside the container: an HTTP address with an expected answer, or a line in the log after the start. A service with no probe has no automatic update.
4. **The data:** for a service with data, the row counts of its main tables must not be lower than in the backup. A healthy container with an empty database is a failure.
5. **One failed SSH call is not a failed service.** Each call has three tries. If the host is away for the full watch, the script does **not** roll back. The operation stays open for `Recover`.

## Rollback

- **Floating tag:** the tag goes back on the old image, then DeployStack. `auto_pull` is `false` in Komodo, so the deploy does not pull.
- **The image prune of Komodo** (`docker image prune -a -f`, each day) deletes the old image, also when it has a second tag. For that reason the script saves the digest and pulls `repo@digest` if the image is not on the host. The earlier backup tags (`claude-ops-rollback-*`) are gone.
- **Pin:** revert in the automation clone, push, merge in the live clone, DeployStack. If Forgejo does not answer, the script writes the old pin directly into the live compose file and deploys. The operation then stays open as `git-pending`, and `Recover` repairs Git later.
- **Bad images:** an image goes into `bad-images.json` only if it ran, failed, and the old image then passed the same check. The script never tries that digest again. A fault of Komodo or of the network does not put an image in the list. To allow an image again, delete its entry by hand.

## Data of a service

A new version can change its database at the first start, and an old version often cannot read that
database. Then the old image alone does not repair the service. The rule `Data` in the catalog gives the folder,
the names to leave out and the tables to count. A service with no rule has no automatic update.
`NoData = $true` means that the service has nothing to lose.

1. After the pull, and only if there is a new image, the engine stops the one service (StopStack).
2. `service_data.py` copies the folder on the host of the service. It uses the SQLite backup function for a database, and writes a checksum for each file.
3. DeployStack starts the new image.
4. After the watch and the probe, the engine compares the row counts.
5. If the rollback is necessary, the engine stops the service, puts the files back and starts the old image. It does this only if the new image could write.

**The limit is 10 minutes after the deploy (the deploy and the watch).** Later, the data also has new work of Faginux, so the
engine does not restore alone. It gives exit code 3 and Faginux decides: `Recover -Data Restore -Execute`
(back to the backup, later changes are lost) or `Recover -Data Keep -Execute` (only the image goes back).
`Rollback` of a service with data always asks for the same decision.

The restore puts back the files of the backup. It does not delete a file that the new version added.

| Host | Backups (the last three of each stack) |
|---|---|
| the-grid | `/home/ops/claude-ops-backups/<stack>/<time>` |
| ARCADE | `S:\docker-appdata\claude-ops-backups\<stack>\<time>` |

These folders contain copies of the settings, so they can contain secrets. Never print a file from them.

## Daily job

`Invoke-AutoUpdate.ps1` judges each service of the catalog and asks the engine to update the ones that pass.
The rules are in `AutoUpdate.psm1`. No language model runs in it.

| Step | The job waits if |
|---|---|
| Candidate | The registry has nothing newer. For a pin, `release-check -json` gives the tag |
| Bad list | The digest failed before, or it failed two times with no fault of the image |
| Version | It is a major, a minor that the catalog does not allow, an older version, or a version that nobody can read. `beszel-agent` never goes above its hub on the scope |
| Release notes | The release is missing, is a pre-release, has empty notes, or has words such as "breaking" |
| Waiting time | Patch 5 days, minor 10 days, 2 days with the ID of an advisory (CVE or GHSA). After 21 days, 2 days are enough. If a rule still stops the version, Faginux gets one message |
| Gate | `komodo-gate -pair` does not say `PASSA` for exactly this digest |
| Engine | A compose change waits, the tag moved, or the deploy would touch another container |

- An error means "wait". An error that stays for three days gives one Telegram message.
- The job updates two services each day at most. After a failure it stops for that day.
- Without `-Execute`, the job changes no container, image or compose file. It also makes no backup, because a backup stops the service.
- With `-Execute`, it updates only the tiers in `LiveTiers` (`AutoUpdate.psm1`). The list is empty now. It judges all other services.
- The Scheduled Task `Docker-Auto-Update` starts `Invoke-AutoUpdate.vbs` each day at 10:35. The arguments of the task go to the script.

To see the history of the decisions:

```powershell
S:\github\homelab\tools\claude-ops\Invoke-AutoUpdate.ps1 -Report
```

**Dead-man check:** at the end of a complete run, the job calls the push URL of an Uptime Kuma monitor. The URL is a
secret. It is the only line of `S:\Scripts\DockerAutoUpdate\kuma-push-url.txt`. The job makes no call if a Telegram
message did not go out, so Uptime Kuma also reports a broken Telegram.

## Files

`%LOCALAPPDATA%\claude-ops\state`:

| File | Content |
|---|---|
| `<stack>__<service>.json` | The last complete change. A run with no change does not touch it |
| `<stack>__<service>.inflight.json` | A change in progress. If it exists when no action runs, use `Recover` |
| `bad-images.json` | Digests that failed |
| `claude-ops.lock` | One change at a time |
| `auto-update.json` | State of the daily job: candidates and their first day, errors, messages that wait |
| `auto-update-log.ndjson` | One line for each run of the daily job |

## Automation clone

`BumpPin` commits from `S:\github\homelab-updates`. Only this script writes there. People and agents
use `S:\github\homelab`, so their open work does not stop an update. To make the clone again, run
`git clone` with the URL of `origin` into that folder.

The live clones (`S:\github\homelab`, and `/home/ops/github/homelab` on the-grid) get only `fetch` and
`merge --ff-only`. A local change in the folder of the stack makes the script refuse. A local change in
another folder does not. `BumpPin` also refuses if `origin/main` has another change of the stack folder that
the live clone does not have, because that change would arrive with the update.

## Limits in the code

- Komodo requests: `ListStacks`, `GetStack`, `ListStackServices`, `GetUpdate`, `PullStack`,
  `DeployStack`, `RestartStack` and `StopStack`. Each execute request has exactly one service. There is no
  Destroy and no write request.
- Only the services in `$Catalog`. Never a stack in `$BlockedStacks`.
- Never a database or cache image (postgres, mariadb, mysql, redis, mongo, valkey).
- `Update` takes only the tag `latest`. `BumpPin` takes only a patch bump: same major, minor and suffix. For `glances` and `tautulli` it also takes a higher minor. It never uses `--force`, and it checks that exactly one line changes.
- The container check uses `docker inspect --format` with fixed fields only, never the environment. The content of a log or of an HTTP answer never goes into the result.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | OK. Also "no newer image" and dry run |
| `1` | Refused, or failed and the container did not change |
| `2` | The change failed and the rollback is OK. With `warning`: Git is not repaired yet, run `Recover` |
| `3` | The rollback failed, or the result is not known. An operation is open: Faginux must look, then run `Recover` |

## Tests

```powershell
pwsh -NoProfile -File tools\claude-ops\Test-ClaudeOps.ps1
pwsh -NoProfile -File tools\claude-ops\Test-AutoUpdate.ps1
python tools\claude-ops\test_service_data.py
```

The tests use a false Komodo, a false docker and real Git in a temporary folder. They touch no
container and take about one minute. `-Part Tag` and `-Part Pin` run one half. The Python tests use real
SQLite files in a temporary folder.
