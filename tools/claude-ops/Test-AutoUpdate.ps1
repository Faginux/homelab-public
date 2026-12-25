#Requires -Version 7
<#
    Test-AutoUpdate.ps1: offline tests of AutoUpdate.psm1. The engine, the two check tools,
    Telegram, the heartbeat and the clock are false. Nothing leaves the temporary folder.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version 1.0
$ErrorActionPreference = 'Stop'

$module = Import-Module (Join-Path $PSScriptRoot 'AutoUpdate.psm1') -Force -PassThru
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) "auto-update-test-$PID"
$script:FailCount = 0
$script:CaseCount = 0

function Test-Case {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][bool]$Condition, [string]$Detail = '')
    $script:CaseCount++
    if (-not $Condition) { $script:FailCount++ }
    '{0}  {1}{2}' -f $(if ($Condition) { 'PASS' } else { 'FAIL' }), $Name, $(if (-not $Condition -and $Detail) { "  [$Detail]" })
}

& $module {
    function script:Get-RunTime { $script:World.Now }
    function script:Get-StateDirectory { $script:World.Folder }
    function script:Get-BadImageList { $script:World.Bad }
    function script:Get-InterruptedOperation { $script:World.Open }
    function script:Get-VersionLabel { $script:World.Hub }
    function script:Send-Telegram { param($Text) if ($script:World.TelegramDown) { return 'error' }; $script:World.Sent += $Text; 'ok' }
    function script:Send-Heartbeat { $script:World.Beats++; 'ok' }
    function script:Get-AutoUpdateCatalog {
        foreach ($key in $script:World.Services.Keys | Sort-Object) {
            $s = $script:World.Services[$key]
            [pscustomobject]@{ Key = "$key/$key"; Stack = $key; Service = $key; Mode = $s.Mode; ImageRepo = "$($s.Registry)x/$key"; Tier = $s.Tier; Releases = "x/$key"; AllowMinor = $s.AllowMinor; MaxVersionOf = $s.MaxVersionOf; HasData = $s.HasData }
        }
    }
    function script:Get-UpdateCandidate {
        param($StackName, $ServiceName, $NewTag)
        $s = $script:World.Services[$StackName]
        if ($s.Throws) { throw $s.Throws }
        $new = if ($s.Mode -eq 'pin') { $NewTag } else { $s.New }
        [pscustomobject]@{ Repository = "x/$StackName"; CurrentDigest = 'sha256:old'; CurrentVersion = $s.Old; NewDigest = $(if ($new) { "sha256:$StackName-$new$($s.Build)" } else { '' }); NewVersion = $new }
    }
    function script:Invoke-CheckTool {
        param($Name, $Arguments)
        $w = $script:World
        $w.Tools += "$Name $($Arguments[0])"
        if ($Arguments -contains '-only') { $w.Only = $Arguments[-1] }
        if ($Name -eq 'komodo-gate') {
            if ($w.GateThrows) { throw 'the scan failed' }
            return @{ verdict = $w.Verdict; detail = 'd'; current = $Arguments[1]; candidate = $(if ($w.GateOther) { 'x/y@sha256:other' } else { $Arguments[2] }) } | ConvertTo-Json
        }
        if ($w.ReleaseThrows) { throw 'GitHub does not answer' }
        if ($Arguments -contains '-json') { return ConvertTo-Json -InputObject @($w.News) }
        $w.Release | ConvertTo-Json
    }
    function script:Invoke-FakeEngine {
        param($Name, $Digest, $Execute)
        $w = $script:World
        if (-not $Execute) { $w.DryCalls += "$Name $Digest"; return @{ exitCode = 0; dryRun = $true } }
        $w.LiveCalls += "$Name $Digest"
        if ($w.EngineThrows) { $w.Open = @(@{ stack = $Name; service = $Name; phase = 'deploying' }); throw 'the engine stopped' }
        $r = if ($w.Results[$Name]) { $w.Results[$Name].Clone() } else { @{ exitCode = 0; check = 'good' } }
        if ($r.exitCode -eq 0) { $w.Services[$Name].Old = $w.Services[$Name].New; $w.Services[$Name].New = '' }
        return $r
    }
    function script:Invoke-ServiceUpdate { param($StackName, $ServiceName, $ExpectedDigest, [switch]$Execute) Invoke-FakeEngine $StackName $ExpectedDigest $Execute }
    function script:Invoke-PinBump { param($StackName, $ServiceName, $NewTag, $ExpectedDigest, [switch]$Execute) Invoke-FakeEngine $StackName "$NewTag $ExpectedDigest" $Execute }
    function script:Invoke-Recovery { param([switch]$Execute) $script:World.Recoveries++; if ($script:World.RecoveryResult.exitCode -eq 0) { $script:World.Open = @() }; $script:World.RecoveryResult }
}

function New-World {
    param([hashtable]$Services = @{ app = @{} }, [int[]]$LiveTiers = @(1))
    foreach ($name in @($Services.Keys)) {
        $service = @{ Mode = 'tag'; Tier = 1; AllowMinor = $false; MaxVersionOf = $null; Old = '1.2.0'; New = '1.2.1'; Build = ''; Throws = ''; HasData = $false; Registry = '' }
        foreach ($field in @($Services[$name].Keys)) { $service[$field] = $Services[$name][$field] }
        $Services[$name] = $service
    }
    $folder = Join-Path $testRoot ([guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Path $folder | Out-Null
    $world = @{
        Now = [datetime]'2026-12-01T10:35:20'; Folder = $folder; Services = $Services; Bad = @(); Open = @(); Hub = ''; News = @(); Verdict = 'PASSA'
        Release = @{ found = $true; prerelease = $false; breaking = @(); security = @(); empty_notes = @() }
        Sent = @(); Beats = 0; Tools = @(); DryCalls = @(); LiveCalls = @(); Results = @{}; Recoveries = 0; RecoveryResult = @{ exitCode = 0; recovered = @() }
        TelegramDown = $false; GateThrows = $false; GateOther = $false; ReleaseThrows = $false; EngineThrows = $false; Only = ''
    }
    & $module { param($w, $t) $script:World = $w; $script:Settings.LiveTiers = $t } $world $LiveTiers
    return $world
}

function Invoke-Day {
    # One run each day, always 15 seconds earlier than the day before. Returns the last run.
    param([Parameter(Mandatory)][hashtable]$World, [int]$Days = 1, [switch]$Dry)
    foreach ($day in 1..$Days) {
        $last = Invoke-AutoUpdateRun -Execute:(-not $Dry)
        $World.Now = $World.Now.AddDays(1).AddSeconds(-15)
    }
    return $last
}

New-Item -ItemType Directory -Path $testRoot | Out-Null
try {
    # ------------------------------------------------------------ the good path

    $w = New-World
    $r = Invoke-Day $w 5
    Test-Case 'a patch waits 5 days' ($r.rows[0].decision -eq 'wait' -and -not $w.LiveCalls.Count -and 'komodo-gate -pair' -notin $w.Tools) $r.rows[0].reason
    $r = Invoke-Day $w
    Test-Case 'then the exact digest goes to the engine, with no message' ($r.rows[0].decision -eq 'updated' -and $w.LiveCalls[0] -eq 'app sha256:app-1.2.1' -and -not $w.Sent.Count -and $w.Beats -eq 6)
    $r = Invoke-Day $w
    Test-Case 'the next day there is nothing to do' ($r.rows[0].decision -eq 'none' -and $w.LiveCalls.Count -eq 1)

    $w = New-World
    $r = Invoke-Day $w 9 -Dry
    Test-Case 'dry run: judged one time, the engine never gets -Execute' ($r.rows[0].decision -eq 'would-update' -and -not $w.LiveCalls.Count -and $w.DryCalls.Count -eq 1 -and (Get-AutoUpdateReport).Judged -eq 1)
    $r = Invoke-Day $w
    Test-Case 'after the dry run, -Execute scans again and updates' ($r.rows[0].decision -eq 'updated' -and @($w.Tools | Where-Object { $_ -match 'gate' }).Count -eq 2)

    $w = New-World -Services @{ app = @{ Tier = 2 } }
    $r = Invoke-Day $w 9
    Test-Case 'a tier that Faginux did not open: only judged, also with -Execute' ($r.rows[0].decision -eq 'would-update' -and -not $w.LiveCalls.Count)
    $tiers = [regex]::Match([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'AutoUpdate.psm1')), 'LiveTiers\s+= @\(([^)]*)\)').Groups[1].Value
    Test-Case 'the file opens no tier 2 or 3' ($tiers -notmatch '[23]') "LiveTiers: $tiers"

    # release-check names an image without its registry host.
    $w = New-World -Services @{ app = @{ Mode = 'pin'; Old = 'v1.2.0'; New = ''; Registry = 'ghcr.io/' }; hub = @{ Mode = 'pin'; New = '' } }
    $w.News = @([pscustomobject]@{ name = 'x/app'; patch = 'v1.2.1' })
    $r = Invoke-Day $w
    Test-Case 'a pin on another registry: release-check gets the short name, and its answer arrives' ($w.Only -eq 'x/app,x/hub' -and $r.rows[0].to -eq 'v1.2.1' -and $r.rows[0].decision -eq 'wait' -and $r.rows[1].decision -eq 'none') "only: $($w.Only), to: $($r.rows[0].to), $($r.rows[0].reason)"

    # ------------------------------------------------------------ the clock

    $w = New-World; $w.Release.security = @('v1.2.1 (CVE-2026-1234)')
    Invoke-Day $w 2 | Out-Null; $before = $w.LiveCalls.Count
    Invoke-Day $w | Out-Null
    Test-Case 'a security fix waits 2 days' ($before -eq 0 -and $w.LiveCalls.Count -eq 1)
    $w = New-World; $w.Release.security = @('v1.2.1 (Security)', 'v1.2.1 (GHSA-x)')
    Invoke-Day $w 5 | Out-Null; $before = $w.LiveCalls.Count
    Invoke-Day $w | Out-Null
    Test-Case 'the bare word "Security" does not make the wait shorter' ($before -eq 0 -and $w.LiveCalls.Count -eq 1)

    $w = New-World -Services @{ app = @{ AllowMinor = $true; New = '1.3.0' } }
    Invoke-Day $w 10 | Out-Null; $before = $w.LiveCalls.Count
    Invoke-Day $w | Out-Null
    Test-Case 'an allowed minor waits 10 days' ($before -eq 0 -and $w.LiveCalls.Count -eq 1)

    $w = New-World
    Invoke-Day $w 4 | Out-Null; $w.Services.app.New = '1.2.2'
    Invoke-Day $w 5 | Out-Null; $before = $w.LiveCalls.Count
    Invoke-Day $w | Out-Null
    Test-Case 'a newer version starts the clock again' ($before -eq 0 -and $w.LiveCalls[0] -match '1\.2\.2')

    $w = New-World
    foreach ($n in 1..7) { $w.Services.app.New = "1.2.$n"; Invoke-Day $w 3 | Out-Null }
    $before = $w.LiveCalls.Count; Invoke-Day $w | Out-Null
    Test-Case 'a new version each 3 days: at day 21, a version of 2 days or more is enough' ($before -eq 0 -and $w.LiveCalls.Count -eq 1 -and -not $w.Sent.Count)

    $w = New-World -Services @{ app = @{ New = '1.2.0'; Build = 'b' } }
    Invoke-Day $w 6 | Out-Null
    Test-Case 'a rebuild of the same version: no release notes, same wait' ($w.LiveCalls.Count -eq 1 -and 'release-check -release' -notin $w.Tools)

    # ------------------------------------------------------------ the reasons to wait

    $refusals = [ordered]@{
        'major'                      = @{ S = @{ New = '2.0.0' }; Match = 'major' }
        'minor that is not allowed'  = @{ S = @{ New = '1.3.0' }; Match = 'minor' }
        'older version'              = @{ S = @{ New = '1.1.9' }; Match = 'vecchia' }
        'pre-release suffix'         = @{ S = @{ New = '1.2.1-rc1' }; Match = 'suffisso' }
        'no version label'           = @{ S = @{ Old = 'master'; New = 'master'; Build = 'b' }; Match = 'non leggibile' }
        'breaking notes'             = @{ S = @{}; R = @{ breaking = @('v1.2.1 (breaking)') }; Match = 'note da leggere' }
        'empty notes'                = @{ S = @{}; R = @{ empty_notes = @('v1.2.1') }; Match = 'note vuote' }
        'no release'                 = @{ S = @{}; R = @{ found = $false }; Match = 'non esiste' }
        'pre-release'                = @{ S = @{}; R = @{ prerelease = $true }; Match = 'pre-release' }
        'above the hub'              = @{ S = @{ MaxVersionOf = @{ Server = 'h'; Container = 'c' } }; Hub = '1.2.0'; Match = 'hub' }
        'hub version not known'      = @{ S = @{ MaxVersionOf = @{ Server = 'h'; Container = 'c' } }; Hub = ''; Match = 'hub' }
        'gate says BLOCCA'           = @{ S = @{}; Verdict = 'BLOCCA'; Match = 'BLOCCA' }
        'gate with an unknown word'  = @{ S = @{}; Verdict = 'passa'; Match = 'gate' }
        'image in the bad list'      = @{ S = @{}; Bad = @('sha256:app-1.2.1'); Match = 'fallita' }
    }
    foreach ($name in $refusals.Keys) {
        $c = $refusals[$name]
        $w = New-World -Services @{ app = $c.S.Clone() }
        if ($c.R) { foreach ($f in $c.R.Keys) { $w.Release[$f] = $c.R[$f] } }
        if ($c.Hub) { $w.Hub = $c.Hub }; if ($c.Verdict) { $w.Verdict = $c.Verdict }; if ($c.Bad) { $w.Bad = $c.Bad }
        $r = Invoke-Day $w 20
        $quiet = -not $w.Sent.Count
        Invoke-Day $w 9 | Out-Null
        Test-Case "waits: $name. One message after 21 days" ($r.rows[0].decision -eq 'wait' -and $r.rows[0].reason -match $c.Match -and -not $w.LiveCalls.Count -and $quiet -and $w.Sent.Count -eq 1) "$($r.rows[0].decision) $($r.rows[0].reason) sent $($w.Sent.Count)"
    }
    $w = New-World; $w.Release.breaking = @('v1.2.1 (breaking)')
    Invoke-Day $w 22 | Out-Null
    Test-Case 'the message after 21 days gives the command' ($w.Sent[0] -match 'Invoke-ClaudeOps\.ps1 -Action Update -Stack app -Service app -Digest sha256:app-1\.2\.1 -Execute')
    foreach ($name in 'image in the bad list', 'gate says BLOCCA', 'no release', 'pre-release', 'pre-release suffix', 'older version', 'above the hub') {
        $c = $refusals[$name]; $w = New-World -Services @{ app = $c.S.Clone() }
        if ($c.R) { foreach ($f in $c.R.Keys) { $w.Release[$f] = $c.R[$f] } }
        if ($c.Hub) { $w.Hub = $c.Hub }; if ($c.Verdict) { $w.Verdict = $c.Verdict }; if ($c.Bad) { $w.Bad = $c.Bad }
        Invoke-Day $w 22 | Out-Null
        Test-Case "the message gives no command: $name" ($w.Sent.Count -eq 1 -and $w.Sent[0] -notmatch 'Invoke-ClaudeOps')
    }

    $w = New-World -Services @{ app = @{ MaxVersionOf = @{ Server = 'h'; Container = 'c' } } }; $w.Hub = '1.2.1'
    Invoke-Day $w 6 | Out-Null
    Test-Case 'equal to the hub: OK' ($w.LiveCalls.Count -eq 1)

    # ------------------------------------------------------------ errors never mean "go"

    foreach ($fault in 'GateThrows', 'GateOther', 'ReleaseThrows') {
        $w = New-World; $w[$fault] = $true
        $r = Invoke-Day $w 12
        Test-Case "fault ${fault}: no update, one message" ($r.rows[0].decision -eq 'error' -and -not $w.LiveCalls.Count -and $w.Sent.Count -eq 1 -and $w.Beats -eq 12) "$($r.rows[0].decision) sent $($w.Sent.Count)"
    }
    $w = New-World -Services @{ app = @{}; bad = @{ Throws = 'HOST-UNREACHABLE' } }
    $r = Invoke-Day $w 3; $quiet = -not $w.Sent.Count
    Invoke-Day $w 3 | Out-Null
    Test-Case 'one service with an error does not stop the others, message on day 3' ($quiet -and $w.Sent.Count -eq 1 -and $w.LiveCalls.Count -eq 1)
    $w.Services.bad.Throws = ''; $w.Services.bad.New = ''
    Invoke-Day $w | Out-Null
    $w.Services.bad.Throws = 'again'; Invoke-Day $w 2 | Out-Null
    Test-Case 'after a good day, the count of an error starts again' ($w.Sent.Count -eq 1)

    # ------------------------------------------------------------ failures

    $w = New-World -Services @{ a = @{}; b = @{}; c = @{} }
    $w.Results.a = @{ exitCode = 2; updateFailure = 'probe failed'; imageRefusedFromNow = $true }
    $r = Invoke-Day $w 6
    Test-Case 'a failure stops the day: one message, no second service' ($w.LiveCalls.Count -eq 1 -and $w.Sent.Count -eq 1 -and $w.Sent[0] -match 'tornato alla versione di prima' -and $w.Sent[0] -match 'probe failed' -and $r.stopped)
    $w.Bad = @('sha256:a-1.2.1')
    Invoke-Day $w | Out-Null
    Test-Case 'the next day the other services go on' ($w.LiveCalls.Count -eq 3)

    $w = New-World; $w.Results.app = @{ exitCode = 2; updateFailure = 'Komodo'; imageRefusedFromNow = $false }
    Invoke-Day $w 12 | Out-Null
    Test-Case 'a failure that blames no image: two tries, then stop' ($w.LiveCalls.Count -eq 2 -and $w.Sent.Count -eq 2)

    $w = New-World -Services @{ a = @{}; b = @{} }
    $w.Results.a = @{ exitCode = 3; updateFailure = 'probe failed'; rollbackCheck = 'no space' }
    Invoke-Day $w 6 | Out-Null
    Test-Case 'the rollback fails: urgent message with the command' ($w.LiveCalls.Count -eq 1 -and $w.Sent.Count -eq 1 -and $w.Sent[0].StartsWith("`u{1F6A8}") -and $w.Sent[0] -match 'Recover -Execute' -and $w.Sent[0] -match 'no space' -and $w.Sent[0] -notmatch '-Data')
    $w = New-World -Services @{ a = @{ HasData = $true } }; $w.Results.a = @{ exitCode = 3; error = 'x' }
    Invoke-Day $w 6 | Out-Null
    Test-Case 'a service with data: the urgent message names the data choice' ($w.Sent[0] -match '-Data Restore' -and $w.Sent[0] -match '-Data Keep')
    $w = New-World -Services @{ a = @{}; b = @{} }
    $w.Results.a = @{ exitCode = 3; updateFailure = 'probe failed'; rollbackCheck = 'no space' }
    Invoke-Day $w 6 | Out-Null
    $w.Open = @(@{ stack = 'a'; service = 'a'; phase = 'rollback-failed' }); $w.RecoveryResult = @{ exitCode = 3; recovered = @(@{ stack = 'a'; exitCode = 3; error = 'still bad' }) }
    Invoke-Day $w 4 | Out-Null
    Test-Case 'an open operation: Recover each day, no update, one message' ($w.Recoveries -eq 4 -and $w.LiveCalls.Count -eq 1 -and $w.Sent.Count -eq 2)
    $w.RecoveryResult = @{ exitCode = 0; recovered = @() }
    Invoke-Day $w | Out-Null
    Test-Case 'Recover works: the run goes on' ($w.LiveCalls.Count -gt 1)

    $w = New-World -Services @{ a = @{}; b = @{} }; $w.EngineThrows = $true
    $r = Invoke-Day $w 6
    Test-Case 'the engine stops in the middle: urgent message, no second service' ($w.LiveCalls.Count -eq 1 -and $r.stopped -and $w.Sent[0].StartsWith("`u{1F6A8}"))

    $w = New-World; $w.Open = @(@{ stack = 'a'; service = 'a'; phase = 'deploying' })
    $r = Invoke-Day $w 5 -Dry
    Test-Case 'dry run with an open operation: no Recover, one message' ($w.Recoveries -eq 0 -and $w.Sent.Count -eq 1 -and $r.stopped)

    $w = New-World; $w.Results.app = @{ exitCode = 1; refusedBecause = @('a compose change waits') }
    $r = Invoke-Day $w 12
    Test-Case 'the engine refuses each day: one message' ($r.rows[0].decision -eq 'refused' -and $w.Sent.Count -eq 1 -and $w.Sent[0] -match 'compose change')

    $w = New-World -Services @{ a = @{}; b = @{}; c = @{} }
    Invoke-Day $w 6 | Out-Null; $first = $w.LiveCalls.Count
    Invoke-Day $w | Out-Null
    Test-Case 'two services each day at most' ($first -eq 2 -and $w.LiveCalls.Count -eq 3)

    $w = New-World; $w.Results.app = @{ exitCode = 2; updateFailure = 'x'; imageRefusedFromNow = $true }; $w.TelegramDown = $true
    Invoke-Day $w 6 | Out-Null
    Test-Case 'a text that does not go out: no heartbeat' ($w.Beats -eq 5)
    $w.TelegramDown = $false; $w.Bad = @('sha256:app-1.2.1')
    Invoke-Day $w 2 | Out-Null
    Test-Case 'Telegram is away: the message goes out the next day, one time' ($w.Sent.Count -eq 1)

    # ------------------------------------------------------------ pins

    $w = New-World -Services @{ pin = @{ Mode = 'pin'; Old = '5.0.1-full'; AllowMinor = $true } }
    $w.News = @([pscustomobject]@{ name = 'x/pin'; safe = '5.1.0-full'; patch = '5.0.2-full'; major = '6.0.0-full' })
    Invoke-Day $w 11 | Out-Null
    Test-Case 'a pin with AllowMinor takes "safe"' ($w.LiveCalls[0] -eq 'pin 5.1.0-full sha256:pin-5.1.0-full')
    $w = New-World -Services @{ pin = @{ Mode = 'pin'; Old = '5.0.1-full' } }
    $w.News = @([pscustomobject]@{ name = 'x/pin'; safe = '5.1.0-full'; patch = '5.0.2-full' })
    Invoke-Day $w 6 | Out-Null
    Test-Case 'a pin without AllowMinor takes "patch"' ($w.LiveCalls[0] -eq 'pin 5.0.2-full sha256:pin-5.0.2-full')
    $w = New-World -Services @{ pin = @{ Mode = 'pin'; Old = '5.0.1-full' } }
    $w.News = @([pscustomobject]@{ name = 'x/pin'; safe = '5.1.0-full' })
    $r = Invoke-Day $w 11
    Test-Case 'a pin with only a newer minor: the report names it, the job does nothing' ($r.rows[0].decision -eq 'manual' -and $r.rows[0].to -eq '5.1.0-full' -and -not $w.LiveCalls.Count)
}
catch { "ERROR $($_.Exception.Message)`n$($_.ScriptStackTrace)"; $script:FailCount++ }
finally {
    Remove-Module $module
    if ((Split-Path $testRoot -Leaf) -eq "auto-update-test-$PID") { Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue }
}
''
"$($script:CaseCount - $script:FailCount)/$($script:CaseCount) PASS"
exit [int]($script:FailCount -gt 0)
