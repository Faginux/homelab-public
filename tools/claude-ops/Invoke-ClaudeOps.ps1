#Requires -Version 7
<#
.SYNOPSIS
    The only path from the weekly Docker task to Komodo: status, update of one
    service, rollback and one restart, with the safety rules in the code.

.DESCRIPTION
    Claude Code uses this script through the skill claude-ops. The headless task
    "Docker e Container Update (V4)" can call only this script, never
    Invoke-KomodoApi.ps1 directly (that script can send DestroyStack).

    Rules that the script enforces (PLAN-CLAUDE-OPS.md, approved by Faginux on 2026-12-02):
    - Only the stacks and services in $AllowedServices. Never bitwarden or caveau.
    - Never an image of a database or a cache (postgres, mariadb, mysql, redis, mongo, valkey).
    - Only images with the floating tag "latest". A pinned version or digest needs a
      compose edit, and the task must not edit compose files.
    - Only stacks with auto_pull = false. The rollback puts the old image back on the
      local tag, so a deploy that pulls again would undo the rollback.
    - Komodo requests: read, and PullStack / DeployStack / RestartStack with exactly one
      service. Never Destroy, never a write request.
    - One update at a time (lock file).
    - Restart: only a service that this script updated or rolled back in the last 24 h,
      and only one time.

    Update steps:
    1. Read the image ID that the running container uses (not the local tag).
    2. Put a backup tag on that image, so that the image prune of Komodo cannot delete it.
    3. PullStack for the service. If the image ID of the tag does not change: no update.
    4. DeployStack for the service. Watch the container for HealthWaitSeconds:
       running, healthy (if it has a healthcheck), the same RestartCount and StartedAt,
       and the new image ID.
    5. If the check fails: put the tag back on the old image, DeployStack again,
       and watch again.

    Without -Execute, Update, Rollback and Restart do a dry run: they do the checks
    and show the steps, but they change nothing.

    Output: one JSON object on stdout. Exit codes: 0 = OK (also "no update" and dry run),
    1 = refused or failed before a change, 2 = update failed and rollback OK,
    3 = rollback failed (action by Faginux necessary).

.EXAMPLE
    .\Invoke-ClaudeOps.ps1 -Action Status

.EXAMPLE
    .\Invoke-ClaudeOps.ps1 -Action Update -Stack cleanuparr -Service cleanuparr

.EXAMPLE
    .\Invoke-ClaudeOps.ps1 -Action Update -Stack cleanuparr -Service cleanuparr -Execute
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Status', 'Update', 'Rollback', 'Restart')]
    [string]$Action,

    [string]$Stack,

    [string]$Service,

    [switch]$Execute,

    [ValidateRange(30, 600)]
    [int]$HealthWaitSeconds = 180,

    [string]$StateDirectory = (Join-Path $env:LOCALAPPDATA 'claude-ops\state')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Stack -> services that the task can update without supervision (Faginux, 2026-12-02).
$AllowedServices = @{
    'beszel-agent' = @('beszel-agent')
    'flaresolverr' = @('flaresolverr')
    'qbit_manage'  = @('qbit_manage')
    'cleanuparr'   = @('cleanuparr')
    'seerr'        = @('seerr')
    'tautulli'     = @('tautulli')
    'spoolman'     = @('spoolman')
    'yamtrack'     = @('yamtrack')
}
# tdarr: the server and the node must have the same version, and the health check cannot see a
# mismatch after a partial rollback (Faginux, 2026-12-02: update by hand).
$BlockedStacks = @('bitwarden', 'caveau', 'tdarr', 'komodo', 'caddy', 'crowdsec')
$BlockedImagePattern = '(^|/)(postgres|mariadb|mysql|redis|mongo|valkey)([:@]|$)'

# Komodo server name -> how to run docker on that host.
$SshHostByServer = @{ 'the-grid' = 'the-grid' }
$LocalServerName = 'arcade'

$KomodoScript = Join-Path $PSScriptRoot '..\komodo-api\Invoke-KomodoApi.ps1'
$InspectFormat = '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.RestartCount}}|{{.State.StartedAt}}|{{.Image}}|{{.Config.Image}}'

# ---------------------------------------------------------------- helpers

function Write-Result {
    param([Parameter(Mandatory)][hashtable]$Result, [Parameter(Mandatory)][int]$ExitCode)
    $Result['action'] = $Action
    $Result['execute'] = [bool]$Execute
    $Result['time'] = (Get-Date).ToString('s')
    [pscustomobject]$Result | ConvertTo-Json -Depth 8
    exit $ExitCode
}

function Invoke-Komodo {
    param(
        [Parameter(Mandatory)][ValidateSet('read', 'execute')][string]$Kind,
        [Parameter(Mandatory)][string]$Type,
        [hashtable]$Params = @{}
    )
    # Only these requests. Never Destroy, never write.
    $allowedTypes = @('ListStacks', 'GetStack', 'ListStackServices', 'GetUpdate', 'PullStack', 'DeployStack', 'RestartStack')
    if ($Type -notin $allowedTypes) { throw "Komodo request $Type is not allowed in claude-ops." }
    if ($Kind -eq 'execute' -and @($Params['services']).Count -ne 1) {
        throw "Komodo $Type must name exactly one service."
    }
    & $KomodoScript -Kind $Kind -Type $Type -Params $Params
}

function Wait-KomodoUpdate {
    # An execute request returns an Update object. Wait until it is Complete.
    param([Parameter(Mandatory)]$Update, [int]$TimeoutSeconds = 900)
    $id = $null
    if ($Update.PSObject.Properties['id']) { $id = $Update.id }
    elseif ($Update.PSObject.Properties['_id']) { $id = $Update._id.'$oid' }
    if (-not $id) { throw 'Komodo did not return an update id.' }

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $current = Invoke-Komodo -Kind read -Type GetUpdate -Params @{ id = $id }
        if ($current.status -eq 'Complete') {
            $failedStages = @($current.logs | Where-Object { -not $_.success } | ForEach-Object { $_.stage })
            return [pscustomobject]@{ Id = $id; Success = [bool]$current.success; FailedStages = $failedStages }
        }
        Start-Sleep -Seconds 3
    } while ((Get-Date) -lt $deadline)
    return [pscustomobject]@{ Id = $id; Success = $false; FailedStages = @('timeout') }
}

function Invoke-HostDocker {
    # Runs one docker command on the host of the service. The arguments are fixed by this script.
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string[]]$Arguments)
    if ($ServerName -eq $LocalServerName) {
        $output = & docker @Arguments 2>&1
    }
    elseif ($SshHostByServer.ContainsKey($ServerName)) {
        # Quote each argument for bash on the remote host.
        $remote = ($Arguments | ForEach-Object { "'" + ($_ -replace "'", "'\''") + "'" }) -join ' '
        $output = & ssh -o BatchMode=yes -o ConnectTimeout=10 $SshHostByServer[$ServerName] "docker $remote" 2>&1
    }
    else {
        throw "Unknown server $ServerName."
    }
    if ($LASTEXITCODE -ne 0) { throw "docker $($Arguments[0]) on $ServerName failed: $output" }
    return (@($output) -join "`n").Trim()
}

function Get-ContainerState {
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$Container)
    $line = Invoke-HostDocker -ServerName $ServerName -Arguments @('inspect', '--format', $InspectFormat, $Container)
    $parts = $line.Split('|')
    [pscustomobject]@{
        Status    = $parts[0]
        Health    = $parts[1]
        Restarts  = [int]$parts[2]
        StartedAt = $parts[3]
        ImageId   = $parts[4]
        # The image reference of the compose file. Komodo and docker ps can show a different
        # tag of the same image ID (for example the backup tag after a rollback).
        ImageRef  = $parts[5]
    }
}

function Watch-ServiceHealth {
    # Watches the container after a deploy. Returns OK only if it stays stable.
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$ExpectedImageId
    )
    $deadline = (Get-Date).AddSeconds($HealthWaitSeconds)
    $baseline = $null
    $last = $null
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 10
        try { $last = Get-ContainerState -ServerName $ServerName -Container $Container }
        catch { $last = $null; continue }
        if ($last.Health -eq 'unhealthy') {
            return [pscustomobject]@{ Ok = $false; Reason = 'container is unhealthy'; State = $last }
        }
        if ($last.Status -ne 'running') { continue }
        if ($null -eq $baseline) { $baseline = $last; continue }
        if ($last.Restarts -ne $baseline.Restarts -or $last.StartedAt -ne $baseline.StartedAt) {
            return [pscustomobject]@{ Ok = $false; Reason = 'container restarted during the check'; State = $last }
        }
    }
    if ($null -eq $last) { return [pscustomobject]@{ Ok = $false; Reason = 'container not found'; State = $null } }
    if ($last.Status -ne 'running') { return [pscustomobject]@{ Ok = $false; Reason = "container status is $($last.Status)"; State = $last } }
    if ($last.Health -notin @('healthy', 'none')) { return [pscustomobject]@{ Ok = $false; Reason = "health is $($last.Health) at the end of the check"; State = $last } }
    if ($last.ImageId -ne $ExpectedImageId) { return [pscustomobject]@{ Ok = $false; Reason = 'container does not use the expected image'; State = $last } }
    return [pscustomobject]@{ Ok = $true; Reason = 'running and stable'; State = $last }
}

function Get-ServiceRecord {
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName)
    $services = @(Invoke-Komodo -Kind read -Type ListStackServices -Params @{ stack = $StackName })
    $record = $services | Where-Object { $_.service -eq $ServiceName } | Select-Object -First 1
    if (-not $record) { throw "Service $ServiceName not found in stack $StackName." }
    return $record
}

function Test-Preflight {
    # Returns the reasons to refuse. An empty list means the service can be updated.
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName, $Record)
    $reasons = [System.Collections.Generic.List[string]]::new()
    if ($StackName -in $BlockedStacks) { $reasons.Add("stack $StackName is excluded (update by hand)") }
    if (-not $AllowedServices.ContainsKey($StackName)) { $reasons.Add("stack $StackName is not in the approved list") }
    elseif ($ServiceName -notin $AllowedServices[$StackName]) { $reasons.Add("service $ServiceName is not in the approved list") }
    if ($reasons.Count) { return $reasons }

    $config = (Invoke-Komodo -Kind read -Type GetStack -Params @{ stack = $StackName }).config
    if ($config.auto_pull) { $reasons.Add('auto_pull is true: the rollback would not work') }

    if (-not $Record) { $Record = Get-ServiceRecord -StackName $StackName -ServiceName $ServiceName }
    $image = [string]$Record.image
    if ($Record.container) {
        $image = (Get-ContainerState -ServerName $Record.container.server_name -Container $Record.container.name).ImageRef
    }
    if ($image -match $BlockedImagePattern) { $reasons.Add("image $image is a database or a cache") }
    if ($image -match '@sha256:') { $reasons.Add("image $image is pinned by digest (compose edit necessary)") }
    # No tag in the last path part means the tag latest (for example ghcr.io/fuzzygrim/yamtrack).
    elseif ($image -match ':[^/]+$' -and $image -notmatch ':latest$') { $reasons.Add("image $image does not use the tag latest (compose edit necessary)") }
    if (-not $Record.container) { $reasons.Add('no container for this service') }
    elseif ($Record.container.state -ne 'running') { $reasons.Add("container is $($Record.container.state), not running") }
    return $reasons
}

function Get-StatePath {
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName)
    Join-Path $StateDirectory ("{0}__{1}.json" -f $StackName, $ServiceName)
}

function Save-State {
    param([Parameter(Mandatory)][hashtable]$State)
    $State['updatedAt'] = (Get-Date).ToString('o')
    [pscustomobject]$State | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Get-StatePath $State.stack $State.service) -Encoding utf8
}

function Read-State {
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName)
    $path = Get-StatePath $StackName $ServiceName
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $data = Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
    return $data
}

function Invoke-ServiceDeploy {
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName)
    $update = Invoke-Komodo -Kind execute -Type DeployStack -Params @{ stack = $StackName; services = @($ServiceName) }
    Wait-KomodoUpdate -Update $update
}

function Invoke-Rollback {
    # Puts the local tag back on the old image and deploys the service again.
    param([Parameter(Mandatory)][hashtable]$State)
    Invoke-HostDocker -ServerName $State.server -Arguments @('tag', $State.oldImageId, $State.imageRef) | Out-Null
    $deploy = Invoke-ServiceDeploy -StackName $State.stack -ServiceName $State.service
    if (-not $deploy.Success) {
        return [pscustomobject]@{ Ok = $false; Reason = "rollback deploy failed: $($deploy.FailedStages -join ', ')"; State = $null }
    }
    Watch-ServiceHealth -ServerName $State.server -Container $State.container -ExpectedImageId $State.oldImageId
}

function Get-RepositoryName {
    # ghcr.io/owner/app:latest -> ghcr.io/owner/app
    param([Parameter(Mandatory)][string]$ImageRef)
    $ImageRef -replace ':[^:/]+$', ''
}

# ---------------------------------------------------------------- actions

New-Item -ItemType Directory -Force -Path $StateDirectory | Out-Null

if ($Action -eq 'Status') {
    $stacks = @(Invoke-Komodo -Kind read -Type ListStacks)
    if ($Stack) { $stacks = @($stacks | Where-Object { $_.name -eq $Stack }) }
    $rows = foreach ($s in $stacks) {
        $records = @(Invoke-Komodo -Kind read -Type ListStackServices -Params @{ stack = $s.name })
        foreach ($svc in @($s.info.services)) {
            $record = $records | Where-Object { $_.service -eq $svc.service } | Select-Object -First 1
            $reasons = @(Test-Preflight -StackName $s.name -ServiceName $svc.service -Record $record)
            [ordered]@{
                stack              = $s.name
                service            = $svc.service
                server             = if ($record -and $record.container) { $record.container.server_name } else { $null }
                image              = $svc.image
                updateAvailable    = [bool]$svc.update_available
                containerStatus    = if ($record -and $record.container) { $record.container.status } else { $null }
                autoUpdateAllowed  = ($reasons.Count -eq 0)
                refusedBecause     = $reasons
            }
        }
    }
    Write-Result -Result @{ ok = $true; services = @($rows) } -ExitCode 0
}

if (-not $Stack -or -not $Service) {
    Write-Result -Result @{ ok = $false; error = "$Action needs -Stack and -Service." } -ExitCode 1
}

# One change at a time: the lock stays open until the script ends.
$lockPath = Join-Path $StateDirectory 'claude-ops.lock'
try { $lock = [System.IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
catch { Write-Result -Result @{ ok = $false; error = 'Another claude-ops action is running.' } -ExitCode 1 }

try {
    switch ($Action) {
        'Update' {
            $record = Get-ServiceRecord -StackName $Stack -ServiceName $Service
            $reasons = @(Test-Preflight -StackName $Stack -ServiceName $Service -Record $record)
            if ($reasons.Count) { Write-Result -Result @{ ok = $false; stack = $Stack; service = $Service; refusedBecause = $reasons } -ExitCode 1 }

            $server = $record.container.server_name
            $container = $record.container.name
            $before = Get-ContainerState -ServerName $server -Container $container
            $imageRef = $before.ImageRef
            $backupTag = '{0}:claude-ops-rollback-{1}' -f (Get-RepositoryName $imageRef), (Get-Date -Format 'yyyyMMddHHmm')

            if (-not $Execute) {
                Write-Result -Result @{
                    ok = $true; dryRun = $true; stack = $Stack; service = $Service; server = $server; container = $container
                    imageRef = $imageRef; oldImageId = $before.ImageId
                    steps = @(
                        "docker tag $($before.ImageId) $backupTag (on $server)",
                        "Komodo PullStack stack=$Stack services=[$Service]",
                        "if the image ID of $imageRef changed: Komodo DeployStack stack=$Stack services=[$Service]",
                        "watch $container for $HealthWaitSeconds s",
                        "if the check fails: docker tag $($before.ImageId) $imageRef, DeployStack again, watch again"
                    )
                } -ExitCode 0
            }

            # Keep the image ID that failed in an earlier run, so that the same image is not tried again.
            $previous = Read-State -StackName $Stack -ServiceName $Service
            $knownBadImageId = $null
            if ($previous -and $previous.ContainsKey('knownBadImageId')) { $knownBadImageId = $previous.knownBadImageId }

            $state = @{
                knownBadImageId = $knownBadImageId
                stack = $Stack; service = $Service; server = $server; container = $container
                imageRef = $imageRef; oldImageId = $before.ImageId; backupTag = $backupTag
                phase = 'pulling'; restartUsed = $false
            }
            Invoke-HostDocker -ServerName $server -Arguments @('tag', $before.ImageId, $backupTag) | Out-Null
            Save-State $state

            $pull = Wait-KomodoUpdate -Update (Invoke-Komodo -Kind execute -Type PullStack -Params @{ stack = $Stack; services = @($Service) })
            if (-not $pull.Success) {
                $state.phase = 'pull-failed'; Save-State $state
                Write-Result -Result @{ ok = $false; stack = $Stack; service = $Service; error = "PullStack failed: $($pull.FailedStages -join ', ')"; changed = $false } -ExitCode 1
            }

            $newImageId = Invoke-HostDocker -ServerName $server -Arguments @('image', 'inspect', '--format', '{{.Id}}', $imageRef)
            if ($newImageId -eq $before.ImageId) {
                $state.phase = 'no-change'; Save-State $state
                Write-Result -Result @{ ok = $true; stack = $Stack; service = $Service; changed = $false; message = 'No newer image: nothing deployed.' } -ExitCode 0
            }
            if ($knownBadImageId -and $newImageId -eq $knownBadImageId) {
                # Put the tag back on the image that runs now, so that no later deploy uses the bad image.
                Invoke-HostDocker -ServerName $server -Arguments @('tag', $before.ImageId, $imageRef) | Out-Null
                $state.phase = 'skipped-known-bad'; Save-State $state
                Write-Result -Result @{
                    ok = $false; stack = $Stack; service = $Service; changed = $false
                    refusedBecause = @("the new image $newImageId is the same image that failed and was rolled back in an earlier run")
                } -ExitCode 1
            }
            $state.newImageId = $newImageId; $state.phase = 'deploying'; Save-State $state

            $deploy = Invoke-ServiceDeploy -StackName $Stack -ServiceName $Service
            $check = if ($deploy.Success) {
                Watch-ServiceHealth -ServerName $server -Container $container -ExpectedImageId $newImageId
            } else {
                [pscustomobject]@{ Ok = $false; Reason = "DeployStack failed: $($deploy.FailedStages -join ', ')"; State = $null }
            }

            if ($check.Ok) {
                $state.phase = 'updated'; Save-State $state
                Write-Result -Result @{
                    ok = $true; stack = $Stack; service = $Service; changed = $true
                    oldImageId = $before.ImageId; newImageId = $newImageId; backupTag = $backupTag; check = $check.Reason
                } -ExitCode 0
            }

            $state.phase = 'rolling-back'; $state.failure = $check.Reason; $state.knownBadImageId = $newImageId; Save-State $state
            $rollback = Invoke-Rollback -State $state
            $state.phase = if ($rollback.Ok) { 'rolled-back' } else { 'rollback-failed' }
            Save-State $state
            Write-Result -Result @{
                ok = $false; stack = $Stack; service = $Service; changed = $true
                updateFailure = $check.Reason; rollbackOk = $rollback.Ok; rollbackCheck = $rollback.Reason
                oldImageId = $before.ImageId; failedImageId = $newImageId; backupTag = $backupTag
            } -ExitCode $(if ($rollback.Ok) { 2 } else { 3 })
        }

        'Rollback' {
            $state = Read-State -StackName $Stack -ServiceName $Service
            if (-not $state -or -not $state.oldImageId) {
                Write-Result -Result @{ ok = $false; stack = $Stack; service = $Service; error = 'No saved state from an earlier update.' } -ExitCode 1
            }
            if (-not $Execute) {
                Write-Result -Result @{
                    ok = $true; dryRun = $true; stack = $Stack; service = $Service
                    steps = @("docker tag $($state.oldImageId) $($state.imageRef) (on $($state.server))", "Komodo DeployStack stack=$Stack services=[$Service]", "watch $($state.container) for $HealthWaitSeconds s")
                } -ExitCode 0
            }
            $rollback = Invoke-Rollback -State $state
            $state.phase = if ($rollback.Ok) { 'rolled-back' } else { 'rollback-failed' }
            Save-State $state
            Write-Result -Result @{ ok = $rollback.Ok; stack = $Stack; service = $Service; check = $rollback.Reason } -ExitCode $(if ($rollback.Ok) { 0 } else { 3 })
        }

        'Restart' {
            $state = Read-State -StackName $Stack -ServiceName $Service
            $recent = $state -and ([datetime]$state.updatedAt) -gt (Get-Date).AddHours(-24) -and $state.phase -in @('updated', 'rolled-back')
            if (-not $recent) {
                Write-Result -Result @{ ok = $false; stack = $Stack; service = $Service; error = 'Restart is allowed only for a service that claude-ops updated or rolled back in the last 24 h.' } -ExitCode 1
            }
            if ($state.restartUsed) {
                Write-Result -Result @{ ok = $false; stack = $Stack; service = $Service; error = 'The one restart for this service is already used.' } -ExitCode 1
            }
            if (-not $Execute) {
                Write-Result -Result @{ ok = $true; dryRun = $true; stack = $Stack; service = $Service; steps = @("Komodo RestartStack stack=$Stack services=[$Service]", "watch $($state.container) for $HealthWaitSeconds s") } -ExitCode 0
            }
            $state.restartUsed = $true; Save-State $state
            $current = Get-ContainerState -ServerName $state.server -Container $state.container
            $restart = Wait-KomodoUpdate -Update (Invoke-Komodo -Kind execute -Type RestartStack -Params @{ stack = $Stack; services = @($Service) })
            $check = if ($restart.Success) {
                Watch-ServiceHealth -ServerName $state.server -Container $state.container -ExpectedImageId $current.ImageId
            } else {
                [pscustomobject]@{ Ok = $false; Reason = "RestartStack failed: $($restart.FailedStages -join ', ')"; State = $null }
            }
            Write-Result -Result @{ ok = $check.Ok; stack = $Stack; service = $Service; check = $check.Reason } -ExitCode $(if ($check.Ok) { 0 } else { 1 })
        }
    }
}
catch {
    Write-Result -Result @{ ok = $false; stack = $Stack; service = $Service; error = $_.Exception.Message } -ExitCode 1
}
finally {
    $lock.Dispose()
}
