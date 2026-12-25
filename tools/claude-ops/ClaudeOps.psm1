#Requires -Version 7
<#
    Engine of claude-ops: update, pin bump, rollback, recovery and restart of ONE service of a
    Komodo stack. Invoke-ClaudeOps.ps1 is the command line. The rules are in README.md and in
    PLANS/PLAN-AUTO-UPDATE.md (section 4).

    Words in this file:
    - operation: one change that is in progress. Its file is <stack>__<service>.inflight.json.
      The file exists only between the first change and the final result. If it exists at the
      start, an earlier run stopped in the middle and Recover must run first.
    - state: the last change that is complete (<stack>__<service>.json). A run with no change
      never touches it.
    - bad image: a digest that failed. It is in bad-images.json and the engine never tries it again.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- configuration

$script:Config = @{
    KomodoScript    = Join-Path $PSScriptRoot '..\komodo-api\Invoke-KomodoApi.ps1'
    StateDirectory  = Join-Path $env:LOCALAPPDATA 'claude-ops\state'
    # Only this program writes in this clone. People and agents use S:\github\homelab.
    AutomationClone = 'S:\github\homelab-updates'
    # The name "bash" alone can start WSL on Windows.
    LocalBash       = Join-Path $env:ProgramFiles 'Git\bin\bash.exe'
    # The name "python3" is a Store stub on Windows, and it hangs.
    LocalPython     = 'C:\Python314\python.exe'
    DataScript      = 'tools/claude-ops/service_data.py'
    # Deploy plus watch. After this time, a data restore would delete work of a person: Faginux decides.
    RestoreWindow   = [timespan]::FromMinutes(10)
    # Komodo server name -> how to reach the host, and the clone that Komodo deploys from.
    Servers         = @{
        'the-grid'        = @{ SshHost = 'the-grid'; LiveClone = '/home/ops/github/homelab'; KomodoRoot = '/home/ops/github/homelab'; BackupRoot = '/home/ops/claude-ops-backups' }
        'arcade' = @{ SshHost = $null; LiveClone = 'S:/github/homelab'; KomodoRoot = '/run/desktop/mnt/host/s/github/homelab'; BackupRoot = 'S:/docker-appdata/claude-ops-backups' }
        # Read only: the version of the Beszel hub. No service of this host is in the catalog.
        'scope'       = @{ SshHost = 'scope' }
    }
}

# One entry for each service that the engine can change (Faginux, 2026-12-02 and 2026-12-17).
# Mode "tag": floating tag latest. Mode "pin": tag and digest in a compose file.
# Probe: a test from outside the container. No probe means no update.
# Data: the folder that a new version can change. The engine stops the service, copies the folder,
# deploys, and compares the row counts of Keys. NoData = $true: nothing to lose. One of the two
# is necessary.
# Tier, Releases (GitHub), AllowMinor, MaxVersionOf: only for the daily job (AutoUpdate.psm1).
# AllowMinor also lets BumpPin take a minor version.
$script:Catalog = @{
    'beszel-agent/beszel-agent' = @{
        Mode = 'tag'; WatchSeconds = 180
        Probe = @{ Type = 'Log'; Pattern = 'WebSocket connected' }
        NoData = $true # one fingerprint file that no version changes
        Tier = 1; Releases = 'henrygd/beszel'
        MaxVersionOf = @{ Server = 'scope'; Container = 'beszel' } # never above its hub, which Faginux updates by hand
    }
    'flaresolverr/flaresolverr' = @{
        Mode = 'tag'; WatchSeconds = 180
        Probe = @{ Type = 'Http'; Url = 'http://198.51.100.20:8191/health'; Pattern = '"status":\s*"ok"' }
        NoData = $true
        Tier = 1; Releases = 'FlareSolverr/FlareSolverr'; AllowMinor = $true
    }
    'seerr/seerr' = @{
        Mode = 'tag'; WatchSeconds = 180
        Probe = @{ Type = 'Http'; Url = 'http://198.51.100.20:5055/api/v1/status'; Pattern = '"version":\s*"' }
        Data = @{ Root = '/srv/docker/seerr/config'; Exclude = @('logs'); Keys = @('db/db.sqlite3:media_request', 'db/db.sqlite3:user') }
        Tier = 2; Releases = 'seerr-team/seerr'; AllowMinor = $true
    }
    'spoolman/spoolman' = @{
        Mode = 'tag'; WatchSeconds = 180
        Probe = @{ Type = 'Http'; Url = 'http://198.51.100.20:7912/api/v1/health'; Pattern = '"status":\s*"healthy"' }
        Data = @{ Root = '/srv/docker/spoolman/data'; Exclude = @('cache', 'backups', 'spoolman.log*'); Keys = @('spoolman.db:spool', 'spoolman.db:filament') }
        Tier = 2; Releases = 'Donkie/Spoolman'
    }
    'tautulli/tautulli' = @{
        # Pinned: the version label of its image is "master", so "latest" does not tell the version.
        Mode = 'pin'; WatchSeconds = 180; Server = 'the-grid'
        ImageRepo   = 'ghcr.io/tautulli/tautulli'
        ComposePath = 'nodes/the-grid/tautulli/docker-compose.yml'
        Probe = @{ Type = 'Http'; Url = 'http://198.51.100.20:8181/status'; Pattern = '"result":\s*"success"' }
        Data = @{ Root = '/srv/docker/tautulli/config'; Exclude = @('cache', 'backups', 'logs'); Keys = @('tautulli.db:session_history', 'tautulli.db:users') }
        Tier = 2; Releases = 'Tautulli/Tautulli'; AllowMinor = $true
    }
    'yamtrack/yamtrack' = @{
        Mode = 'tag'; WatchSeconds = 180
        Probe = @{ Type = 'Http'; Url = 'http://198.51.100.20:8000/health/'; Pattern = 'Django Health Check' }
        Data = @{ Root = '/srv/docker/yamtrack/db'; Exclude = @('*.bak-*'); Keys = @('db.sqlite3:app_movie', 'db.sqlite3:app_tv', 'db.sqlite3:app_episode') }
        Tier = 2; Releases = 'FuzzyGrim/Yamtrack'
    }
    'cleanuparr/cleanuparr' = @{
        Mode = 'tag'; WatchSeconds = 180
        Probe = @{ Type = 'Http'; Url = 'http://192.0.2.10:11011/health'; Pattern = '^\s*healthy\s*$' }
        Data = @{ Root = 'S:/docker-appdata/cleanuparr/config'; Exclude = @('logs'); Keys = @('cleanuparr.db:arr_instances', 'users.db:users') }
        Tier = 2; Releases = 'Cleanuparr/Cleanuparr'
    }
    'qbit_manage/qbit_manage' = @{
        Mode = 'tag'; WatchSeconds = 180
        Probe = @{ Type = 'Log'; Pattern = 'Finished Run' }
        Data = @{ Root = 'S:/docker-appdata/qbit_manage/config'; Exclude = @('logs', '.backups'); Keys = @() }
        Tier = 2; Releases = 'StuffAnThings/qbit_manage'
    }
    'uptime-kuma/uptime-kuma' = @{
        Mode = 'pin'; WatchSeconds = 180; Server = 'the-grid'
        ImageRepo     = 'louislam/uptime-kuma'
        ComposePath   = 'nodes/the-grid/uptime-kuma/docker-compose.yml'
        Probe         = @{ Type = 'Http'; Url = 'http://198.51.100.20:3001/api/entry-page'; Pattern = '"type":\s*"entryPage"' }
        Data          = @{ Root = '/srv/docker/uptime-kuma/data'; Exclude = @(); Keys = @('kuma.db:monitor', 'kuma.db:notification', 'kuma.db:user') }
        Tier = 2; Releases = 'louislam/uptime-kuma'
    }
    'glances/glances' = @{
        Mode = 'pin'; WatchSeconds = 180; Server = 'the-grid'
        ImageRepo   = 'nicolargo/glances'
        ComposePath = 'nodes/the-grid/glances/docker-compose.yml'
        Probe       = @{ Type = 'Http'; Url = 'http://198.51.100.20:61208/healthz'; Pattern = '"status":\s*"ok"' }
        NoData      = $true
        Tier = 1; Releases = 'nicolargo/glances'; AllowMinor = $true
    }
}

# tdarr: the server and the node must have the same version (Faginux, 2026-12-02: by hand).
$script:BlockedStacks = @('bitwarden', 'caveau', 'tdarr', 'komodo', 'caddy', 'crowdsec', 'forgejo', 'pocket-id')
$script:BlockedImagePattern = '(^|/)(postgres|mariadb|mysql|redis|mongo|valkey)([:@]|$)'

$script:InspectFormat = '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.RestartCount}}|{{.State.StartedAt}}|{{.Image}}|{{.Config.Image}}'
$script:UnreachablePrefix = 'HOST-UNREACHABLE: '
# After WatchSeconds, a service that still starts or a probe that still fails gets this extra time.
$script:ExtraWatchSeconds = 120

# ---------------------------------------------------------------- small seams (the tests replace them)

function Get-Now { Get-Date }
function Wait-Seconds { param([Parameter(Mandatory)][int]$Seconds) Start-Sleep -Seconds $Seconds }

function Invoke-Native {
    # Runs one program. Keeps stdout and stderr apart, so a warning never becomes an image ID.
    param([Parameter(Mandatory)][string]$FilePath, [Parameter(Mandatory)][string[]]$Arguments)
    $all = @(& $FilePath @Arguments 2>&1)
    $code = $LASTEXITCODE
    [pscustomobject]@{
        ExitCode = $code
        StdOut   = (@($all | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n").Trim()
        StdErr   = (@($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() }) -join "`n").Trim()
    }
}

function Invoke-KomodoRequest {
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Type, [hashtable]$Params = @{})
    & $script:Config.KomodoScript -Kind $Kind -Type $Type -Params $Params
}

function Invoke-HttpProbe {
    param([Parameter(Mandatory)][string]$Url)
    $response = Invoke-WebRequest -Uri $Url -TimeoutSec 10 -SkipHttpErrorCheck -MaximumRedirection 0 -ErrorAction Stop
    [pscustomobject]@{ StatusCode = [int]$response.StatusCode; Content = [string]$response.Content }
}

# ---------------------------------------------------------------- hosts

function ConvertTo-BashArgument {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    "'" + ($Value -replace "'", "'\''") + "'"
}

function Invoke-HostProgram {
    # Runs one program on the host of a service. The arguments come from this module only.
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)][string]$Program,
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$IncludeStdErr
    )
    if (-not $script:Config.Servers.ContainsKey($ServerName)) { throw "Unknown server $ServerName." }
    $sshHost = $script:Config.Servers[$ServerName]['SshHost']
    $result = $null
    foreach ($attempt in 1..3) {
        if ($sshHost) {
            $remote = (@($Program) + $Arguments | ForEach-Object { ConvertTo-BashArgument $_ }) -join ' '
            $result = Invoke-Native -FilePath 'ssh' -Arguments @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', $sshHost, $remote)
            # 255 is the exit code of ssh itself: the network, not the program.
            $unreachable = $result.ExitCode -eq 255
        }
        else {
            $localProgram = switch ($Program) { 'bash' { $script:Config.LocalBash } 'python3' { $script:Config.LocalPython } default { $Program } }
            $result = Invoke-Native -FilePath $localProgram -Arguments $Arguments
            $unreachable = $result.ExitCode -ne 0 -and $result.StdErr -match 'error during connect|Cannot connect to the Docker daemon|failed to connect to the docker API'
        }
        if (-not $unreachable) { break }
        if ($attempt -lt 3) { Wait-Seconds 5 }
    }
    if ($unreachable) { throw "$($script:UnreachablePrefix)$ServerName did not answer ($Program $($Arguments[0]))." }
    if ($result.ExitCode -ne 0) { throw "$Program $($Arguments[0]) on $ServerName failed: $($result.StdErr)" }
    if ($IncludeStdErr) { return ($result.StdOut + "`n" + $result.StdErr) }
    return $result.StdOut
}

function Invoke-HostDocker {
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string[]]$Arguments, [switch]$IncludeStdErr)
    Invoke-HostProgram -ServerName $ServerName -Program 'docker' -Arguments $Arguments -IncludeStdErr:$IncludeStdErr
}

function Get-ContainerState {
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$Container)
    $line = Invoke-HostDocker -ServerName $ServerName -Arguments @('inspect', '--type', 'container', '--format', $script:InspectFormat, $Container)
    $parts = $line.Split('|')
    [pscustomobject]@{
        Status    = $parts[0]
        Health    = $parts[1]
        Restarts  = [int]$parts[2]
        StartedAt = $parts[3]
        ImageId   = $parts[4]
        # The image reference of the compose file. Komodo and docker ps can show another tag.
        ImageRef  = $parts[5]
    }
}

function Get-RepositoryName {
    # ghcr.io/owner/app:latest -> ghcr.io/owner/app. A digest also goes away.
    param([Parameter(Mandatory)][string]$ImageRef)
    ($ImageRef -replace '@sha256:[0-9a-f]+$', '') -replace ':[^:/]+$', ''
}

function Get-LiveComposeFile {
    # The compose file that Komodo uses, as a path on its host.
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$StackName)
    $server = $script:Config.Servers[$ServerName]
    $config = (Invoke-Komodo -Kind read -Type GetStack -Params @{ stack = $StackName }).config
    if (-not $config.files_on_host -or -not $config.run_directory.StartsWith("$($server['KomodoRoot'])/")) { throw "Komodo does not run $StackName from the live clone." }
    "$($server['LiveClone'])$($config.run_directory.Substring($server['KomodoRoot'].Length))/docker-compose.yml"
}

function Get-PendingContainerChange {
    # Names of the containers that "docker compose up -d" would create again now. Changes nothing.
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$StackName)
    $file = Get-LiveComposeFile -ServerName $ServerName -StackName $StackName
    $text = Invoke-HostDocker -ServerName $ServerName -Arguments @('compose', '-f', $file, '--dry-run', 'up', '-d') -IncludeStdErr
    $found = [regex]::Matches($text, '(?m)\bContainer\s+(\S+)\s+(\w+)')
    # No container line at all means that the format changed: that is not "no change".
    if (-not $found.Count) { throw "The dry run of docker compose for $StackName gave no container." }
    @($found | Where-Object { $_.Groups[2].Value -match '^(Recreat|Creat)' } | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
}

function Assert-OnlyTargetChange {
    # After the pull: the deploy must touch the one container of the operation and nothing else.
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$Container)
    $names = @(Get-PendingContainerChange -ServerName $ServerName -StackName $StackName)
    if ($names.Count -ne 1 -or $names[0] -ne $Container) { throw "the deploy would create other containers again: $($names -join ', ')" }
}

function Get-RepoDigest {
    # repo@sha256:... of a local image. It is the way back when the prune deleted the image.
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$Image, [Parameter(Mandatory)][string]$Repository)
    $text = Invoke-HostDocker -ServerName $ServerName -Arguments @('image', 'inspect', '--format', '{{join .RepoDigests " "}}', $Image)
    $short = $Repository -replace '^docker\.io/(library/)?', ''
    @($text -split '\s+' | Where-Object { $_ -like "$short@sha256:*" -or $_ -like "$Repository@sha256:*" }) | Select-Object -First 1
}

# ---------------------------------------------------------------- Komodo

function Invoke-Komodo {
    param(
        [Parameter(Mandatory)][ValidateSet('read', 'execute')][string]$Kind,
        [Parameter(Mandatory)][string]$Type,
        [hashtable]$Params = @{}
    )
    # Only these requests. Never Destroy, never write.
    $allowedTypes = @('ListStacks', 'GetStack', 'ListStackServices', 'GetUpdate', 'PullStack', 'DeployStack', 'RestartStack', 'StopStack')
    if ($Type -notin $allowedTypes) { throw "Komodo request $Type is not allowed in claude-ops." }
    if ($Kind -eq 'execute') {
        if (@($Params['services']).Count -ne 1 -or -not @($Params['services'])[0]) { throw "Komodo $Type must name exactly one service." }
        # Never a second try: the first request can be in progress.
        return Invoke-KomodoRequest -Kind $Kind -Type $Type -Params $Params
    }
    foreach ($attempt in 1..3) {
        try { return Invoke-KomodoRequest -Kind $Kind -Type $Type -Params $Params }
        catch { if ($attempt -eq 3) { throw }; Wait-Seconds 5 }
    }
}

function Wait-KomodoUpdate {
    # An execute request returns an Update object. Wait until it is Complete.
    param([Parameter(Mandatory)]$Update, [int]$TimeoutSeconds = 900)
    $id = $null
    if ($Update.PSObject.Properties['id']) { $id = $Update.id }
    elseif ($Update.PSObject.Properties['_id']) { $id = $Update._id.'$oid' }
    if (-not $id) { throw 'Komodo did not return an update id.' }

    $deadline = (Get-Now).AddSeconds($TimeoutSeconds)
    do {
        # Komodo can be away for a moment. Only the time limit ends the wait.
        $current = $null
        try { $current = Invoke-Komodo -Kind read -Type GetUpdate -Params @{ id = $id } } catch { $current = $null }
        if ($current -and $current.status -eq 'Complete') {
            $failedStages = @($current.logs | Where-Object { -not $_.success } | ForEach-Object { $_.stage })
            return [pscustomobject]@{ Id = $id; Success = [bool]$current.success; FailedStages = $failedStages }
        }
        Wait-Seconds 3
    } while ((Get-Now) -lt $deadline)
    return [pscustomobject]@{ Id = $id; Success = $false; FailedStages = @('timeout') }
}

function Invoke-StackAction {
    # PullStack, DeployStack, RestartStack or StopStack of one service. Waits for the end.
    param([Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName)
    Wait-KomodoUpdate -Update (Invoke-Komodo -Kind execute -Type $Type -Params @{ stack = $StackName; services = @($ServiceName) })
}

function Get-ServiceRecord {
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName)
    $record = @(Invoke-Komodo -Kind read -Type ListStackServices -Params @{ stack = $StackName }) |
        Where-Object { $_.service -eq $ServiceName } | Select-Object -First 1
    if (-not $record) { throw "Service $ServiceName not found in stack $StackName." }
    return $record
}

# ---------------------------------------------------------------- health

function Test-ServiceProbe {
    # One functional test from outside the container. Never returns the content: a log can have secrets.
    param([Parameter(Mandatory)][hashtable]$Entry, [Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$StartedAt)
    $probe = $Entry['Probe']
    try {
        switch ($probe['Type']) {
            'Http' {
                $answer = Invoke-HttpProbe -Url $probe['Url']
                if ($answer.StatusCode -ne 200) { return [pscustomobject]@{ Ok = $false; Reason = "HTTP $($answer.StatusCode) from $($probe['Url'])" } }
                if ($answer.Content -notmatch $probe['Pattern']) { return [pscustomobject]@{ Ok = $false; Reason = "unexpected answer from $($probe['Url'])" } }
            }
            'Log' {
                $log = Invoke-HostDocker -ServerName $ServerName -Arguments @('logs', '--since', $StartedAt, $Container) -IncludeStdErr
                if ($log -notmatch $probe['Pattern']) { return [pscustomobject]@{ Ok = $false; Reason = "the log has no line with '$($probe['Pattern'])' after the start" } }
            }
            default { return [pscustomobject]@{ Ok = $false; Reason = "unknown probe type $($probe['Type'])" } }
        }
    }
    catch { return [pscustomobject]@{ Ok = $false; Reason = "probe error: $($_.Exception.Message)" } }
    return [pscustomobject]@{ Ok = $true; Reason = 'probe passed' }
}

function Get-BaselineRefusal {
    # The service must be good BEFORE the change. If not, a failed check would blame the new image,
    # and the rollback would fail the same check. A log probe needs a fresh start, so it cannot run here.
    param([Parameter(Mandatory)][hashtable]$Entry, [Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)]$State)
    if ($State.Health -notin @('healthy', 'none')) { "the container is $($State.Health) before the change"; return }
    if ($Entry['Probe']['Type'] -ne 'Http') { return }
    foreach ($attempt in 1..3) {
        $probe = Test-ServiceProbe -Entry $Entry -ServerName $ServerName -Container $Container -StartedAt $State.StartedAt
        if ($probe.Ok) { return }
        if ($attempt -lt 3) { Wait-Seconds 5 }
    }
    "the probe fails before the change: $($probe.Reason)"
}

function Get-DriftRefusal {
    # A compose change that waits would arrive with the update, and the rollback would not undo it.
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$StackName)
    $names = @(Get-PendingContainerChange -ServerName $ServerName -StackName $StackName)
    if ($names.Count) { "a compose change waits for these containers: $($names -join ', ')" }
}

function Watch-ServiceHealth {
    # Watches the container after a deploy. OK only if it stays stable AND the probe passes.
    # Unreachable = $true means "no answer from the host": the result is not known.
    param(
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$ExpectedImageId,
        [Parameter(Mandatory)][hashtable]$Entry
    )
    $watch = [int]$Entry['WatchSeconds']
    $limit = $watch + $script:ExtraWatchSeconds
    $begin = Get-Now
    $baseline = $null
    $result = { param($Ok, $Reason, $Unreachable = $false) [pscustomobject]@{ Ok = $Ok; Reason = $Reason; Unreachable = $Unreachable } }
    while ($true) {
        Wait-Seconds 10
        $elapsed = ((Get-Now) - $begin).TotalSeconds
        try { $state = Get-ContainerState -ServerName $ServerName -Container $Container }
        catch {
            # One failed call is not a failed service. Decide only at the limit.
            if ($elapsed -lt $limit) { continue }
            $away = $_.Exception.Message.StartsWith($script:UnreachablePrefix)
            return & $result $false $(if ($away) { "no answer from $ServerName" } else { 'container not found' }) $away
        }
        if ($state.Health -eq 'unhealthy') { return & $result $false 'container is unhealthy' }
        if ($state.Status -ne 'running') {
            if ($elapsed -lt $watch) { continue }
            return & $result $false "container status is $($state.Status)"
        }
        if ($null -eq $baseline) { $baseline = $state; continue }
        if ($state.Restarts -ne $baseline.Restarts -or $state.StartedAt -ne $baseline.StartedAt) { return & $result $false 'container restarted during the check' }
        if ($state.ImageId -ne $ExpectedImageId) { return & $result $false 'container does not use the expected image' }
        if ($elapsed -lt $watch) { continue }
        if ($state.Health -notin @('healthy', 'none')) {
            if ($elapsed -lt $limit) { continue }
            return & $result $false "health is $($state.Health) at the end of the check"
        }
        $probe = Test-ServiceProbe -Entry $Entry -ServerName $ServerName -Container $Container -StartedAt $state.StartedAt
        if ($probe.Ok) { return & $result $true 'running, stable, probe passed' }
        if ($elapsed -ge $limit) { return & $result $false $probe.Reason }
    }
}

# ---------------------------------------------------------------- data of a service

function Invoke-DataScript {
    # Runs service_data.py from the live clone of the host. Returns its JSON object.
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string[]]$Arguments)
    $server = $script:Config.Servers[$ServerName]
    Invoke-HostProgram -ServerName $ServerName -Program 'python3' -Arguments (@("$($server['LiveClone'])/$($script:Config.DataScript)") + $Arguments) | ConvertFrom-Json
}

function Stop-TargetService {
    # Stops the one service of the operation and proves it.
    param([Parameter(Mandatory)][hashtable]$Operation)
    $stop = Invoke-StackAction -Type StopStack -StackName $Operation['stack'] -ServiceName $Operation['service']
    if (-not $stop.Success) { throw "StopStack failed: $($stop.FailedStages -join ', ')" }
    $state = Get-ContainerState -ServerName $Operation['server'] -Container $Operation['container']
    if ($state.Status -eq 'running') { throw 'the container still runs after StopStack' }
}

function Save-ServiceData {
    # Stops the service and copies its data. The deploy that follows starts it again.
    param([Parameter(Mandatory)][hashtable]$Operation, [Parameter(Mandatory)][hashtable]$Entry)
    if ($Entry['NoData']) { return }
    Save-Operation $Operation 'stopping'
    Stop-TargetService $Operation
    $data = $Entry['Data']
    $store = '{0}/{1}' -f $script:Config.Servers[$Operation['server']]['BackupRoot'], $Operation['stack']
    $arguments = @('backup', $data['Root'], $store, '--keep', '3') + @($data['Exclude'] | ForEach-Object { '--exclude'; $_ })
    $Operation['backup'] = (Invoke-DataScript -ServerName $Operation['server'] -Arguments $arguments).backup
}

function Test-ServiceData {
    # The typical failure here is a healthy container with an empty database.
    param([Parameter(Mandatory)][hashtable]$Operation, [Parameter(Mandatory)][hashtable]$Entry)
    if ($Entry['NoData'] -or -not @($Entry['Data']['Keys']).Count) { return [pscustomobject]@{ Ok = $true; Reason = 'no row count'; Unreachable = $false } }
    $arguments = @('check', $Entry['Data']['Root'], $Operation['backup']) + @($Entry['Data']['Keys'] | ForEach-Object { '--key'; $_ })
    if (-not $script:Config.Servers[$Operation['server']]['SshHost']) { $arguments += '--immutable' }
    foreach ($attempt in 1..3) {
        try { Invoke-DataScript -ServerName $Operation['server'] -Arguments $arguments | Out-Null; return [pscustomobject]@{ Ok = $true; Reason = 'row counts OK'; Unreachable = $false } }
        catch { $problem = $_.Exception.Message }
        if ($attempt -lt 3) { Wait-Seconds 5 }
    }
    [pscustomobject]@{ Ok = $false; Reason = $problem; Unreachable = $problem.StartsWith($script:UnreachablePrefix) }
}

function Test-ServiceAfterChange {
    # Everything that a changed service must pass: stable container, probe, data.
    param([Parameter(Mandatory)][hashtable]$Operation)
    $entry = Get-CatalogEntry $Operation['stack'] $Operation['service']
    $check = Watch-ServiceHealth -ServerName $Operation['server'] -Container $Operation['container'] -ExpectedImageId $Operation['newImageId'] -Entry $entry
    if (-not $check.Ok) { return $check }
    $data = Test-ServiceData -Operation $Operation -Entry $entry
    if (-not $data.Ok) { return $data }
    [pscustomobject]@{ Ok = $true; Reason = "$($check.Reason), $($data.Reason)"; Unreachable = $false }
}

function Restore-ServiceData {
    # Part of a rollback. Only if the new version could write, only one time, and only in the
    # first minutes. Later the data also has the work of Faginux, so he decides (dataDecision).
    param([Parameter(Mandatory)][hashtable]$Operation)
    if (-not $Operation['backup'] -or -not $Operation['deployedAt'] -or -not $Operation['dataTouched'] -or $Operation['dataRestored']) { return }
    if ($Operation['dataDecision'] -eq 'Keep') { return }
    if ($Operation['dataDecision'] -ne 'Restore' -and ((Get-Now) - [datetime]$Operation['deployedAt']) -gt $script:Config.RestoreWindow) {
        throw "the new version ran for more than $($script:Config.RestoreWindow.TotalMinutes) minutes. Faginux decides: Recover with -Data Restore (back to $($Operation['backup'])) or -Data Keep"
    }
    Stop-TargetService $Operation
    $root = (Get-CatalogEntry $Operation['stack'] $Operation['service'])['Data']['Root']
    Invoke-DataScript -ServerName $Operation['server'] -Arguments @('restore', $root, $Operation['backup']) | Out-Null
    $Operation['dataRestored'] = $true
    Save-Operation $Operation
}

# ---------------------------------------------------------------- files: state, operation, bad images

function Get-StatePath {
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName, [switch]$Inflight)
    Join-Path $script:Config.StateDirectory ('{0}__{1}{2}.json' -f $StackName, $ServiceName, $(if ($Inflight) { '.inflight' } else { '' }))
}

function Write-JsonFile {
    # Writes a temporary file, then renames it. A power cut never leaves half a file.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Value)
    $temporary = "$Path.tmp"
    ConvertTo-Json -InputObject $Value -Depth 6 | Set-Content -LiteralPath $temporary -Encoding utf8
    [System.IO.File]::Move($temporary, $Path, $true)
}

function Read-JsonFile {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
}

function Save-Operation {
    param([Parameter(Mandatory)][hashtable]$Operation, [string]$Phase)
    if ($Phase) { $Operation['phase'] = $Phase }
    $Operation['updatedAt'] = (Get-Now).ToString('o')
    Write-JsonFile -Path (Get-StatePath $Operation['stack'] $Operation['service'] -Inflight) -Value $Operation
}

function Clear-Operation {
    param([Parameter(Mandatory)][hashtable]$Operation)
    Remove-Item -LiteralPath (Get-StatePath $Operation['stack'] $Operation['service'] -Inflight) -ErrorAction SilentlyContinue
}

function Complete-Operation {
    # The change is complete: the operation becomes the state.
    param([Parameter(Mandatory)][hashtable]$Operation, [Parameter(Mandatory)][string]$Phase)
    $Operation['phase'] = $Phase
    $Operation['updatedAt'] = (Get-Now).ToString('o')
    Write-JsonFile -Path (Get-StatePath $Operation['stack'] $Operation['service']) -Value $Operation
    Clear-Operation $Operation
}

function Get-InterruptedOperation {
    param([string]$StackName, [string]$ServiceName)
    if (-not (Test-Path -LiteralPath $script:Config.StateDirectory)) { return }
    foreach ($file in Get-ChildItem -LiteralPath $script:Config.StateDirectory -Filter '*.inflight.json' -File) {
        $operation = Read-JsonFile $file.FullName
        if ($StackName -and $operation['stack'] -ne $StackName) { continue }
        if ($ServiceName -and $operation['service'] -ne $ServiceName) { continue }
        $operation
    }
}

function Get-BadImageList {
    # Reads the list. Also reads knownBadImageId of the state files of the first version.
    $list = @(Read-JsonFile (Join-Path $script:Config.StateDirectory 'bad-images.json') | Where-Object { $_ } | ForEach-Object { $_['digest'] })
    if (Test-Path -LiteralPath $script:Config.StateDirectory) {
        foreach ($file in Get-ChildItem -LiteralPath $script:Config.StateDirectory -Filter '*__*.json' -File) {
            $old = Read-JsonFile $file.FullName
            if ($old['knownBadImageId']) { $list += $old['knownBadImageId'] }
        }
    }
    return $list
}

function Add-BadImage {
    param([Parameter(Mandatory)][hashtable]$Operation, [Parameter(Mandatory)][string]$Reason)
    $digest = $Operation['newDigest']
    if (-not $digest -or $digest -in @(Get-BadImageList)) { return }
    $path = Join-Path $script:Config.StateDirectory 'bad-images.json'
    $list = @(Read-JsonFile $path | Where-Object { $_ })
    $list += @{ stack = $Operation['stack']; service = $Operation['service']; digest = $digest; reason = $Reason; time = (Get-Now).ToString('s') }
    Write-JsonFile -Path $path -Value @($list)
}

# ---------------------------------------------------------------- results

function New-Result {
    param([Parameter(Mandatory)][int]$ExitCode, [Parameter(Mandatory)][hashtable]$Data)
    $Data['exitCode'] = $ExitCode
    $Data['ok'] = $ExitCode -eq 0
    return $Data
}

function Get-CatalogEntry {
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName)
    $script:Catalog["$StackName/$ServiceName"]
}

function Get-CommonRefusal {
    # The reasons that apply to each action. An empty list means "go on".
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName, [Parameter(Mandatory)][string]$Mode)
    if ($StackName -in $script:BlockedStacks) { "stack $StackName is excluded (update by hand)"; return }
    $entry = Get-CatalogEntry $StackName $ServiceName
    if (-not $entry) { "service $StackName/$ServiceName is not in the approved list"; return }
    if ($entry['Mode'] -ne $Mode) { "service $StackName/$ServiceName uses the mode $($entry['Mode']), not $Mode" }
    if (-not $entry['Probe']) { "service $StackName/$ServiceName has no probe" }
    if (-not $entry['NoData'] -and -not $entry['Data']) { "service $StackName/$ServiceName has no backup rule" }
    if (@(Get-InterruptedOperation).Count) { 'an earlier action stopped in the middle: run the action Recover first' }
}

# ---------------------------------------------------------------- update of a floating tag

function Get-UpdateRefusal {
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName, $Record)
    $reasons = @(Get-CommonRefusal -StackName $StackName -ServiceName $ServiceName -Mode 'tag')
    if ($reasons.Count) { return $reasons }
    if ((Invoke-Komodo -Kind read -Type GetStack -Params @{ stack = $StackName }).config.auto_pull) { 'auto_pull is true: the rollback would not work' }
    if (-not $Record) { $Record = Get-ServiceRecord -StackName $StackName -ServiceName $ServiceName }
    if (-not $Record.container) { 'no container for this service'; return }
    if ($Record.container.state -ne 'running') { "container is $($Record.container.state), not running"; return }
    $image = (Get-ContainerState -ServerName $Record.container.server_name -Container $Record.container.name).ImageRef
    if ($image -match $script:BlockedImagePattern) { "image $image is a database or a cache" }
    if ($image -match '@sha256:') { "image $image is pinned by digest (use BumpPin)" }
    # No tag in the last path part means the tag latest (for example ghcr.io/fuzzygrim/yamtrack).
    elseif ($image -match ':[^/]+$' -and $image -notmatch ':latest$') { "image $image does not use the tag latest" }
}

function Restore-PreviousImage {
    # Puts the tag back on the old image. If the prune deleted that image, pull it by digest.
    param([Parameter(Mandatory)][hashtable]$Operation)
    $server = $Operation['server']
    $source = $Operation['oldImageId']
    try { Invoke-HostDocker -ServerName $server -Arguments @('image', 'inspect', '--format', '{{.Id}}', $source) | Out-Null }
    catch {
        if ($_.Exception.Message.StartsWith($script:UnreachablePrefix)) { throw }
        $source = $Operation['oldRepoDigest']
        if (-not $source) { throw 'the old image is not on the host and its digest is not known' }
        Invoke-HostDocker -ServerName $server -Arguments @('pull', '--quiet', $source) | Out-Null
    }
    Invoke-HostDocker -ServerName $server -Arguments @('tag', $source, $Operation['imageRef']) | Out-Null
}

function Invoke-TagRollback {
    # Old image back on the tag, deploy, watch. Never throws.
    param([Parameter(Mandatory)][hashtable]$Operation)
    try {
        Restore-PreviousImage $Operation
        Restore-ServiceData $Operation
        $deploy = Invoke-StackAction -Type DeployStack -StackName $Operation['stack'] -ServiceName $Operation['service']
        if (-not $deploy.Success) { return [pscustomobject]@{ Ok = $false; Reason = "rollback deploy failed: $($deploy.FailedStages -join ', ')" } }
        $check = Watch-ServiceHealth -ServerName $Operation['server'] -Container $Operation['container'] -ExpectedImageId $Operation['oldImageId'] -Entry (Get-CatalogEntry $Operation['stack'] $Operation['service'])
        return [pscustomobject]@{ Ok = $check.Ok; Reason = $check.Reason }
    }
    catch { return [pscustomobject]@{ Ok = $false; Reason = "rollback raised an error: $($_.Exception.Message)" } }
}

function Complete-FailedChange {
    # Common end of a failed update or bump: rollback, files, result with exit code 2 or 3.
    param([Parameter(Mandatory)][hashtable]$Operation, [Parameter(Mandatory)][string]$Failure, [Parameter(Mandatory)][scriptblock]$Rollback)
    $Operation['failure'] = $Failure
    # The new image is bad only if it really ran and the old image then passes the same check.
    # If Komodo, the network or the probe path is the problem, the image can be tried again.
    # The data needs a restore unless the container still has the old image.
    try {
        $image = (Get-ContainerState -ServerName $Operation['server'] -Container $Operation['container']).ImageId
        if ($image -eq $Operation['newImageId']) { $Operation['newImageRan'] = $true }
        if ($image -ne $Operation['oldImageId']) { $Operation['dataTouched'] = $true }
    }
    catch { $Operation['dataTouched'] = $true }
    Save-Operation $Operation 'rolling-back'
    $outcome = & $Rollback
    $data = @{
        stack = $Operation['stack']; service = $Operation['service']; changed = $true
        updateFailure = $Failure; rollbackOk = $outcome.Ok; rollbackCheck = $outcome.Reason
        oldImageId = $Operation['oldImageId']; failedDigest = $Operation['newDigest']
        backup = $Operation['backup']; dataRestored = [bool]$Operation['dataRestored']
    }
    $data['imageRefusedFromNow'] = [bool]($outcome.Ok -and $Operation['newImageRan'])
    if ($outcome.PSObject.Properties['Warning'] -and $outcome.Warning) { $data['warning'] = $outcome.Warning }
    if ($outcome.Ok) {
        if ($Operation['newImageRan']) { Add-BadImage $Operation $Failure }
        Complete-Operation $Operation 'rolled-back'
        # The service is good, but origin is not. Recover repeats only the Git part.
        if ($data['warning']) { Save-Operation $Operation 'git-pending' }
        return New-Result 2 $data
    }
    # The operation file stays: no other change can start before Recover or a person repairs this.
    Save-Operation $Operation 'rollback-failed'
    return New-Result 3 $data
}

function Invoke-ServiceUpdate {
    # ExpectedDigest: the digest that the caller checked. Another digest after the pull stops the update.
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName, [string]$ExpectedDigest, [switch]$Execute)
    $id = @{ stack = $StackName; service = $ServiceName }
    $reasons = @(Get-CommonRefusal -StackName $StackName -ServiceName $ServiceName -Mode 'tag')
    if ($reasons.Count) { return New-Result 1 ($id + @{ refusedBecause = $reasons }) }
    $record = Get-ServiceRecord -StackName $StackName -ServiceName $ServiceName
    $reasons = @(Get-UpdateRefusal -StackName $StackName -ServiceName $ServiceName -Record $record)
    if ($reasons.Count) { return New-Result 1 ($id + @{ refusedBecause = $reasons }) }

    $entry = Get-CatalogEntry $StackName $ServiceName
    $server = $record.container.server_name
    $container = $record.container.name
    $before = Get-ContainerState -ServerName $server -Container $container
    $repository = Get-RepositoryName $before.ImageRef
    # The prune can delete the image, not its name. A container can run without that record.
    $oldRepoDigest = $null
    try { $oldRepoDigest = Get-RepoDigest -ServerName $server -Image $before.ImageId -Repository $repository } catch { $oldRepoDigest = $null }
    if (-not $oldRepoDigest) { return New-Result 1 ($id + @{ refusedBecause = @('the running image has no registry digest: a rollback would not be sure') }) }

    $reasons = @(Get-BaselineRefusal -Entry $entry -ServerName $server -Container $container -State $before) + @(Get-DriftRefusal -ServerName $server -StackName $StackName)
    if ($ExpectedDigest -and $ExpectedDigest -in @(Get-BadImageList)) { $reasons += "$ExpectedDigest is in the list of bad images" }
    if ($reasons.Count) { return New-Result 1 ($id + @{ refusedBecause = $reasons }) }

    if (-not $Execute) {
        return New-Result 0 ($id + @{
                dryRun = $true; server = $server; container = $container; imageRef = $before.ImageRef; oldRepoDigest = $oldRepoDigest
                steps = @(
                    "Komodo PullStack stack=$StackName services=[$ServiceName]",
                    $(if ($entry['NoData']) { 'no data to copy' } else { "if there is a new image: StopStack, copy $($entry['Data']['Root']), compare the row counts after the deploy" }),
                    "if the image of $($before.ImageRef) changed and is not in the list of bad images: Komodo DeployStack",
                    "watch $container for $($entry['WatchSeconds']) s, then the probe ($($entry['Probe']['Type']))",
                    "if a step fails after the deploy starts: put $oldRepoDigest back on the tag, DeployStack, watch again"
                )
            })
    }

    $operation = $id + @{
        kind = 'tag'; server = $server; container = $container; imageRef = $before.ImageRef
        oldImageId = $before.ImageId; oldRepoDigest = $oldRepoDigest; newImageId = $null; newDigest = $null; restartUsed = $false
    }
    Save-Operation $operation 'pulling'
    try {
        $pull = Invoke-StackAction -Type PullStack -StackName $StackName -ServiceName $ServiceName
        if (-not $pull.Success) { throw "PullStack failed: $($pull.FailedStages -join ', ')" }
        $newImageId = Invoke-HostDocker -ServerName $server -Arguments @('image', 'inspect', '--format', '{{.Id}}', $before.ImageRef)
        if ($newImageId -eq $before.ImageId) {
            Clear-Operation $operation
            return New-Result 0 ($id + @{ changed = $false; message = 'No newer image: nothing deployed.' })
        }
        $newRepoDigest = Get-RepoDigest -ServerName $server -Image $before.ImageRef -Repository $repository
        $operation['newImageId'] = $newImageId
        $operation['newDigest'] = if ($newRepoDigest) { ($newRepoDigest -split '@')[1] } else { $newImageId }
        $bad = @(Get-BadImageList)
        if ($operation['newDigest'] -in $bad -or $newImageId -in $bad) { throw "the new image $($operation['newDigest']) is in the list of bad images" }
        if ($ExpectedDigest -and $operation['newDigest'] -ne $ExpectedDigest) { throw "the pull gave $($operation['newDigest']), not the checked digest ${ExpectedDigest}: the tag moved" }
        Assert-OnlyTargetChange -ServerName $server -StackName $StackName -Container $container
    }
    catch {
        # The container did not change. Take the tag back, so that no later deploy uses the new image.
        $failure = $_.Exception.Message
        try { Restore-PreviousImage $operation; Clear-Operation $operation }
        catch { return New-Result 3 ($id + @{ changed = $false; error = "$failure | the tag is not back on the old image: $($_.Exception.Message)" }) }
        return New-Result 1 ($id + @{ changed = $false; error = $failure })
    }

    $rollback = { Invoke-TagRollback $operation }
    try { Save-ServiceData -Operation $operation -Entry $entry }
    catch { return Complete-FailedChange $operation "backup before the deploy: $($_.Exception.Message)" $rollback }
    $operation['deployedAt'] = (Get-Now).ToString('o')
    Save-Operation $operation 'deploying'
    try { $deploy = Invoke-StackAction -Type DeployStack -StackName $StackName -ServiceName $ServiceName }
    catch { return Complete-FailedChange $operation "DeployStack raised an error: $($_.Exception.Message)" $rollback }
    return Complete-Deploy -Operation $operation -Deploy $deploy -Rollback $rollback
}

function Complete-Deploy {
    # From the end of DeployStack to the result. The same path for a tag and for a pin.
    param([Parameter(Mandatory)][hashtable]$Operation, [Parameter(Mandatory)]$Deploy, [Parameter(Mandatory)][scriptblock]$Rollback)
    if (-not $Deploy.Success) {
        return Complete-FailedChange $Operation "DeployStack failed: $($Deploy.FailedStages -join ', ')" $Rollback
    }
    try { $check = Test-ServiceAfterChange $Operation }
    catch { return Complete-FailedChange $Operation "the check raised an error: $($_.Exception.Message)" $Rollback }
    if ($check.Ok) {
        Complete-Operation $Operation 'updated'
        return New-Result 0 @{
            stack = $Operation['stack']; service = $Operation['service']; changed = $true; check = $check.Reason
            oldImageId = $Operation['oldImageId']; newImageId = $Operation['newImageId']; newDigest = $Operation['newDigest']
            commit = $Operation['commit']; backup = $Operation['backup']
        }
    }
    if ($check.Unreachable) {
        # A rollback needs the same host. Recover decides when the host answers again.
        Save-Operation $Operation 'unverified'
        return New-Result 3 @{ stack = $Operation['stack']; service = $Operation['service']; changed = $true; error = "The new image runs or not: $($check.Reason). Run Recover when the host answers." }
    }
    return Complete-FailedChange $Operation $check.Reason $Rollback
}

# ---------------------------------------------------------------- pin bump

function Invoke-CloneGit {
    # Git in the automation clone.
    param([Parameter(Mandatory)][string[]]$Arguments)
    $result = Invoke-Native -FilePath 'git' -Arguments (@('-C', $script:Config.AutomationClone) + $Arguments)
    if ($result.ExitCode -ne 0) { throw "git $($Arguments[0]) in the automation clone failed: $($result.StdErr)" }
    return $result.StdOut
}

function Invoke-LiveGit {
    # Git in the clone that Komodo deploys from. Only read, fetch, merge --ff-only, and the
    # checkout of one compose file that this engine changed itself (Set-LivePin).
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string[]]$Arguments)
    if ($Arguments[0] -notin @('status', 'diff', 'rev-parse', 'rev-list', 'fetch', 'merge', 'checkout')) { throw "git $($Arguments[0]) is not allowed in a live clone." }
    if ($Arguments[0] -eq 'checkout' -and ($Arguments.Count -ne 3 -or $Arguments[1] -ne '--' -or $Arguments[2] -notin @($script:Catalog.Values | ForEach-Object { $_['ComposePath'] }))) { throw 'Only the checkout of one compose file of the catalog is allowed in a live clone.' }
    if ($Arguments[0] -eq 'merge' -and '--ff-only' -notin $Arguments) { throw 'Only merge --ff-only is allowed in a live clone.' }
    Invoke-HostProgram -ServerName $ServerName -Program 'git' -Arguments (@('-C', $script:Config.Servers[$ServerName]['LiveClone']) + $Arguments)
}

function Get-PinFromText {
    # Reads the one image line of a repository in a compose text. Returns the parts.
    param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$ImageRepo)
    $pattern = '(?m)^(?<head>[ \t]*image:[ \t]*)' + [regex]::Escape($ImageRepo) + ':(?<tag>[^@\s]+)@(?<digest>sha256:[0-9a-f]{64})(?<tail>[ \t]*\r?)$'
    $found = [regex]::Matches($Text, $pattern)
    if ($found.Count -ne 1) { throw "Expected exactly one pinned image line for $ImageRepo, found $($found.Count)." }
    [pscustomobject]@{ Tag = $found[0].Groups['tag'].Value; Digest = $found[0].Groups['digest'].Value; Pattern = $pattern }
}

function Set-PinInText {
    # Changes the one image line. Everything else stays byte for byte.
    param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$ImageRepo, [Parameter(Mandatory)][string]$Pin)
    $current = Get-PinFromText -Text $Text -ImageRepo $ImageRepo
    [regex]::Replace($Text, $current.Pattern, { param($m) $m.Groups['head'].Value + $ImageRepo + ':' + $Pin + $m.Groups['tail'].Value })
}

function Get-ClonePin {
    param([Parameter(Mandatory)][hashtable]$Entry)
    Get-PinFromText -Text ([System.IO.File]::ReadAllText((Join-Path $script:Config.AutomationClone $Entry['ComposePath']))) -ImageRepo $Entry['ImageRepo']
}

function Test-AllowedBump {
    # True only for the same prefix, major and suffix, and a higher version. Also the same minor,
    # unless AllowMinor.
    param([Parameter(Mandatory)][string]$OldTag, [Parameter(Mandatory)][string]$NewTag, [switch]$AllowMinor)
    $re = '^(?<p>v?)(?<a>\d+)\.(?<b>\d+)\.(?<c>\d+)(?<s>-[A-Za-z0-9._-]+)?$'
    $old = [regex]::Match($OldTag, $re); $new = [regex]::Match($NewTag, $re)
    if (-not $old.Success -or -not $new.Success) { return $false }
    foreach ($g in 'p', 'a', 's') { if ($old.Groups[$g].Value -ne $new.Groups[$g].Value) { return $false } }
    $oldMinor = [int]$old.Groups['b'].Value; $newMinor = [int]$new.Groups['b'].Value
    if ($newMinor -ne $oldMinor) { return ($AllowMinor -and $newMinor -gt $oldMinor) }
    return ([int]$new.Groups['c'].Value -gt [int]$old.Groups['c'].Value)
}

function Get-RegistryDigest {
    # The digest of the image index of a tag, read from the registry (no pull).
    param([Parameter(Mandatory)][string]$Reference)
    $result = Invoke-Native -FilePath 'docker' -Arguments @('buildx', 'imagetools', 'inspect', $Reference)
    if ($result.ExitCode -ne 0) { throw "Cannot read $Reference from the registry: $($result.StdErr)" }
    $m = [regex]::Match($result.StdOut, '(?m)^Digest:\s+(sha256:[0-9a-f]{64})')
    if (-not $m.Success) { throw "The registry sent no digest for $Reference." }
    return $m.Groups[1].Value
}

function Sync-AutomationClone {
    # Brings the automation clone to origin/main. Throws if it has work that nobody pushed.
    if (-not (Test-Path -LiteralPath (Join-Path $script:Config.AutomationClone '.git'))) { throw "The automation clone $($script:Config.AutomationClone) does not exist (README.md, section Automation clone)." }
    if ((Invoke-CloneGit @('rev-parse', '--abbrev-ref', 'HEAD')) -ne 'main') { throw 'The automation clone is not on main.' }
    if (Invoke-CloneGit @('status', '--porcelain')) { throw 'The automation clone has uncommitted changes.' }
    Invoke-CloneGit @('fetch', 'origin', '--quiet') | Out-Null
    if ([int](Invoke-CloneGit @('rev-list', '--count', 'origin/main..HEAD')) -ne 0) { throw 'The automation clone has commits that are not on origin.' }
    Invoke-CloneGit @('merge', '--ff-only', '--quiet', 'origin/main') | Out-Null
}

function Push-AutomationClone {
    # Pushes main. If another agent pushed first, put our commit on top and try again.
    # A push that fails can still arrive, so the truth is origin/main after a fetch.
    foreach ($attempt in 1..3) {
        $problem = $null
        try { Invoke-CloneGit @('push', '--quiet', 'origin', 'main') | Out-Null } catch { $problem = $_.Exception.Message }
        if (-not $problem) { return }
        Invoke-CloneGit @('fetch', 'origin', '--quiet') | Out-Null
        if ([int](Invoke-CloneGit @('rev-list', '--count', 'origin/main..HEAD')) -eq 0) { return }
        if ($attempt -eq 3) { throw "The push failed three times: $problem" }
        # A conflict means that another person changed the same line. Do not leave a half rebase.
        try { Invoke-CloneGit @('rebase', '--quiet', 'origin/main') | Out-Null }
        catch { try { Invoke-CloneGit @('rebase', '--abort') | Out-Null } catch { Write-Verbose 'No rebase to stop.' }; throw }
        Wait-Seconds 5
    }
}

function Get-LiveCloneRefusal {
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$ComposePath)
    $folder = (Split-Path $ComposePath -Parent).Replace('\', '/')
    Invoke-LiveGit $ServerName @('fetch', 'origin', '--quiet') | Out-Null
    $branch = Invoke-LiveGit $ServerName @('rev-parse', '--abbrev-ref', 'HEAD')
    if ($branch -ne 'main') { "the live clone on $ServerName is on branch $branch, not main" }
    # A change in another folder does not stop merge --ff-only. A change in this folder is a risk.
    if (Invoke-LiveGit $ServerName @('status', '--porcelain', '--', $folder)) { "the live clone on $ServerName has uncommitted changes in $folder" }
    if ([int](Invoke-LiveGit $ServerName @('rev-list', '--count', 'origin/main..HEAD')) -ne 0) { "the live clone on $ServerName has commits that are not pushed" }
    # The merge of the bump would also bring this change, and the drift check cannot see it before.
    if (Invoke-LiveGit $ServerName @('diff', '--name-only', 'HEAD', 'origin/main', '--', $folder)) { "a change of $folder on origin/main is not in the live clone on $ServerName" }
}

function Get-BumpRefusal {
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName, [Parameter(Mandatory)][string]$NewTag)
    $reasons = @(Get-CommonRefusal -StackName $StackName -ServiceName $ServiceName -Mode 'pin')
    if ($reasons.Count) { return $reasons }
    $entry = Get-CatalogEntry $StackName $ServiceName
    if ($entry['ImageRepo'] -match $script:BlockedImagePattern) { "image $($entry['ImageRepo']) is a database or a cache" }
    Sync-AutomationClone
    $pin = Get-ClonePin $entry
    if (-not (Test-AllowedBump -OldTag $pin.Tag -NewTag $NewTag -AllowMinor:([bool]$entry['AllowMinor']))) { "$($pin.Tag) -> $NewTag is not an allowed bump (same major and suffix, higher $(if ($entry['AllowMinor']) { 'minor or patch' } else { 'patch only' })): update by hand" }
    $config = (Invoke-Komodo -Kind read -Type GetStack -Params @{ stack = $StackName }).config
    $expected = $script:Config.Servers[$entry['Server']]['KomodoRoot'] + '/' + (Split-Path $entry['ComposePath'] -Parent).Replace('\', '/')
    if (-not $config.files_on_host -or $config.run_directory -ne $expected) { "Komodo does not run this stack from the live clone ($expected)" }
    Get-LiveCloneRefusal -ServerName $entry['Server'] -ComposePath $entry['ComposePath']
}

function Update-LiveClone {
    # DiscardFile: the compose file that Set-LivePin changed. Its change is on origin now.
    param([Parameter(Mandatory)][string]$ServerName, [string]$DiscardFile)
    Invoke-LiveGit $ServerName @('fetch', 'origin', '--quiet') | Out-Null
    if ($DiscardFile) { Invoke-LiveGit $ServerName @('checkout', '--', $DiscardFile) | Out-Null }
    Invoke-LiveGit $ServerName @('merge', '--ff-only', '--quiet', 'origin/main') | Out-Null
}

function Set-LivePin {
    # Emergency only: Forgejo does not answer, and the service needs the old pin now.
    param([Parameter(Mandatory)][hashtable]$Entry, [Parameter(Mandatory)][string]$FromPin, [Parameter(Mandatory)][string]$ToPin)
    $server = $script:Config.Servers[$Entry['Server']]
    $file = $server['LiveClone'] + '/' + $Entry['ComposePath']
    if ($server['SshHost']) {
        $expression = 's|{0}:{1}|{0}:{2}|' -f $Entry['ImageRepo'], $FromPin, $ToPin
        Invoke-HostProgram -ServerName $Entry['Server'] -Program 'sed' -Arguments @('-i', '-e', $expression, $file) | Out-Null
        # grep gives exit code 1 when the old pin is not there: that is an error here.
        Invoke-HostProgram -ServerName $Entry['Server'] -Program 'grep' -Arguments @('-qF', "$($Entry['ImageRepo']):$ToPin", $file) | Out-Null
    }
    else {
        $text = Set-PinInText -Text ([System.IO.File]::ReadAllText($file)) -ImageRepo $Entry['ImageRepo'] -Pin $ToPin
        [System.IO.File]::WriteAllText($file, $text, [System.Text.UTF8Encoding]::new($false))
    }
}

function Invoke-PinRollback {
    # Old pin back in Git and in the live clone, then (with Redeploy) deploy and watch. Never throws.
    # You can run it again: it reverts only if origin/main still has the new pin.
    param([Parameter(Mandatory)][hashtable]$Operation, [switch]$Redeploy)
    $entry = Get-CatalogEntry $Operation['stack'] $Operation['service']
    $warning = $null
    try {
        try {
            Reset-UnpushedCommit $Operation
            Sync-AutomationClone
            $oldDigest = ($Operation['oldPin'] -split '@')[1]
            if ((Get-ClonePin $entry).Digest -ne $oldDigest) {
                try { Invoke-CloneGit @('revert', '--no-edit', $Operation['commit']) | Out-Null }
                catch { try { Invoke-CloneGit @('revert', '--abort') | Out-Null } catch { Write-Verbose 'No revert to stop.' }; throw }
                Push-AutomationClone
            }
            Update-LiveClone $entry['Server'] -DiscardFile $(if ($Operation['livePatched']) { $entry['ComposePath'] } else { '' })
            $Operation['livePatched'] = $false
        }
        catch {
            if ($_.Exception.Message.StartsWith($script:UnreachablePrefix)) { throw }
            $warning = "Git did not take the revert ($($_.Exception.Message)). The live compose file on $($entry['Server']) has the old pin. Origin can still have the new pin: run Recover when Forgejo answers."
            $Operation['livePatched'] = $true
            Set-LivePin -Entry $entry -FromPin $Operation['newPin'] -ToPin $Operation['oldPin']
        }
        if (-not $Redeploy) { return [pscustomobject]@{ Ok = $true; Reason = 'pin reverted, container not changed'; Warning = $warning } }
        Restore-ServiceData $Operation
        $deploy = Invoke-StackAction -Type DeployStack -StackName $Operation['stack'] -ServiceName $Operation['service']
        if (-not $deploy.Success) { return [pscustomobject]@{ Ok = $false; Reason = "rollback deploy failed: $($deploy.FailedStages -join ', ')"; Warning = $warning } }
        $check = Watch-ServiceHealth -ServerName $Operation['server'] -Container $Operation['container'] -ExpectedImageId $Operation['oldImageId'] -Entry $entry
        return [pscustomobject]@{ Ok = $check.Ok; Reason = $check.Reason; Warning = $warning }
    }
    catch { return [pscustomobject]@{ Ok = $false; Reason = "rollback raised an error: $($_.Exception.Message)"; Warning = $warning } }
}

function Reset-UnpushedCommit {
    # Takes back the edit, and one commit (bump or revert) that is not on origin.
    # Only in the automation clone, and only if that commit changed this one file.
    # The hash can differ from the saved one: a rebase in the push gives a new hash.
    param([Parameter(Mandatory)][hashtable]$Operation)
    $file = (Get-CatalogEntry $Operation['stack'] $Operation['service'])['ComposePath']
    $countAhead = { [int](Invoke-CloneGit @('rev-list', '--count', 'origin/main..HEAD')) }
    if ((& $countAhead) -gt 0) {
        # A push that gave an error can still be on origin. Ask before the reset.
        Invoke-CloneGit @('fetch', 'origin', '--quiet') | Out-Null
        if ((& $countAhead) -eq 1 -and (Invoke-CloneGit @('diff', '--name-only', 'HEAD~1', 'HEAD')) -eq $file) {
            Invoke-CloneGit @('reset', '--quiet', '--mixed', 'HEAD~1') | Out-Null
        }
    }
    if (Invoke-CloneGit @('status', '--porcelain', '--', $file)) {
        Invoke-CloneGit @('reset', '--quiet', '--', $file) | Out-Null
        Invoke-CloneGit @('checkout', '--quiet', '--', $file) | Out-Null
    }
}

function Invoke-PinBump {
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName, [Parameter(Mandatory)][string]$NewTag, [string]$ExpectedDigest, [switch]$Execute)
    $id = @{ stack = $StackName; service = $ServiceName; toTag = $NewTag }
    $reasons = @(Get-BumpRefusal -StackName $StackName -ServiceName $ServiceName -NewTag $NewTag)
    if ($reasons.Count) { return New-Result 1 ($id + @{ refusedBecause = $reasons }) }

    $entry = Get-CatalogEntry $StackName $ServiceName
    $repo = $entry['ImageRepo']
    $pin = Get-ClonePin $entry
    $newDigest = Get-RegistryDigest -Reference "${repo}:$NewTag"
    if ($ExpectedDigest -and $newDigest -ne $ExpectedDigest) { return New-Result 1 ($id + @{ refusedBecause = @("the registry gives $newDigest, not the checked digest ${ExpectedDigest}: the tag moved") }) }
    if ($newDigest -eq $pin.Digest) { return New-Result 0 ($id + @{ changed = $false; message = 'The pin already has this digest: nothing to do.' }) }
    if ($newDigest -in @(Get-BadImageList)) { return New-Result 1 ($id + @{ refusedBecause = @("$newDigest is in the list of bad images") }) }
    $record = Get-ServiceRecord -StackName $StackName -ServiceName $ServiceName
    if (-not $record.container -or $record.container.state -ne 'running') { return New-Result 1 ($id + @{ refusedBecause = @('the container is not running') }) }
    $server = $record.container.server_name
    if ($server -ne $entry['Server']) { return New-Result 1 ($id + @{ refusedBecause = @("the container runs on $server, not on $($entry['Server'])") }) }
    $container = $record.container.name
    $before = Get-ContainerState -ServerName $server -Container $container
    $reasons = @(Get-BaselineRefusal -Entry $entry -ServerName $server -Container $container -State $before) + @(Get-DriftRefusal -ServerName $server -StackName $StackName)
    if ($reasons.Count) { return New-Result 1 ($id + @{ refusedBecause = $reasons }) }

    $operation = @{
        stack = $StackName; service = $ServiceName; kind = 'pin'; server = $server; container = $container
        imageRef = $before.ImageRef; oldImageId = $before.ImageId; newImageId = $null; newDigest = $newDigest
        oldPin = "$($pin.Tag)@$($pin.Digest)"; newPin = "$NewTag@$newDigest"; commit = $null; restartUsed = $false
    }
    if (-not $Execute) {
        return New-Result 0 ($id + @{
                dryRun = $true; server = $server; container = $container; oldPin = $operation['oldPin']; newPin = $operation['newPin']
                steps = @(
                    "automation clone: change one line of $($entry['ComposePath']), commit, push to origin main",
                    "live clone on ${server}: merge --ff-only, compose config --quiet",
                    $(if ($entry['NoData']) { 'no data to copy' } else { "before the deploy: StopStack, copy $($entry['Data']['Root'])" }),
                    "Komodo PullStack, then DeployStack for stack=$StackName services=[$ServiceName]",
                    "watch $container for $($entry['WatchSeconds']) s, then the probe ($($entry['Probe']['Type']))",
                    'if a step fails: revert commit, push, live clone, DeployStack, watch again'
                )
            })
    }

    try {
        Save-Operation $operation 'edited'
        $file = Join-Path $script:Config.AutomationClone $entry['ComposePath']
        $text = Set-PinInText -Text ([System.IO.File]::ReadAllText($file)) -ImageRepo $repo -Pin $operation['newPin']
        [System.IO.File]::WriteAllText($file, $text, [System.Text.UTF8Encoding]::new($false))
        $stat = Invoke-CloneGit @('diff', '--numstat', '--', $entry['ComposePath'])
        if ($stat -notmatch '^1\s+1\s') { throw "The edit changed more than one line ($stat)." }
        Invoke-CloneGit @('add', '--', $entry['ComposePath']) | Out-Null
        Invoke-CloneGit @('commit', '--quiet', '-m', "chore(images): bump $repo to $NewTag (claude-ops)", '-m', "Old pin $($pin.Tag), new pin $NewTag. Automatic bump.") | Out-Null
        $operation['commit'] = Invoke-CloneGit @('rev-parse', 'HEAD')
        Save-Operation $operation 'committed'
        Push-AutomationClone
        # A rebase in the push gives the commit a new name.
        $operation['commit'] = Invoke-CloneGit @('rev-parse', 'HEAD')
        Save-Operation $operation 'pushed'
        $liveCommit = Invoke-LiveGit $server @('rev-parse', 'HEAD')
        Update-LiveClone $server
        # Another person can push to this folder after the first check. Only the pin line may arrive.
        $folder = (Split-Path $entry['ComposePath'] -Parent).Replace('\', '/')
        $arrived = Invoke-LiveGit $server @('diff', '--numstat', $liveCommit, 'HEAD', '--', $folder)
        if ($arrived -notmatch "^1\s+1\s+$([regex]::Escape($entry['ComposePath']))$") { throw "the merge brought more than the pin line into ${folder}: $arrived" }
        $compose = $script:Config.Servers[$server]['LiveClone'] + '/' + $entry['ComposePath']
        Invoke-HostDocker -ServerName $server -Arguments @('compose', '-f', $compose, 'config', '--quiet') | Out-Null
        $pull = Invoke-StackAction -Type PullStack -StackName $StackName -ServiceName $ServiceName
        if (-not $pull.Success) { throw "PullStack failed: $($pull.FailedStages -join ', ')" }
        $operation['newImageId'] = Invoke-HostDocker -ServerName $server -Arguments @('image', 'inspect', '--format', '{{.Id}}', "$repo@$newDigest")
        if ($operation['newImageId'] -eq $before.ImageId) { throw 'The new image did not arrive (the image ID is the same).' }
        Assert-OnlyTargetChange -ServerName $server -StackName $StackName -Container $container
    }
    catch {
        # The container did not change. Take the pin back.
        $failure = $_.Exception.Message
        $undo = Undo-UndeployedPin $operation
        $data = $id + @{ changed = $false; error = "Before the deploy: $failure"; undo = $undo.Reason; commit = $operation['commit'] }
        if ($undo.Warning) { $data['warning'] = $undo.Warning }
        if ($undo.Ok -and $undo.Warning) { Save-Operation $operation 'git-pending' }
        elseif ($undo.Ok) { Clear-Operation $operation }
        return New-Result $(if (-not $undo.Ok) { 3 } elseif ($undo.Warning) { 2 } else { 1 }) $data
    }

    $rollback = { Invoke-PinRollback $operation -Redeploy }
    try { Save-ServiceData -Operation $operation -Entry $entry }
    catch { return Complete-FailedChange $operation "backup before the deploy: $($_.Exception.Message)" $rollback }
    $operation['deployedAt'] = (Get-Now).ToString('o')
    Save-Operation $operation 'deploying'
    try { $deploy = Invoke-StackAction -Type DeployStack -StackName $StackName -ServiceName $ServiceName }
    catch { return Complete-FailedChange $operation "DeployStack raised an error: $($_.Exception.Message)" $rollback }
    return Complete-Deploy -Operation $operation -Deploy $deploy -Rollback $rollback
}

function Undo-UndeployedPin {
    # Takes back a pin that never reached a container. Never throws.
    param([Parameter(Mandatory)][hashtable]$Operation)
    try {
        if ($Operation['phase'] -in @('edited', 'committed')) {
            Reset-UnpushedCommit $Operation
            $entry = Get-CatalogEntry $Operation['stack'] $Operation['service']
            # The push can arrive although it gave an error. Then origin needs a revert.
            if ((Get-ClonePin $entry).Digest -eq ($Operation['oldPin'] -split '@')[1]) {
                return [pscustomobject]@{ Ok = $true; Reason = 'edit taken back, nothing pushed'; Warning = $null }
            }
        }
        return Invoke-PinRollback $Operation
    }
    catch { return [pscustomobject]@{ Ok = $false; Reason = "undo raised an error: $($_.Exception.Message)"; Warning = $null } }
}

# ---------------------------------------------------------------- recovery

function Repair-Operation {
    # Finishes one operation that stopped in the middle (crash, reboot, host away).
    param([Parameter(Mandatory)][hashtable]$Operation)
    $id = @{ stack = $Operation['stack']; service = $Operation['service']; phase = $Operation['phase'] }
    $entry = Get-CatalogEntry $Operation['stack'] $Operation['service']
    if (-not $entry) { return New-Result 3 ($id + @{ error = 'the service is not in the approved list any more: repair it by hand' }) }
    $isPin = $Operation['kind'] -eq 'pin'

    if ($Operation['phase'] -in @('pulling', 'edited', 'committed', 'pushed', 'git-pending')) {
        # The container has the old image. Take back only the preparation (tag, pin in Git).
        if ($isPin) { $undo = Undo-UndeployedPin $Operation }
        else {
            try { Restore-PreviousImage $Operation; $undo = [pscustomobject]@{ Ok = $true; Reason = 'the tag is back on the old image'; Warning = $null } }
            catch { $undo = [pscustomobject]@{ Ok = $false; Reason = $_.Exception.Message; Warning = $null } }
        }
        if (-not $undo.Ok) { return New-Result 3 ($id + @{ error = $undo.Reason }) }
        $data = $id + @{ changed = $false; message = $undo.Reason }
        if ($undo.Warning) { $data['warning'] = $undo.Warning; Save-Operation $Operation 'git-pending'; return New-Result 2 $data }
        Clear-Operation $Operation
        return New-Result 0 $data
    }

    $rollback = if ($isPin) { { Invoke-PinRollback $Operation -Redeploy } } else { { Invoke-TagRollback $Operation } }
    if ($Operation['phase'] -in @('deploying', 'unverified')) {
        # The new image can be good. Test it before the rollback.
        $check = Test-ServiceAfterChange $Operation
        if ($check.Ok) {
            Complete-Operation $Operation 'updated'
            return New-Result 0 ($id + @{ changed = $true; message = "the update was good: $($check.Reason)" })
        }
        if ($check.Unreachable) { return New-Result 3 ($id + @{ error = $check.Reason }) }
        return Complete-FailedChange $Operation "after an interruption: $($check.Reason)" $rollback
    }
    # stopping, rolling-back or rollback-failed: do the rollback (again). It also starts the service.
    $failure = if ($Operation['failure']) { [string]$Operation['failure'] } else { 'not known (interrupted rollback)' }
    return Complete-FailedChange $Operation $failure $rollback
}

function Invoke-Recovery {
    # DataDecision: the answer of Faginux when the time for an automatic data restore is over.
    param([switch]$Execute, [ValidateSet('', 'Restore', 'Keep')][string]$DataDecision = '')
    $operations = @(Get-InterruptedOperation)
    if (-not $operations.Count) { return New-Result 0 @{ interrupted = @(); message = 'No interrupted action.' } }
    if (-not $Execute) {
        return New-Result 0 @{ dryRun = $true; interrupted = @($operations | ForEach-Object { @{ stack = $_['stack']; service = $_['service']; phase = $_['phase']; since = $_['updatedAt'] } }) }
    }
    $results = @(foreach ($operation in $operations) {
            if ($DataDecision) { $operation['dataDecision'] = $DataDecision }
            Repair-Operation $operation
        })
    $worst = ($results | ForEach-Object { $_['exitCode'] } | Measure-Object -Maximum).Maximum
    return New-Result ([int]$worst) @{ recovered = $results }
}

# ---------------------------------------------------------------- manual rollback, restart, status

function Invoke-ManualRollback {
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName, [switch]$Execute, [ValidateSet('', 'Restore', 'Keep')][string]$DataDecision = '')
    $id = @{ stack = $StackName; service = $ServiceName }
    if (@(Get-InterruptedOperation).Count) { return New-Result 1 ($id + @{ error = 'An earlier action stopped in the middle: run the action Recover first.' }) }
    $state = Read-JsonFile (Get-StatePath $StackName $ServiceName)
    if (-not $state -or $state['phase'] -ne 'updated') { return New-Result 1 ($id + @{ error = 'The last saved action is not a complete update: nothing to roll back.' }) }
    if (-not (Get-CatalogEntry $StackName $ServiceName)) { return New-Result 1 ($id + @{ error = 'The service is not in the approved list.' }) }
    # The first version of the engine saved no digest. Its image ID is the digest of the index.
    if (-not $state['newDigest']) { $state['newDigest'] = $state['newImageId'] }
    if (-not $state['oldRepoDigest']) { $state['oldRepoDigest'] = '{0}@{1}' -f (Get-RepositoryName $state['imageRef']), $state['oldImageId'] }
    $isPin = $state['kind'] -eq 'pin'
    if ($state['backup'] -and -not $DataDecision) { return New-Result 1 ($id + @{ error = "This service has data. Add -Data Restore (back to $($state['backup']), later changes are lost) or -Data Keep (only the image goes back)." }) }
    $state['dataDecision'] = $DataDecision
    if (-not $Execute) {
        $first = if ($isPin) { "git revert $($state['commit']), push, live clone" } else { "put $($state['oldRepoDigest']) back on $($state['imageRef'])" }
        return New-Result 0 ($id + @{ dryRun = $true; steps = @($first, "data: $(if ($DataDecision) { $DataDecision } else { 'none' })", 'Komodo DeployStack', "watch $($state['container']), then the probe", 'add the new image to the list of bad images') })
    }
    # Without this line, the next run would apply the same image again.
    Add-BadImage $state 'manual rollback'
    $rollback = if ($isPin) { { Invoke-PinRollback $state -Redeploy } } else { { Invoke-TagRollback $state } }
    $result = Complete-FailedChange $state 'manual rollback' $rollback
    if ($result['exitCode'] -eq 2 -and -not $result['warning']) { $result['exitCode'] = 0; $result['ok'] = $true }
    return $result
}

function Invoke-ServiceRestart {
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName, [switch]$Execute)
    $id = @{ stack = $StackName; service = $ServiceName }
    if (@(Get-InterruptedOperation).Count) { return New-Result 1 ($id + @{ error = 'An earlier action stopped in the middle: run the action Recover first.' }) }
    $state = Read-JsonFile (Get-StatePath $StackName $ServiceName)
    $recent = $state -and ([datetime]$state['updatedAt']) -gt (Get-Now).AddHours(-24) -and $state['phase'] -in @('updated', 'rolled-back')
    if (-not $recent) { return New-Result 1 ($id + @{ error = 'Restart is allowed only for a service that claude-ops updated or rolled back in the last 24 h.' }) }
    if ($state['restartUsed']) { return New-Result 1 ($id + @{ error = 'The one restart for this service is already used.' }) }
    $entry = Get-CatalogEntry $StackName $ServiceName
    if (-not $entry) { return New-Result 1 ($id + @{ error = 'The service is not in the approved list.' }) }
    if (-not $Execute) { return New-Result 0 ($id + @{ dryRun = $true; steps = @("Komodo RestartStack stack=$StackName services=[$ServiceName]", "watch $($state['container']), then the probe") }) }
    $state['restartUsed'] = $true
    Write-JsonFile -Path (Get-StatePath $StackName $ServiceName) -Value $state
    $current = Get-ContainerState -ServerName $state['server'] -Container $state['container']
    $restart = Invoke-StackAction -Type RestartStack -StackName $StackName -ServiceName $ServiceName
    if (-not $restart.Success) { return New-Result 1 ($id + @{ error = "RestartStack failed: $($restart.FailedStages -join ', ')" }) }
    $check = Watch-ServiceHealth -ServerName $state['server'] -Container $state['container'] -ExpectedImageId $current.ImageId -Entry $entry
    return New-Result $(if ($check.Ok) { 0 } else { 1 }) ($id + @{ check = $check.Reason })
}

function Get-ServiceStatus {
    # Read only. An error of one service goes into its row and does not hide the other rows.
    param([string]$StackName)
    $stacks = @(Invoke-Komodo -Kind read -Type ListStacks | Where-Object { -not $StackName -or $_.name -eq $StackName })
    $rows = foreach ($s in $stacks) {
        $records = @(); $problem = $null
        try { $records = @(Invoke-Komodo -Kind read -Type ListStackServices -Params @{ stack = $s.name }) } catch { $problem = $_.Exception.Message }
        foreach ($svc in @($s.info.services)) {
            $record = $records | Where-Object { $_.service -eq $svc.service } | Select-Object -First 1
            $entry = Get-CatalogEntry $s.name $svc.service
            $reasons = @()
            if ($problem) { $reasons = @("error: $problem") }
            elseif ($entry -and $entry['Mode'] -eq 'pin') { $reasons = @('pinned image: use BumpPin') }
            else { try { $reasons = @(Get-UpdateRefusal -StackName $s.name -ServiceName $svc.service -Record $record) } catch { $reasons = @("error: $($_.Exception.Message)") } }
            [ordered]@{
                stack             = $s.name
                service           = $svc.service
                server            = if ($record -and $record.container) { $record.container.server_name } else { $null }
                image             = $svc.image
                updateAvailable   = [bool]$svc.update_available
                containerStatus   = if ($record -and $record.container) { $record.container.status } else { $null }
                autoUpdateAllowed = ($reasons.Count -eq 0)
                refusedBecause    = $reasons
            }
        }
    }
    New-Result 0 @{
        services    = @($rows)
        interrupted = @(Get-InterruptedOperation | ForEach-Object { @{ stack = $_['stack']; service = $_['service']; phase = $_['phase'] } })
    }
}

function Enter-ClaudeOpsLock {
    # One change at a time. The file stays open until the caller disposes it. Windows closes it
    # after a crash. Returns nothing if another action has the lock.
    New-Item -ItemType Directory -Force -Path $script:Config.StateDirectory | Out-Null
    try { [System.IO.File]::Open((Join-Path $script:Config.StateDirectory 'claude-ops.lock'), 'OpenOrCreate', 'ReadWrite', 'None') } catch [System.IO.IOException] { }
}

# ---------------------------------------------------------------- facts for the daily job (read only)

function Get-VersionLabel {
    param([Parameter(Mandatory)][string]$ServerName, [Parameter(Mandatory)][string]$Container)
    Invoke-HostDocker -ServerName $ServerName -Arguments @('inspect', '--type', 'container', '--format', '{{index .Config.Labels "org.opencontainers.image.version"}}', $Container)
}

function Get-RegistryVersionLabel {
    # The version label of an image that is only in the registry.
    param([Parameter(Mandatory)][string]$Reference)
    $result = Invoke-Native -FilePath 'docker' -Arguments @('buildx', 'imagetools', 'inspect', $Reference, '--format', '{{json .Image}}')
    if ($result.ExitCode -ne 0) { throw "Cannot read the labels of $Reference from the registry: $($result.StdErr)" }
    $image = $result.StdOut | ConvertFrom-Json -AsHashtable
    if ($image.ContainsKey('linux/amd64')) { $image = $image['linux/amd64'] }
    $labels = if ($image['config']) { $image['config']['Labels'] } else { $null }
    if ($labels) { [string]$labels['org.opencontainers.image.version'] } else { '' }
}

function Get-UpdateCandidate {
    # What runs now, and what the registry has. NewTag: only for a pin. NewDigest is empty if
    # there is nothing newer.
    param([Parameter(Mandatory)][string]$StackName, [Parameter(Mandatory)][string]$ServiceName, [string]$NewTag)
    $entry = Get-CatalogEntry $StackName $ServiceName
    if ($entry['Mode'] -eq 'pin') {
        Sync-AutomationClone
        $pin = Get-ClonePin $entry
        $candidate = [pscustomobject]@{ Repository = $entry['ImageRepo']; CurrentDigest = $pin.Digest; CurrentVersion = $pin.Tag; NewDigest = ''; NewVersion = '' }
        if ($NewTag -and $NewTag -ne $pin.Tag) {
            $candidate.NewVersion = $NewTag
            $candidate.NewDigest = Get-RegistryDigest -Reference "$($entry['ImageRepo']):$NewTag"
        }
        return $candidate
    }
    $record = Get-ServiceRecord -StackName $StackName -ServiceName $ServiceName
    if (-not $record.container) { throw 'the service has no container' }
    $server = $record.container.server_name
    $state = Get-ContainerState -ServerName $server -Container $record.container.name
    $repository = Get-RepositoryName $state.ImageRef
    $current = Get-RepoDigest -ServerName $server -Image $state.ImageId -Repository $repository
    if (-not $current) { throw 'the running image has no registry digest' }
    $candidate = [pscustomobject]@{ Repository = $repository; CurrentDigest = ($current -split '@')[1]; CurrentVersion = (Get-VersionLabel -ServerName $server -Container $record.container.name); NewDigest = ''; NewVersion = '' }
    $latest = Get-RegistryDigest -Reference $state.ImageRef
    if ($latest -ne $candidate.CurrentDigest) {
        $candidate.NewDigest = $latest
        $candidate.NewVersion = Get-RegistryVersionLabel -Reference "$repository@$latest"
    }
    return $candidate
}

function Get-AutoUpdateCatalog {
    # Policy of each service for the daily job. No secret, no command.
    foreach ($key in $script:Catalog.Keys | Sort-Object) {
        $entry = $script:Catalog[$key]
        $stack, $service = $key -split '/', 2
        [pscustomobject]@{
            Key = $key; Stack = $stack; Service = $service; Mode = $entry['Mode']; ImageRepo = $entry['ImageRepo']
            Tier = $entry['Tier']; Releases = $entry['Releases']; AllowMinor = [bool]$entry['AllowMinor']; MaxVersionOf = $entry['MaxVersionOf']; HasData = [bool]$entry['Data']
        }
    }
}

function Get-StateDirectory { $script:Config.StateDirectory }

Export-ModuleMember -Function Get-AutoUpdateCatalog, Get-UpdateCandidate, Get-VersionLabel, Get-BadImageList, Get-StateDirectory, Read-JsonFile, Write-JsonFile, Invoke-HostProgram, Enter-ClaudeOpsLock, Get-InterruptedOperation, Get-ServiceStatus, Invoke-ServiceUpdate, Invoke-PinBump, Invoke-ManualRollback, Invoke-ServiceRestart, Invoke-Recovery
