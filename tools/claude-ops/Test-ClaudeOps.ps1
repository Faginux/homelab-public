#Requires -Version 7
<#
    Test-ClaudeOps.ps1: offline tests of ClaudeOps.psm1.

    The tests use a false Komodo, a false docker and a false clock. They send no request, use no
    container and write only in a temporary folder. Git is real, but the three repositories
    (origin, automation clone, live clone) are in that temporary folder. The commands for the-grid
    run in the local Git Bash, so the tests also check the quotes.
#>
[CmdletBinding()]
param(
    # The two parts are independent. Run them in two processes to save time.
    [ValidateSet('All', 'Tag', 'Pin')][string]$Part = 'All'
)

# Version 1: a result has no key "error" when there is no error, and the tests read it.
Set-StrictMode -Version 1.0
$ErrorActionPreference = 'Stop'

$module = Import-Module (Join-Path $PSScriptRoot 'ClaudeOps.psm1') -Force -PassThru
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) "claude-ops-test-$PID"
$script:FailCount = 0
$script:CaseCount = 0

$imageOld = 'sha256:' + ('a' * 64)
$imageNew = 'sha256:' + ('b' * 64)
$imageNext = 'sha256:' + ('c' * 64)

function Test-Case {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][bool]$Condition, [string]$Detail = '')
    $script:CaseCount++
    if (-not $Condition) { $script:FailCount++ }
    '{0}  {1}{2}' -f $(if ($Condition) { 'PASS' } else { 'FAIL' }), $Name, $(if (-not $Condition -and $Detail) { "  [$Detail]" })
}

# ---------------------------------------------------------------- the false world

& $module {
    $script:RealNative = ${function:Invoke-Native}

    function script:Get-Now { $script:World.Now }
    function script:Wait-Seconds { param([int]$Seconds) $script:World.Now = $script:World.Now.AddSeconds($Seconds); & $script:World.OnWait }

    function script:Invoke-FakeDataScript {
        # The data of the service is one number: the rows of its table.
        param([string[]]$Arguments)
        $w = $script:World
        $w.Data += $Arguments[1]
        if ($Arguments[1] -in $w.DataFails) { return New-NativeResult 1 '{"ok": false}' "service_data: $($Arguments[1]) failed" }
        switch ($Arguments[1]) {
            'backup' {
                if ($w.Container.Status -eq 'running') { throw 'The test found a backup of a service that runs.' }
                $w.BackupRows = $w.Rows
                return New-NativeResult 0 '{"ok": true, "backup": "/backups/20261225-100000"}'
            }
            'check' { if ($w.Rows -lt $w.BackupRows) { return New-NativeResult 1 '{"ok": false}' "service_data: rows are missing: $($w.BackupRows) -> $($w.Rows)" } }
            'restore' {
                if ($w.Container.Status -eq 'running') { throw 'The test found a restore of a service that runs.' }
                $w.Rows = $w.BackupRows
            }
        }
        New-NativeResult 0 '{"ok": true}'
    }

    function script:New-NativeResult { param([int]$Code, [string]$Out = '', [string]$Err = '') [pscustomobject]@{ ExitCode = $Code; StdOut = $Out; StdErr = $Err } }

    function script:Invoke-Native {
        param([string]$FilePath, [string[]]$Arguments)
        switch ($FilePath) {
            'docker' { return Invoke-FakeDocker $Arguments }
            'git' {
                if ($script:World.OriginDown -and @($Arguments | Where-Object { $_ -in @('fetch', 'push') }).Count) { return New-NativeResult 128 '' 'origin does not answer' }
                if ('push' -in $Arguments) { & $script:World.BeforePush }
                return & $script:RealNative -FilePath 'git' -Arguments $Arguments
            }
            'ssh' {
                if ($script:World.HostDown) { return New-NativeResult 255 '' 'connection timed out' }
                $remote = $Arguments[-1]
                if ($remote.StartsWith("'docker'")) {
                    $parts = @([regex]::Matches($remote, "'((?:[^']|'\\'')*)'(?=\s|$)") | ForEach-Object { $_.Groups[1].Value -replace "'\\''", "'" })
                    return Invoke-FakeDocker $parts[1..($parts.Count - 1)]
                }
                if ($remote.StartsWith("'python3'")) { return Invoke-FakeDataScript @([regex]::Matches($remote, "'([^']*)'(?=\s|$)") | ForEach-Object { $_.Groups[1].Value } | Select-Object -Skip 1) }
                if ($script:World.OriginDown -and $remote -match "'fetch'") { return New-NativeResult 128 '' 'origin does not answer' }
                return & $script:RealNative -FilePath (Join-Path $env:ProgramFiles 'Git\bin\bash.exe') -Arguments @('-c', $remote)
            }
        }
        if ($FilePath -like '*\python.exe') { return Invoke-FakeDataScript $Arguments }
        if ($FilePath -like '*\Git\bin\bash.exe') { return & $script:RealNative -FilePath $FilePath -Arguments $Arguments }
        throw "The test does not know the program $FilePath."
    }

    function script:Invoke-FakeDocker {
        param([string[]]$Arguments)
        $w = $script:World
        $key = $Arguments[0..([Math]::Min(1, $Arguments.Count - 1))] -join ' '
        switch -Wildcard ($key) {
            'inspect *' {
                $c = $w.Container
                if (-not $c) { return New-NativeResult 1 '' 'no such container' }
                $health = if ($c.Image -in $w.Unhealthy) { 'unhealthy' } else { $c.Health }
                return New-NativeResult 0 ("{0}|{1}|{2}|{3}|{4}|{5}" -f $c.Status, $health, $c.Restarts, $c.StartedAt, $c.Image, $c.Ref)
            }
            'image inspect' {
                $id = if ($w.Tags.ContainsKey($Arguments[-1])) { $w.Tags[$Arguments[-1]] } else { $Arguments[-1] -replace '^.*@', '' }
                if ($id -notin $w.Images) { return New-NativeResult 1 '' 'no such image' }
                if ($Arguments[3] -match 'RepoDigests') { return New-NativeResult 0 $(if ($w.NoRepoDigest) { '' } else { "$($w.Repo)@$id" }) }
                return New-NativeResult 0 $id
            }
            'pull *' {
                $id = $Arguments[-1] -replace '^.*@', ''
                $w.Images += $id; $w.DigestPulls += $id
                return New-NativeResult 0 $id
            }
            'tag *' {
                $id = $Arguments[1] -replace '^.*@', ''
                if ($id -notin $w.Images) { return New-NativeResult 1 '' 'no such image' }
                $w.Tags[$Arguments[2]] = $id
                return New-NativeResult 0
            }
            'logs *' { return New-NativeResult 0 $(if ($w.Container.Image -in $w.ProbeFails) { 'error' } else { 'Finished Run' }) }
            'compose *' {
                if ('--dry-run' -notin $Arguments) { return New-NativeResult 0 }
                if ($w.DryRunSilent) { return New-NativeResult 0 }
                $wanted = if ($w.Mode -eq 'tag') { $w.Tags[$w.Container.Ref] } else { [regex]::Match([System.IO.File]::ReadAllText($w.LiveCompose), 'sha256:[0-9a-f]{64}').Value }
                $target = if ($wanted -ne $w.Container.Image -or $w.Drift) { 'Recreate' } else { 'Running' }
                $other = if ($w.OtherRecreate -and $wanted -ne $w.Container.Image) { 'Recreate' } else { 'Running' }
                # docker compose writes these lines to stderr.
                return New-NativeResult 0 '' " Container $($w.Stack)-redis $other `n Container $($w.Stack) $target "
            }
            'buildx *' { return New-NativeResult 0 "Name: x`nDigest:    $($w.Registry)`n" }
        }
        throw "The test does not know docker $key."
    }

    function script:Invoke-KomodoRequest {
        param([string]$Kind, [string]$Type, [hashtable]$Params = @{})
        $w = $script:World
        if ($Kind -eq 'execute') { $w.Execute += $Type }
        if ($w.KomodoErrors -gt 0 -and $Kind -eq 'read') { $w.KomodoErrors--; throw 'Komodo does not answer' }
        switch ($Type) {
            'GetStack' { return [pscustomobject]@{ config = [pscustomobject]@{ auto_pull = $w.AutoPull; files_on_host = $true; run_directory = $w.RunDirectory } } }
            'ListStacks' { return [pscustomobject]@{ name = $w.Stack; info = [pscustomobject]@{ services = @([pscustomobject]@{ service = $w.Stack; image = $w.Container.Ref; update_available = $true }) } } }
            'ListStackServices' {
                return [pscustomobject]@{ service = $w.Stack; container = [pscustomobject]@{ name = $w.Stack; server_name = $w.Server; state = $w.Container.Status; status = 'Up' } }
            }
            'GetUpdate' { return $w.Update }
            'PullStack' {
                $ok = -not $w.PullFails
                if ($ok) {
                    $w.Images += $w.Registry
                    if ($w.Mode -eq 'tag') { $w.Tags[$w.Container.Ref] = $w.Registry }
                }
                $w.Update = [pscustomobject]@{ status = 'Complete'; success = $ok; logs = @([pscustomobject]@{ stage = 'Pull'; success = $ok }) }
                return [pscustomobject]@{ id = '1' }
            }
            'StopStack' {
                if (-not $w.StopFails) { $w.Container.Status = 'exited' }
                $w.Update = [pscustomobject]@{ status = 'Complete'; success = -not $w.StopFails; logs = @([pscustomobject]@{ stage = 'Stop'; success = -not $w.StopFails }) }
                return [pscustomobject]@{ id = '3' }
            }
            { $_ -in 'DeployStack', 'RestartStack' } {
                $w.Deploys++
                $ok = $w.Deploys -notin $w.DeployFails
                if ($ok) {
                    if ($w.Mode -eq 'tag') { $image = $w.Tags[$w.Container.Ref] }
                    else {
                        $image = [regex]::Match([System.IO.File]::ReadAllText($w.LiveCompose), 'sha256:[0-9a-f]{64}').Value
                        $w.Container.Ref = [regex]::Match([System.IO.File]::ReadAllText($w.LiveCompose), 'image:\s*(\S+)').Groups[1].Value
                    }
                    $w.Container.Image = $image; $w.Container.Status = 'running'; $w.Container.StartedAt = $w.Now.ToString('o')
                    if ($image -eq $w.Registry -and $null -ne $w.NewImageRows) { $w.Rows = $w.NewImageRows }
                }
                if ($w.Deploys -in $w.DeployThrows) { throw 'Komodo stopped in the middle' }
                $w.Update = [pscustomobject]@{ status = 'Complete'; success = $ok; logs = @([pscustomobject]@{ stage = 'Deploy'; success = $ok }) }
                return [pscustomobject]@{ id = '2' }
            }
        }
        throw "The test does not know the request $Type."
    }

    function script:Invoke-HttpProbe {
        param([string]$Url)
        $w = $script:World
        if ($w.Container.Image -in $w.ProbeFails) { return [pscustomobject]@{ StatusCode = 502; Content = '' } }
        [pscustomobject]@{ StatusCode = 200; Content = $(if ($Url -match ':11011/') { 'healthy' } else { '{"status": "ok"} {"type":"entryPage"} {"version": "1"}' }) }
    }
}

function Get-OperationPhase {
    # Phase of the open operation, or an empty string.
    $open = @(& $module { Get-InterruptedOperation })
    if ($open.Count) { $open[0]['phase'] } else { '' }
}

function Set-OpenOperation {
    # Writes the file that a crash leaves behind.
    param([Parameter(Mandatory)][hashtable]$Operation, [Parameter(Mandatory)][string]$Phase)
    & $module { param($o, $p) Save-Operation $o $p } $Operation $Phase
}

function New-World {
    param([string]$Stack = 'flaresolverr', [string]$Repo = 'ghcr.io/flaresolverr/flaresolverr', [string]$Server = 'the-grid', [string]$Mode = 'tag')
    $state = Join-Path $testRoot ([guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Path $state | Out-Null
    $world = @{
        Now = [datetime]'2026-12-25T10:00:00'; Stack = $Stack; Repo = $Repo; Server = $Server; Mode = $Mode
        Container = @{ Status = 'running'; Health = 'healthy'; Restarts = 0; StartedAt = 'start-0'; Image = $imageOld; Ref = "${Repo}:latest" }
        Images = @($imageOld); Tags = @{ "${Repo}:latest" = $imageOld }; Registry = $imageNew
        AutoPull = $false; RunDirectory = ''; LiveCompose = ''
        Execute = @(); Update = $null; Deploys = 0; DigestPulls = @()
        # Data: what the engine asked service_data.py. NewImageRows: the rows after the new image starts.
        Data = @(); Rows = 10; BackupRows = $null; NewImageRows = $null; DataFails = @(); StopFails = $false
        # Faults
        Drift = $false; OtherRecreate = $false; DryRunSilent = $false
        PullFails = $false; DeployFails = @(); DeployThrows = @(); ProbeFails = @(); Unhealthy = @(); KomodoErrors = 0
        HostDown = $false; OriginDown = $false; NoRepoDigest = $false; OnWait = {}; BeforePush = {}
    }
    # The same table for the module and for the fault blocks of this file.
    $script:World = $world
    & $module { param($w, $s) $script:World = $w; $script:Config.StateDirectory = $s; $w.RunDirectory = "$($script:Config.Servers[$w.Server]['KomodoRoot'])/stacks/x" } $world $state
    return $world
}

function Get-TagOperation {
    @{
        kind = 'tag'; stack = 'flaresolverr'; service = 'flaresolverr'; server = 'the-grid'; container = 'flaresolverr'
        imageRef = 'ghcr.io/flaresolverr/flaresolverr:latest'; oldImageId = $imageOld; oldRepoDigest = "ghcr.io/flaresolverr/flaresolverr@$imageOld"
        newImageId = $imageNew; newDigest = $imageNew; restartUsed = $false
    }
}

$flare = @{ StackName = 'flaresolverr'; ServiceName = 'flaresolverr' }

function Test-TagPart {
    # ------------------------------------------------------------ update of a tag

    $w = New-World
    $r = Invoke-ServiceUpdate @flare
    Test-Case 'dry run: no execute request, no file' ($r.exitCode -eq 0 -and $r.dryRun -and -not $w.Execute.Count -and -not (Get-OperationPhase))

    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'good update: exit 0, new image runs, no open operation' ($r.exitCode -eq 0 -and $r.changed -and $w.Container.Image -eq $imageNew -and -not (Get-OperationPhase))
    $r = Invoke-ServiceUpdate @flare -Execute
    $saved = & $module { Read-JsonFile (Get-StatePath 'flaresolverr' 'flaresolverr') }
    Test-Case 'fault 3: a run with no change keeps the state of the last update' ($r.exitCode -eq 0 -and -not $r.changed -and $saved.phase -eq 'updated' -and $saved.oldImageId -eq $imageOld)
    $r = Invoke-ManualRollback @flare -Execute
    Test-Case 'manual rollback after a run with no change: exit 0, old image runs' ($r.exitCode -eq 0 -and $w.Container.Image -eq $imageOld)
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'after a manual rollback the same image is refused' ($r.exitCode -eq 1 -and $w.Container.Image -eq $imageOld -and $w.Tags['ghcr.io/flaresolverr/flaresolverr:latest'] -eq $imageOld)

    $w = New-World; $w.ProbeFails = @($imageNew)
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'fault 7: container healthy but probe fails: rollback, exit 2' ($r.exitCode -eq 2 -and $w.Container.Image -eq $imageOld -and $w.Tags['ghcr.io/flaresolverr/flaresolverr:latest'] -eq $imageOld)
    $deploys = $w.Deploys
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'the image that failed is refused, no deploy' ($r.exitCode -eq 1 -and $w.Deploys -eq $deploys -and $w.Tags['ghcr.io/flaresolverr/flaresolverr:latest'] -eq $imageOld)
    $w.Registry = $imageNext
    $r = Invoke-ServiceUpdate @flare -Execute
    $w.Registry = $imageNew
    $r2 = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'fault 5: a bad image stays refused after a later good update' ($r.exitCode -eq 0 -and $r2.exitCode -eq 1 -and $w.Container.Image -eq $imageNext)

    $w = New-World; $w.DeployThrows = @(1)
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'fault 1: an error of Komodo in the deploy: rollback, exit 2' ($r.exitCode -eq 2 -and $w.Container.Image -eq $imageOld)

    $w = New-World; $w.DeployFails = @(1)
    $r = Invoke-ServiceUpdate @flare -Execute
    $r2 = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'the deploy fails and the new image never ran: rollback, the image is not blamed' ($r.exitCode -eq 2 -and -not $r.imageRefusedFromNow -and $r2.exitCode -eq 0 -and $w.Container.Image -eq $imageNew)

    $w = New-World; $w.OnWait = { if ($script:World.Deploys) { $script:World.ProbeFails = $script:World.Images } }
    $r = Invoke-ServiceUpdate @flare -Execute
    $open = Get-OperationPhase; $bad = @(& $module { Get-BadImageList }).Count
    $w.OnWait = {}; $w.ProbeFails = @()
    Test-Case 'the probe path breaks for both images: exit 3, the image is not blamed' ($r.exitCode -eq 3 -and $open -eq 'rollback-failed' -and $bad -eq 0)

    $w = New-World; $w.ProbeFails = @($imageOld)
    $r1 = Invoke-ServiceUpdate @flare -Execute; $w.ProbeFails = @(); $w.Unhealthy = @($imageOld)
    $r2 = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'the service is bad before the change: refused, no pull' ($r1.exitCode -eq 1 -and $r2.exitCode -eq 1 -and -not $w.Execute.Count)

    $w = New-World; $w.Unhealthy = @($imageNew)
    $w.OnWait = { if ($script:World.Container.Image -eq $script:World.Registry) { $script:World.Images = @($script:World.Images | Where-Object { $_ -ne ('sha256:' + ('a' * 64)) }) } }
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'fault 4: the prune deleted the old image: pull by digest, rollback OK' ($r.exitCode -eq 2 -and $w.Container.Image -eq $imageOld -and $w.DigestPulls -contains $imageOld)

    $w = New-World
    $w.OnWait = { $s = ($script:World.Now - [datetime]'2026-12-25T10:00:00').TotalSeconds; $script:World.HostDown = ($s -gt 170 -and $s -lt 200) }
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'fault 6: the host is away for 30 s at the end of the watch: no rollback' ($r.exitCode -eq 0 -and $w.Container.Image -eq $imageNew)

    $w = New-World
    $w.OnWait = { if ($script:World.Deploys) { $script:World.HostDown = $true } }
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'the host is away for the full watch: exit 3, no rollback, open operation' ($r.exitCode -eq 3 -and $w.Deploys -eq 1 -and (Get-OperationPhase) -eq 'unverified')
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'fault 2: an open operation stops each other change' ($r.exitCode -eq 1 -and "$($r.refusedBecause)" -match 'Recover')
    $w.OnWait = {}; $w.HostDown = $false
    $r = Invoke-Recovery -Execute
    Test-Case 'Recover when the host answers: the update was good' ($r.exitCode -eq 0 -and $w.Container.Image -eq $imageNew -and -not (Get-OperationPhase))

    $w = New-World
    $w.OnWait = { if ($script:World.Now -gt [datetime]'2026-12-25T10:01:00') { $script:World.Container.Restarts = 3 } }
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'the container restarts during the watch: exit 2' ($r.exitCode -eq 2)

    $w = New-World; $w.ProbeFails = @($imageNew); $w.DeployFails = @(2)
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'the rollback fails: exit 3, the operation stays open' ($r.exitCode -eq 3 -and (Get-OperationPhase) -eq 'rollback-failed')
    $r = Invoke-Recovery -Execute
    Test-Case 'Recover repeats the rollback: exit 2, old image runs' ($r.exitCode -eq 2 -and $w.Container.Image -eq $imageOld -and -not (Get-OperationPhase))

    $w = New-World; $w.PullFails = $true
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'the pull fails: exit 1, no deploy' ($r.exitCode -eq 1 -and $w.Deploys -eq 0 -and -not (Get-OperationPhase))

    $w = New-World
    $w.OnWait = { }
    $r = & { $w.KomodoErrors = 2; Invoke-ServiceUpdate @flare -Execute }
    Test-Case 'two errors of a Komodo read: the update goes on' ($r.exitCode -eq 0)

    # ------------------------------------------------------------ crash in each phase

    $w = New-World; $w.Images += $imageNew; $w.Tags['ghcr.io/flaresolverr/flaresolverr:latest'] = $imageNew
    Set-OpenOperation (Get-TagOperation) 'pulling'
    $r = Invoke-Recovery
    Test-Case 'Recover, dry run: shows the operation, changes nothing' ($r.exitCode -eq 0 -and $r.interrupted.Count -eq 1 -and (Get-OperationPhase) -eq 'pulling')
    $r = Invoke-Recovery -Execute
    Test-Case 'crash in the pull: the tag goes back, no deploy' ($r.exitCode -eq 0 -and $w.Deploys -eq 0 -and $w.Tags['ghcr.io/flaresolverr/flaresolverr:latest'] -eq $imageOld -and -not (Get-OperationPhase))

    foreach ($phase in 'deploying', 'rolling-back') {
        $w = New-World; $w.Images += $imageNew; $w.Tags['ghcr.io/flaresolverr/flaresolverr:latest'] = $imageNew; $w.Container.Image = $imageNew; $w.ProbeFails = @($imageNew)
        Set-OpenOperation (Get-TagOperation) $phase
        $r = Invoke-Recovery -Execute
        $r2 = Invoke-ServiceUpdate @flare -Execute
        Test-Case "fault 2: crash in the phase $phase with a bad image: rollback, then the image is refused" ($r.exitCode -eq 2 -and $r2.exitCode -eq 1 -and $w.Container.Image -eq $imageOld -and -not (Get-OperationPhase))
    }
    $w = New-World; $w.Images += $imageNew; $w.Tags['ghcr.io/flaresolverr/flaresolverr:latest'] = $imageNew
    Set-OpenOperation (Get-TagOperation) 'deploying'
    $r = Invoke-Recovery -Execute
    Test-Case 'crash before Komodo changed the container: ends on the old image' ($r.exitCode -eq 2 -and $w.Container.Image -eq $imageOld)

    # ------------------------------------------------------------ refusals and old state files

    $w = New-World
    $r = @(
        (Invoke-ServiceUpdate -StackName tdarr -ServiceName tdarr -Execute), (Invoke-ServiceUpdate -StackName immich -ServiceName immich-server -Execute)
        (Invoke-ServiceUpdate -StackName yamtrack -ServiceName yamtrack-redis -Execute), (Invoke-ServiceUpdate -StackName uptime-kuma -ServiceName uptime-kuma -Execute)
    )
    Test-Case 'blocked stack, unknown stack, database service, pinned service: refused' (-not @($r | Where-Object { $_.exitCode -ne 1 }).Count -and -not $w.Execute.Count)
    $w.AutoPull = $true; $r1 = Invoke-ServiceUpdate @flare -Execute; $w.AutoPull = $false
    $w.Container.Ref = 'ghcr.io/x/redis:latest'; $r2 = Invoke-ServiceUpdate @flare -Execute
    $w.Container.Ref = "ghcr.io/flaresolverr/flaresolverr:v3@$imageOld"; $r3 = Invoke-ServiceUpdate @flare -Execute
    $w.Container.Ref = 'ghcr.io/flaresolverr/flaresolverr:latest'; $w.NoRepoDigest = $true; $r4 = Invoke-ServiceUpdate @flare -Execute; $w.NoRepoDigest = $false
    $w.Container.Status = 'exited'; $r5 = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'auto_pull, database image, pinned image, no digest, stopped container: refused' (-not @($r1, $r2, $r3, $r4, $r5 | Where-Object { $_.exitCode -ne 1 }).Count -and -not $w.Execute.Count)

    $w = New-World
    $probe = & $module { $p = $script:Catalog['flaresolverr/flaresolverr']['Probe']; $script:Catalog['flaresolverr/flaresolverr']['Probe'] = $null; $p }
    $r = Invoke-ServiceUpdate @flare -Execute
    & $module { param($p) $script:Catalog['flaresolverr/flaresolverr']['Probe'] = $p } $probe
    Test-Case 'a service with no probe: refused' ($r.exitCode -eq 1 -and -not $w.Execute.Count)

    $threw = 0
    foreach ($bad in @{ Kind = 'execute'; Type = 'DestroyStack'; Params = @{ stack = 'a'; services = @('a') } }, @{ Kind = 'execute'; Type = 'DeployStack'; Params = @{ stack = 'a'; services = @('a', 'b') } }, @{ Kind = 'execute'; Type = 'DeployStack'; Params = @{ stack = 'a' } }) {
        try { & $module { param($b) Invoke-Komodo @b } $bad | Out-Null } catch { $threw++ }
    }
    Test-Case 'Destroy, two services, no service: the engine throws' ($threw -eq 3 -and -not $w.Execute.Count)

    $w = New-World; $w.Images += $imageNew
    $old = Get-TagOperation; $old.Remove('oldRepoDigest'); $old.Remove('newDigest'); $old.Remove('kind'); $old['knownBadImageId'] = $imageNew; $old['phase'] = 'rolled-back'
    & $module { param($o) Write-JsonFile -Path (Get-StatePath 'flaresolverr' 'flaresolverr') -Value $o } $old
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'a state file of the first version: its bad image is refused' ($r.exitCode -eq 1 -and $w.Deploys -eq 0)
    $old['knownBadImageId'] = $null; $old['phase'] = 'updated'; $old['updatedAt'] = $w.Now.ToString('o'); $w.Images = @($imageNew); $w.Container.Image = $imageNew
    & $module { param($o) Write-JsonFile -Path (Get-StatePath 'flaresolverr' 'flaresolverr') -Value $o } $old
    $r = Invoke-ManualRollback @flare -Execute
    Test-Case 'a state file of the first version: the manual rollback pulls by digest' ($r.exitCode -eq 0 -and $w.Container.Image -eq $imageOld)

    $r1 = Invoke-ServiceRestart @flare -Execute; $r2 = Invoke-ServiceRestart @flare -Execute
    Test-Case 'restart: one time only' ($r1.exitCode -eq 0 -and $r2.exitCode -eq 1 -and @($w.Execute | Where-Object { $_ -eq 'RestartStack' }).Count -eq 1)

    $w = New-World -Stack 'qbit_manage' -Repo 'ghcr.io/stuffanthings/qbit_manage' -Server 'the-grid'; $w.ProbeFails = @($imageNew)
    $r = Invoke-ServiceUpdate -StackName qbit_manage -ServiceName qbit_manage -Execute
    Test-Case 'log probe: no "Finished Run" line: rollback' ($r.exitCode -eq 2 -and $r.updateFailure -match 'log')

    $w = New-World
    $r = Get-ServiceStatus
    Test-Case 'Status: one row, update allowed' ($r.exitCode -eq 0 -and $r.services.Count -eq 1 -and $r.services[0].autoUpdateAllowed)
    $w.HostDown = $true
    $r = Get-ServiceStatus
    Test-Case 'Status with the host away: exit 0, the error is in the row' ($r.exitCode -eq 0 -and "$($r.services[0].refusedBecause)" -match 'error')

    # ------------------------------------------------------------ checks around the pull

    $w = New-World
    $r1 = Invoke-ServiceUpdate @flare -ExpectedDigest $imageNext -Execute
    $deploys = $w.Deploys; $tag = $w.Tags['ghcr.io/flaresolverr/flaresolverr:latest']
    $r2 = Invoke-ServiceUpdate @flare -ExpectedDigest $imageNew -Execute
    Test-Case 'the pull gives another digest than the checked one: no deploy, the tag goes back' ($r1.exitCode -eq 1 -and $deploys -eq 0 -and $tag -eq $imageOld -and $r2.exitCode -eq 0)

    $w = New-World; $w.Drift = $true
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'a compose change waits: refused before the pull' ($r.exitCode -eq 1 -and "$($r.refusedBecause)" -match 'compose change' -and -not $w.Execute.Count)

    $w = New-World; $w.OtherRecreate = $true
    $r = Invoke-ServiceUpdate @flare -Execute
    Test-Case 'the deploy would touch another container: no deploy, the tag goes back' ($r.exitCode -eq 1 -and $w.Deploys -eq 0 -and $w.Tags['ghcr.io/flaresolverr/flaresolverr:latest'] -eq $imageOld -and -not (Get-OperationPhase))

    $w = New-World; $w.DryRunSilent = $true
    $threw = $false
    try { Invoke-ServiceUpdate @flare -Execute | Out-Null } catch { $threw = $true }
    Test-Case 'the dry run of compose gives no container line: the engine stops' ($threw -and -not $w.Execute.Count)

    # ------------------------------------------------------------ data of a service

    $seerr = @{ StackName = 'seerr'; ServiceName = 'seerr' }
    $newDataWorld = { New-World -Stack 'seerr' -Repo 'ghcr.io/seerr-team/seerr' }

    $w = & $newDataWorld
    $r = Invoke-ServiceUpdate @seerr -Execute
    Test-Case 'data: stop, backup, deploy, row count: exit 0' ($r.exitCode -eq 0 -and ($w.Execute -join ' ') -eq 'PullStack StopStack DeployStack' -and ($w.Data -join ' ') -eq 'backup check' -and $r.backup) "$($r.updateFailure) $($w.Execute) $($w.Data)"
    $w.Rows = 15
    $r1 = Invoke-ManualRollback @seerr -Execute
    $rowsAfterRefusal = $w.Rows
    $r2 = Invoke-ManualRollback @seerr -DataDecision Keep -Execute
    Test-Case 'data, manual rollback: refused with no decision, Keep changes only the image' ($r1.exitCode -eq 1 -and $rowsAfterRefusal -eq 15 -and $r2.exitCode -eq 0 -and $w.Rows -eq 15 -and $w.Container.Image -eq $imageOld)

    $w = & $newDataWorld
    Invoke-ServiceUpdate @seerr -Execute | Out-Null; $w.Rows = 15; $w.Now = $w.Now.AddDays(2)
    $r = Invoke-ManualRollback @seerr -DataDecision Restore -Execute
    Test-Case 'data, manual rollback with Restore after two days: the old rows are back' ($r.exitCode -eq 0 -and $r.dataRestored -and $w.Rows -eq 10 -and $w.Container.Image -eq $imageOld)

    $w = & $newDataWorld
    Invoke-ServiceUpdate @seerr -Execute | Out-Null
    $w.Registry = $w.Container.Image; $w.Execute = @()
    $r = Invoke-ServiceUpdate @seerr -Execute
    Test-Case 'data: no newer image, so no stop and no backup' ($r.exitCode -eq 0 -and -not $r.changed -and ($w.Execute -join ' ') -eq 'PullStack')

    $w = & $newDataWorld; $w.NewImageRows = 0
    $r = Invoke-ServiceUpdate @seerr -Execute
    Test-Case 'data: healthy container with an empty database: rollback and restore' ($r.exitCode -eq 2 -and $r.dataRestored -and $w.Rows -eq 10 -and $w.Container.Image -eq $imageOld -and $r.imageRefusedFromNow) "$($r.updateFailure) $($r.rollbackCheck)"

    $w = & $newDataWorld; $w.NewImageRows = 12; $w.ProbeFails = @($imageNew)
    $r = Invoke-ServiceUpdate @seerr -Execute
    Test-Case 'data: the probe fails after a migration: the data goes back too' ($r.exitCode -eq 2 -and $w.Rows -eq 10 -and $w.Container.Image -eq $imageOld)

    $w = & $newDataWorld; $w.DataFails = @('backup')
    $r = Invoke-ServiceUpdate @seerr -Execute
    Test-Case 'data: the backup fails: the old image starts again, no restore, no blame' ($r.exitCode -eq 2 -and -not $r.dataRestored -and -not $r.imageRefusedFromNow -and $w.Container.Image -eq $imageOld -and $w.Container.Status -eq 'running' -and $w.Deploys -eq 1)

    $w = & $newDataWorld; $w.StopFails = $true
    $r = Invoke-ServiceUpdate @seerr -Execute
    Test-Case 'data: the stop fails: no backup, the old image stays' ($r.exitCode -eq 2 -and -not $w.Data.Count -and $w.Container.Image -eq $imageOld)

    $w = & $newDataWorld; $w.NewImageRows = 0; $w.DataFails = @('restore')
    $r = Invoke-ServiceUpdate @seerr -Execute
    $deploys = $w.Deploys; $w.DataFails = @()
    $r2 = Invoke-Recovery -Execute
    Test-Case 'data: the restore fails: exit 3, the old image never starts on the new data, Recover repairs' ($r.exitCode -eq 3 -and $deploys -eq 1 -and $r2.exitCode -eq 2 -and $w.Rows -eq 10 -and $w.Container.Image -eq $imageOld) "exit $($r.exitCode) deploys $deploys then $($r2.exitCode)"

    $w = & $newDataWorld; $w.OnWait = { if ($script:World.Deploys) { $script:World.HostDown = $true } }
    Invoke-ServiceUpdate @seerr -Execute | Out-Null
    $w.OnWait = {}; $w.HostDown = $false; $w.Now = $w.Now.AddHours(5); $w.Rows = 15; $w.ProbeFails = @($imageNew)
    $r1 = Invoke-Recovery -Execute; $rowsAfterRefusal = $w.Rows; $deploys = $w.Deploys
    $r2 = Invoke-Recovery -Execute -DataDecision Restore
    Test-Case 'data: five hours later the engine does not restore alone, Faginux decides' ($r1.exitCode -eq 3 -and $rowsAfterRefusal -eq 15 -and $deploys -eq 1 -and $r2.exitCode -eq 2 -and $w.Rows -eq 10) "exit $($r1.exitCode) then $($r2.exitCode)"

    $w = & $newDataWorld; $w.Images += $imageNew; $w.Tags['ghcr.io/seerr-team/seerr:latest'] = $imageNew; $w.Container.Status = 'exited'
    $operation = Get-TagOperation
    $operation.stack = 'seerr'; $operation.service = 'seerr'; $operation.container = 'seerr'; $operation.imageRef = 'ghcr.io/seerr-team/seerr:latest'; $operation.oldRepoDigest = "ghcr.io/seerr-team/seerr@$imageOld"
    Set-OpenOperation $operation 'stopping'
    $r = Invoke-Recovery -Execute
    Test-Case 'data: crash after the stop: the old image starts again' ($r.exitCode -eq 2 -and $w.Container.Status -eq 'running' -and $w.Container.Image -eq $imageOld -and -not $w.Data.Count -and -not (Get-OperationPhase))

    $w = New-World -Stack 'cleanuparr' -Repo 'ghcr.io/cleanuparr/cleanuparr' -Server 'arcade'; $w.NewImageRows = 0
    $r = Invoke-ServiceUpdate -StackName cleanuparr -ServiceName cleanuparr -Execute
    Test-Case 'data on ARCADE: local Python, rollback and restore' ($r.exitCode -eq 2 -and $r.dataRestored -and $w.Rows -eq 10) "$($r.updateFailure)"

    $w = & $newDataWorld
    $rule = & $module { $d = $script:Catalog['seerr/seerr']['Data']; $script:Catalog['seerr/seerr'].Remove('Data'); $d }
    $r = Invoke-ServiceUpdate @seerr -Execute
    & $module { param($d) $script:Catalog['seerr/seerr']['Data'] = $d } $rule
    Test-Case 'data: a service with no backup rule: refused' ($r.exitCode -eq 1 -and "$($r.refusedBecause)" -match 'backup rule' -and -not $w.Execute.Count)

    # ------------------------------------------------------------ command line

    # The command line runs in its own process, with a false LOCALAPPDATA. A busy lock stops it
    # before the first request.
    $cli = Join-Path $PSScriptRoot 'Invoke-ClaudeOps.ps1'
    $savedAppData = $env:LOCALAPPDATA; $env:LOCALAPPDATA = $testRoot
    try {
        $state = Join-Path $testRoot 'claude-ops\state'
        New-Item -ItemType Directory -Force -Path $state | Out-Null
        '{"stack":"a","service":"b","phase":"deploying"}' | Set-Content (Join-Path $state 'a__b.inflight.json')
        $busy = [System.IO.File]::Open((Join-Path $state 'claude-ops.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
        $json = pwsh -NoProfile -File $cli -Action Update -Stack flaresolverr -Service flaresolverr -Execute; $code = $LASTEXITCODE
        $busy.Dispose()
        Test-Case 'command line: busy lock gives exit 1, also with an open operation of the other action' ($code -eq 1 -and ($json | ConvertFrom-Json).error -match 'Another') "exit $code"
        $json = pwsh -NoProfile -File $cli -Action Recover; $code = $LASTEXITCODE
        Test-Case 'command line: Recover, dry run, lists the open operation' ($code -eq 0 -and ($json | ConvertFrom-Json).interrupted[0].phase -eq 'deploying') "exit $code"
        $json = pwsh -NoProfile -File $cli -Action BumpPin -Stack uptime-kuma -Service uptime-kuma; $code = $LASTEXITCODE
        Test-Case 'command line: BumpPin without -ToTag gives exit 1' ($code -eq 1) "exit $code"
    }
    finally { $env:LOCALAPPDATA = $savedAppData }

}

function Test-PinPart {
    # ------------------------------------------------------------ pin bump, with real Git

    $composePath = 'nodes/the-grid/uptime-kuma/docker-compose.yml'
    $kuma = @{ StackName = 'uptime-kuma'; ServiceName = 'uptime-kuma'; NewTag = '2.5.14-rootless' }
    $git = { $out = & git @args 2>&1; if ($LASTEXITCODE) { throw "git $args failed: $out" }; $out }

    function New-PinWorld {
        param([string]$Server = 'the-grid')
        $w = New-World -Stack 'uptime-kuma' -Repo 'louislam/uptime-kuma' -Server $Server -Mode 'pin'
        $base = (Join-Path $testRoot ([guid]::NewGuid().ToString('n'))).Replace('\', '/')
        $seed = "$base/seed"; $origin = "$base/origin.git"; $automation = "$base/automation"; $live = "$base/live"; $hooks = "$base/no-hooks"
        New-Item -ItemType Directory -Path "$seed/$(Split-Path $composePath)", $hooks | Out-Null
        [System.IO.File]::WriteAllText("$seed/$composePath", "# caf`u{e9}`nservices:`n  uptime-kuma:`n    image: louislam/uptime-kuma:2.5.13-rootless@$imageOld`n    restart: unless-stopped`n")
        [System.IO.File]::WriteAllText("$seed/other.txt", "one`n")
        & $git init -q -b main $seed
        foreach ($pair in 'user.name=test', 'user.email=test@example.invalid', 'core.autocrlf=false', "core.hooksPath=$hooks") { $k, $v = $pair -split '=', 2; & $git -C $seed config $k $v }
        & $git -C $seed add -A; & $git -C $seed commit -qm seed
        & $git clone -q --bare $seed $origin
        foreach ($clone in $automation, $live) {
            & $git clone -q -c core.autocrlf=false $origin $clone
            foreach ($pair in 'user.name=test', 'user.email=test@example.invalid', "core.hooksPath=$hooks") { $k, $v = $pair -split '=', 2; & $git -C $clone config $k $v }
        }
        $w.LiveCompose = "$live/$composePath"; $w.RunDirectory = "/komodo/$(Split-Path $composePath)".Replace('\', '/')
        $w.Container.Ref = "louislam/uptime-kuma:2.5.13-rootless@$imageOld"
        $w.Origin = $origin; $w.Automation = $automation; $w.Live = $live; $w.Seed = $seed
        & $module {
            param($a, $l, $s)
            $script:Config.AutomationClone = $a
            foreach ($name in 'the-grid', 'arcade') { $script:Config.Servers[$name]['LiveClone'] = $l; $script:Config.Servers[$name]['KomodoRoot'] = '/komodo' }
            $entry = $script:Catalog['uptime-kuma/uptime-kuma']; $entry['Server'] = $s
        } $automation $live $Server
        return $w
    }
    function Get-OriginPin { param($World) (& $git -C $World.Origin show "main:$composePath" | Select-String 'image:').Line.Trim() -replace '^image: louislam/uptime-kuma:', '' -replace '@sha256:(.).*$', '@$1' }
    function Get-LivePin { param($World) (Get-Content $World.LiveCompose | Select-String 'image:').Line.Trim() -replace '^image: louislam/uptime-kuma:', '' -replace '@sha256:(.).*$', '@$1' }
    function Test-CloneInSync { param($World) (-not (& $git -C $World.Automation status --porcelain)) -and (& $git -C $World.Automation rev-list --count origin/main..HEAD) -eq '0' }
    $oldPin = '2.5.13-rootless@a'; $newPin = '2.5.14-rootless@b'

    $w = New-PinWorld
    $r = Invoke-PinBump @kuma
    Test-Case 'pin, dry run: no commit, no execute request' ($r.exitCode -eq 0 -and $r.dryRun -and (Get-OriginPin $w) -eq $oldPin -and -not $w.Execute.Count) "$($r.refusedBecause)"
    [System.IO.File]::WriteAllText("$($w.Live)/other.txt", "local work of a person`n")
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'fault 8: good bump, also with a local change in another folder of the live clone' ($r.exitCode -eq 0 -and $w.Container.Image -eq $imageNew -and (Get-OriginPin $w) -eq $newPin -and (Get-LivePin $w) -eq $newPin -and (Test-CloneInSync $w)) "$($r.error) $($r.refusedBecause)"
    Test-Case 'the bump changes one line and keeps the other bytes' ((& $git -C $w.Automation show --numstat --format= HEAD) -match '^1\s+1\s' -and [System.IO.File]::ReadAllText("$($w.Automation)/$composePath").StartsWith("# caf`u{e9}`n"))
    $r = Invoke-ManualRollback -StackName uptime-kuma -ServiceName uptime-kuma -DataDecision Keep -Execute
    $r2 = Invoke-PinBump @kuma -Execute
    Test-Case 'fault 5: manual rollback of a bump, then the same version is refused' ($r.exitCode -eq 0 -and $w.Container.Image -eq $imageOld -and (Get-OriginPin $w) -eq $oldPin -and $r2.exitCode -eq 1) "$($r.rollbackCheck) $($r.warning)"

    $w = New-PinWorld; $w.ProbeFails = @($imageNew)
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'pin, probe fails: revert on origin, live clone and container on the old pin' ($r.exitCode -eq 2 -and $w.Container.Image -eq $imageOld -and (Get-OriginPin $w) -eq $oldPin -and (Get-LivePin $w) -eq $oldPin -and (Test-CloneInSync $w)) "$($r.rollbackCheck)"

    $w = New-PinWorld
    $w.BeforePush = {
        $script:World.BeforePush = {}
        [System.IO.File]::WriteAllText("$($script:World.Seed)/other.txt", "two`n")
        & git -C $script:World.Seed commit -qam 'work of another agent' 2>&1 | Out-Null
        & git -C $script:World.Seed push -q $script:World.Origin main 2>&1 | Out-Null
    }
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'another agent pushes first: rebase, then OK' ($r.exitCode -eq 0 -and (Get-OriginPin $w) -eq $newPin -and (& $git -C $w.Origin show main:other.txt) -eq 'two' -and $r.commit -eq (& $git -C $w.Origin rev-parse main)) "$($r.error)"

    $w = New-PinWorld
    $w.BeforePush = {
        $script:World.BeforePush = {}
        $f = "$($script:World.Seed)/nodes/the-grid/uptime-kuma/docker-compose.yml"
        [System.IO.File]::WriteAllText($f, ([System.IO.File]::ReadAllText($f) -replace '2\.5\.13-rootless@sha256:a+', "2.5.13-rootless@sha256:$('d' * 64)"))
        & git -C $script:World.Seed commit -qam 'same line' 2>&1 | Out-Null
        & git -C $script:World.Seed push -q $script:World.Origin main 2>&1 | Out-Null
    }
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'another person changed the same line: no deploy, no half rebase' ($w.Deploys -eq 0 -and $r.exitCode -ne 0 -and (Get-OriginPin $w) -eq '2.5.13-rootless@d' -and -not (Test-Path "$($w.Automation)/.git/rebase-merge") -and (Test-CloneInSync $w)) "exit $($r.exitCode) $($r.error) $($r.undo)"

    # A change of the same compose file, on another line, that the live clone does not have.
    $otherLine = {
        $f = "$($script:World.Seed)/nodes/the-grid/uptime-kuma/docker-compose.yml"
        [System.IO.File]::AppendAllText($f, "    privileged: true`n")
        & git -C $script:World.Seed commit -qam 'other line' 2>&1 | Out-Null
        & git -C $script:World.Seed push -q $script:World.Origin main 2>&1 | Out-Null
    }
    $w = New-PinWorld
    & $module $otherLine
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'a compose change on origin is not in the live clone: refused, no commit' ($r.exitCode -eq 1 -and "$($r.refusedBecause)" -match 'not in the live clone' -and -not $w.Execute.Count -and (Get-OriginPin $w) -eq $oldPin) "$($r.refusedBecause) $($r.error)"
    $w = New-PinWorld; $w.OtherLine = $otherLine
    $w.BeforePush = { $script:World.BeforePush = {}; . $script:World.OtherLine }
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'the compose change arrives during the bump: no deploy, the pin goes back' ($w.Deploys -eq 0 -and $r.exitCode -eq 1 -and $r.error -match 'more than the pin line' -and (Get-OriginPin $w) -eq $oldPin -and (Get-LivePin $w) -eq $oldPin -and -not (Get-OperationPhase)) "exit $($r.exitCode) $($r.error) $($r.undo)"

    $w = New-PinWorld; $w.ProbeFails = @($imageNew)
    $w.OnWait = { if ($script:World.Deploys) { $script:World.OriginDown = $true } }
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'fault 9: Forgejo is away in the rollback: the old pin goes into the live file' ($r.exitCode -eq 2 -and $w.Container.Image -eq $imageOld -and (Get-LivePin $w) -eq $oldPin -and $r.warning) "exit $($r.exitCode) $($r.rollbackCheck) $($r.warning)"
    $r1 = Invoke-Recovery -Execute
    Test-Case 'Recover while Forgejo is still away: exit 2, stays open, no deploy' ($r1.exitCode -eq 2 -and (Get-OperationPhase) -eq 'git-pending' -and $w.Deploys -eq 2)
    $w.OnWait = {}; $w.OriginDown = $false
    $r1 = Invoke-Recovery -Execute
    $clean = -not (& $git -C $w.Live status --porcelain)
    $r2 = Invoke-PinBump @kuma -Execute
    Test-Case 'Recover when Forgejo answers: origin and live clone on the old pin, no local change, then the version is refused' ($r1.exitCode -eq 0 -and $clean -and (Get-OriginPin $w) -eq $oldPin -and (Get-LivePin $w) -eq $oldPin -and (Test-CloneInSync $w) -and $r2.exitCode -eq 1 -and $w.Deploys -eq 2) "exit $($r1.exitCode) origin $(Get-OriginPin $w)"

    # The push arrives, then Forgejo goes away.
    $w = New-PinWorld; $w.BeforePush = { $script:World.OriginDown = $true }
    $r = Invoke-PinBump @kuma -Execute
    $landed = (Get-OriginPin $w) -eq $newPin; $phase = Get-OperationPhase
    $w.OriginDown = $false; $w.BeforePush = {}
    $r2 = Invoke-Recovery -Execute
    Test-Case 'Forgejo goes away after the push: no deploy, Recover puts origin back' ($landed -and $phase -eq 'git-pending' -and $w.Deploys -eq 0 -and $r.exitCode -eq 2 -and $r2.exitCode -eq 0 -and (Get-OriginPin $w) -eq $oldPin -and (Get-LivePin $w) -eq $oldPin) "exit $($r.exitCode) phase $phase then $($r2.exitCode)"

    # Forgejo is away before the push.
    $w = New-PinWorld
    $w.OnWait = {}; $seen = @{ Count = 0 }
    $w.BeforePush = { $seen.Count++; throw 'the push does not start' }.GetNewClosure()
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'the push never works: exit 1, three tries, nothing changed' ($r.exitCode -eq 1 -and $seen.Count -eq 3 -and $w.Deploys -eq 0 -and (Get-OriginPin $w) -eq $oldPin -and (Test-CloneInSync $w) -and -not (Get-OperationPhase)) "exit $($r.exitCode) tries $($seen.Count) $($r.undo)"

    $w = New-PinWorld; $w.ProbeFails = @($imageOld)
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'pin: the probe fails before the change: refused, no commit' ($r.exitCode -eq 1 -and (Get-OriginPin $w) -eq $oldPin -and -not $w.Execute.Count)

    $w = New-PinWorld; $w.DataFails = @('backup')
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'pin, the backup fails: revert, the old image starts again, no blame' ($r.exitCode -eq 2 -and -not $r.imageRefusedFromNow -and (Get-OriginPin $w) -eq $oldPin -and (Get-LivePin $w) -eq $oldPin -and $w.Container.Image -eq $imageOld -and $w.Container.Status -eq 'running' -and -not (Get-OperationPhase)) "exit $($r.exitCode) $($r.rollbackCheck)"

    $w = New-PinWorld; $w.NewImageRows = 0
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'pin, empty database after the bump: revert and restore' ($r.exitCode -eq 2 -and $r.dataRestored -and $w.Rows -eq 10 -and $w.Container.Image -eq $imageOld -and (Get-OriginPin $w) -eq $oldPin) "exit $($r.exitCode) $($r.rollbackCheck)"

    $w = New-PinWorld; $w.PullFails = $true
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'the pull fails after the push: revert, no deploy, exit 1' ($r.exitCode -eq 1 -and $w.Deploys -eq 0 -and (Get-OriginPin $w) -eq $oldPin -and (Get-LivePin $w) -eq $oldPin -and -not (Get-OperationPhase)) "exit $($r.exitCode) $($r.undo)"

    $w = New-PinWorld
    [System.IO.File]::AppendAllText($w.LiveCompose, "# local`n"); $r1 = Invoke-PinBump @kuma -Execute
    & $git -C $w.Live checkout -q -- .; [System.IO.File]::WriteAllText("$($w.Automation)/other.txt", "x`n"); 
    # The engine throws here. The command line changes that into exit code 1.
    $dirtyMessage = ''
    try { Invoke-PinBump @kuma -Execute | Out-Null } catch { $dirtyMessage = $_.Exception.Message }
    Test-Case 'a local change in the compose folder of the live clone: refused' ($r1.exitCode -eq 1 -and "$($r1.refusedBecause)" -match 'uncommitted') "$($r1.refusedBecause)"
    Test-Case 'a dirty automation clone: refused' ($dirtyMessage -match 'uncommitted' -and -not $w.Execute.Count)

    $w = New-PinWorld
    $r = Invoke-PinBump -StackName uptime-kuma -ServiceName uptime-kuma -NewTag '2.6.0-rootless' -Execute
    $r2 = Invoke-PinBump -StackName uptime-kuma -ServiceName uptime-kuma -NewTag '2.5.14' -Execute
    Test-Case 'a minor bump and a different suffix: refused' ($r.exitCode -eq 1 -and $r2.exitCode -eq 1 -and -not $w.Execute.Count)

    $w = New-PinWorld
    $r = Invoke-PinBump @kuma -ExpectedDigest $imageNext -Execute
    Test-Case 'pin: the registry gives another digest than the checked one: refused' ($r.exitCode -eq 1 -and (Get-OriginPin $w) -eq $oldPin -and -not $w.Execute.Count)
    $allowed = & $module { @((Test-AllowedBump '5.0.1-full' '5.1.0-full' -AllowMinor), (Test-AllowedBump '5.0.1-full' '5.1.0-full'), (Test-AllowedBump '5.1.0' '5.0.9' -AllowMinor), (Test-AllowedBump '5.0.1' '6.0.0' -AllowMinor), (Test-AllowedBump '5.0.1' '5.0.2')) }
    Test-Case 'AllowMinor: only a higher minor of the same major' (($allowed -join ' ') -eq 'True False False False True')

    foreach ($phase in 'edited', 'committed', 'pushed', 'deploying') {
        $w = New-PinWorld
        $file = "$($w.Automation)/$composePath"
        [System.IO.File]::WriteAllText($file, ([System.IO.File]::ReadAllText($file) -replace '2\.5\.13-rootless@sha256:a+', "2.5.14-rootless@$imageNew"))
        $operation = @{
            kind = 'pin'; stack = 'uptime-kuma'; service = 'uptime-kuma'; server = 'the-grid'; container = 'uptime-kuma'; imageRef = $w.Container.Ref
            oldImageId = $imageOld; newImageId = $imageNew; newDigest = $imageNew; commit = $null; restartUsed = $false
            oldPin = "2.5.13-rootless@$imageOld"; newPin = "2.5.14-rootless@$imageNew"
        }
        if ($phase -ne 'edited') { & $git -C $w.Automation commit -qam bump; $operation.commit = & $git -C $w.Automation rev-parse HEAD }
        if ($phase -in 'pushed', 'deploying') { & $git -C $w.Automation push -q origin main }
        if ($phase -eq 'deploying') { & $git -C $w.Live pull -q --ff-only; $w.Images += $imageNew; $w.Container.Image = $imageNew; $w.ProbeFails = @($imageNew) }
        Set-OpenOperation $operation $phase
        $r = Invoke-Recovery -Execute
        $expected = if ($phase -eq 'deploying') { 2 } else { 0 }
        Test-Case "pin, crash in the phase ${phase}: everything on the old pin" ($r.exitCode -eq $expected -and $w.Container.Image -eq $imageOld -and (Get-OriginPin $w) -eq $oldPin -and (Get-LivePin $w) -eq $oldPin -and (Test-CloneInSync $w) -and -not (Get-OperationPhase)) "exit $($r.exitCode) origin $(Get-OriginPin $w)"
    }

    # Fault 10: the same bump for a stack on ARCADE (local Git and docker, no ssh).
    $w = New-PinWorld -Server 'arcade'; $w.HostDown = $true
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'fault 10: bump on ARCADE, no ssh' ($r.exitCode -eq 0 -and $w.Container.Image -eq $imageNew -and (Get-LivePin $w) -eq $newPin) "$($r.error) $($r.refusedBecause)"
    $w = New-PinWorld -Server 'arcade'; $w.ProbeFails = @($imageNew); $w.OnWait = { if ($script:World.Deploys) { $script:World.OriginDown = $true } }
    $r = Invoke-PinBump @kuma -Execute
    Test-Case 'fault 9 on ARCADE: Forgejo is away in the rollback' ($r.exitCode -eq 2 -and $w.Container.Image -eq $imageOld -and (Get-LivePin $w) -eq $oldPin -and $r.warning) "exit $($r.exitCode) $($r.rollbackCheck)"
}

New-Item -ItemType Directory -Path $testRoot | Out-Null
try {
    if ($Part -ne 'Pin') { Test-TagPart }
    if ($Part -ne 'Tag') { Test-PinPart }
}
catch { "ERROR $($_.Exception.Message)`n$($_.ScriptStackTrace)"; $script:FailCount++ }
finally {
    Remove-Module $module
    if ((Split-Path $testRoot -Leaf) -eq "claude-ops-test-$PID") { Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue }
}
''
"$($script:CaseCount - $script:FailCount)/$($script:CaseCount) PASS"
exit [int]($script:FailCount -gt 0)
