# scrutiny-windows: Scrutiny collector on ARCADE

The collector reads the S.M.A.R.T. data of the 10 disks of ARCADE once a day and sends it to
the Scrutiny hub on the-grid (`nodes/the-grid/scrutiny/`). Part of Sauron (`PLANS/PLAN-SAURON.md`).

| Item | Value |
|---|---|
| Program | `scrutiny-collector-metrics-windows-amd64.exe` v0.10.0, SHA-256 checked at install |
| Install folder | `C:\Program Files\Scrutiny` (exe, `collector.yaml`, `collector.log`) |
| Task | `Scrutiny-Collector`, every day at 11:41, user SYSTEM, highest rights |
| Requirement | smartmontools 7.5 (`winget install smartmontools.smartmontools`), already on V4 |
| Hub | `http://198.51.100.20:8085` (Tailscale) |

## Why this design

- **SYSTEM and highest rights.** smartctl needs administrator rights to open a disk.
- **Program Files, not the repo.** The task runs the copy in `C:\Program Files\Scrutiny`. Only an
  administrator can write there. `collector.yaml` chooses the program that the collector starts
  (`commands.metrics_smartctl_bin`). A copy that a normal user can change would let that user run
  a program as SYSTEM.
- **No device list.** `smartctl --scan` finds all 10 disks with the correct type, also the 3 USB
  disks: Samsung T7 `sntasmedia`, WD My Passport and Toshiba `sat` (checked on 2026-12-06, the
  result was the same with `--scan-open`). Scrutiny identifies a disk by its serial number and
  WWN, so a change of `/dev/sdX` after a re-plug does not mix the history.
- **11:41.** No other task of ARCADE runs near this time. The run wakes the two USB hard disks
  once a day.

## Install and update

Run in an elevated PowerShell, in `S:\github\homelab\tools\scrutiny-windows`:

```powershell
# Dry run: shows each step, changes nothing.
pwsh -NoProfile -File .\Install-ScrutinyCollector.ps1
# Install: download, SHA-256 check, copy to Program Files, register the task.
pwsh -NoProfile -File .\Install-ScrutinyCollector.ps1 -Apply
# First run now, without waiting for 11:41.
Start-ScheduledTask -TaskName 'Scrutiny-Collector'
```

After a change of `collector.yaml` in the repo, run `-Apply` again: it copies the file again.
For a new release, change `$releaseVersion` and `$expectedSha256` together in the script. Take the
hash from the asset digest of the GitHub release.

The script shows the rollback commands at the end.

## Trap: Git Bash and /dev/sdX

In Git Bash, `smartctl -i /dev/sda` fails with "Invalid argument": Git Bash changes the path
before smartctl gets it. Run smartctl from PowerShell, or set `MSYS_NO_PATHCONV=1`.
