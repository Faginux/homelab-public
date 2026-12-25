# komodo-api — Claude Code API key for Komodo

`Invoke-KomodoApi.ps1` calls the Komodo API (`/read`, `/write`, `/execute`). It uses the key of
the service user **`claude-ops`**. With this script, Claude Code manages the Stacks of
ARCADE without the UI. The reason: the action buttons of the UI do not respond to the clicks
of the browser extension (2026-10-02). For the context, read `PLANS/PIANO-KOMODO-SECRETS-GATE.md`
§2b.3.

## Scope

On 2026-10-13, Faginux extended the scope. `claude-ops` is now the tool for actions on Stacks and
containers. Claude uses it **only** with the authorization of Faginux. `ListPermissions` with the
real key gives these permissions (read again on 2026-12-06):

| What | Permission |
|---|---|
| 12 Stacks (V4 and the-grid) | Execute + Inspect + Logs |
| `recyclarr` (V4), `scrutiny` and `uptime-kuma` (the-grid, since 2026-12-06), `glances` (the-grid, since 2026-12-25): created by `claude-ops` | Write + Inspect + Logs + Terminal. Komodo gives these permissions to the creator. Faginux keeps them on these Stacks by choice. |
| Server `the-grid` | Read + Inspect + Logs + Attach |
| Server `arcade` | Read + Inspect + Logs + Attach. Faginux removed Attach on 2026-11-25 and gave it again for `PLANS/PLAN-SAURON.md`. He keeps it for some time (decision of 2026-12-06), so that the key can create Stacks. |
| Procedure "Poll updates (mai deploy)" | Execute |

The risk of Attach (security audit run 1, `PLANS/PLAN-SECURITY-AUDIT.md`, lead
`komodo-claude-ops-attach-create-stack-docker-socket-escalation`): with Attach, the key can create
a Stack on a Server and get Write on it as its creator. Periphery runs as root with the Docker
socket read-write, so a deploy of that Stack gives full control of Docker on that host. That is
more than the Server Execute that the key must not have. Faginux knows this risk and accepts it while
Attach stays. Claude creates a Stack only in a plan that Faginux approved. When Faginux removes Attach,
read `ListPermissions` again and update this table.

The permissions are per resource. A new Stack needs its permissions again, unless Faginux sets them
in *Base Permissions on Resource Types*.

The source of v2.3.3 shows why this scope:

- `DeployStack`, `PullStack`, `DestroyStack` and `RunStackService` need **Execute on the Stack**
  (`bin/core/src/api/execute/stack.rs`).
- Execute on a Server allows all the actions in `bin/core/src/api/execute/server.rs`:
  `StopContainer`, `DestroyContainer`, `StopAllContainers`, `DeleteImage`, `PruneImages`,
  `DeleteVolume` and `PruneVolumes`. These actions can delete data. The key does not have this
  level.
- Terminal on a Server: Periphery has the host terminal off on both Servers
  (`disable_terminals = true` on the-grid, `PERIPHERY_DISABLE_TERMINALS=true` on V4). The container
  terminal is on. Thus Terminal gives a shell in each container of the Server, and a container
  shell can read the environment of that container. The key does not have Terminal.

Before 2026-10-13 at 13:36, the key had Execute + Terminal on both Servers and Read on the Stacks.
With that scope, it could delete volumes but it could not deploy a Stack.

The test of 2026-10-02 with the first scope gave these results:

- `ListServers` returns only `arcade`.
- `ListStacks` returns only the Stacks that this user created.
- Komodo refuses `GetStack flaresolverr`.

The source of v2.3.3 shows two facts:

- Non-admin users can create Stacks. The variable `KOMODO_DISABLE_NON_ADMIN_CREATE` is not set.
- To attach a Stack to a Server, a user needs `Read` and `Attach` (`resource/stack.rs`,
  `validate_config`).

The key gives Claude no new powers on the hosts. Claude already has the Docker CLI on V4, and on
the-grid through SSH (`ops` is in the group `docker`). But the key gives a new **path**. The
pre-tool-guard and the classifier of Claude Code read shell commands. They do not read the body of
an API call. Thus, on this path, only the **Regola numero uno** (rule number one) stops a change.
Claude runs Deploy, Destroy, Delete and the container actions only with the confirmation of Faginux.

## Exception: the weekly update task (2026-12-02)

One path can do actions without a new confirmation: the Scheduled Task
`Docker e Container Update (V4)` in AGGIORNA mode, through
`tools/claude-ops/Invoke-ClaudeOps.ps1 -Execute` only. That script allows only PullStack,
DeployStack, RestartStack and StopStack of one service in an approved list, with an automatic rollback.
The task cannot call this script (`Invoke-KomodoApi.ps1`) directly: its permissions deny it.
The rule and its limits are in `CLAUDE.md` (Regola numero uno) and in `PLANS/PLAN-CLAUDE-OPS.md`.

## Credentials

The credentials are in `%USERPROFILE%\.config\komodo-claude\credentials.json`. The file contains
`url`, `key` and `secret`. The file is outside the repo. Faginux wrote the file with `Read-Host`.
The file has the permissions that it inherits from `~/.config`: SYSTEM, Administrators and
`ARCADE\arcade`.

⚠️ In `icacls`, write the full name, which has the computer name and the user name:
`ARCADE\arcade`. The user name is the same as the name of the PC. The bare name resolved
as the computer account and made the directory unreadable. The fix was `icacls … /reset /T`.

To rotate the key, do these steps:

1. Create a new key in Komodo (Settings → Users → `claude-ops`).
2. Write the new credentials file.
3. Delete the old key.

## Usage

```powershell
.\Invoke-KomodoApi.ps1 -Kind read -Type ListStacks
.\Invoke-KomodoApi.ps1 -Kind execute -Type DeployStack -Params @{ stack = 'cleanuparr' }
```

The script always omits these fields from the response: `deployed_config`, `deployed_contents`,
`remote_contents`, `file_contents`, `environment`, `contents`, `secret`. In their place, it writes
`<redatto: N caratteri>`. Komodo returns errors as HTTP 500, with the message in the body.

## Run Directory of the Stacks of ARCADE

Periphery sees the repo in `/run/desktop/mnt/host/s/github/homelab` (`stacks/komodo-periphery`).
The access is read-only. The Run Directory is
`/run/desktop/mnt/host/s/github/homelab/stacks/<nome>`.
