#Requires -Version 7
<#
    The daily update job: it decides which service can update, and asks the engine
    (ClaudeOps.psm1) to do it. Rules: PLANS/PLAN-AUTO-UPDATE.md, sections 5 and 7.

    Each step must say yes. An error, a timeout or a missing value means "wait", never "go".
    No language model runs here. The texts for Faginux are in Italian.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'ClaudeOps.psm1')

$script:Settings = @{
    # A service of another tier is only judged, also with -Execute. Faginux opens each tier.
    LiveTiers     = @()
    PatchDays     = 5
    MinorDays     = 10
    SecurityDays  = 2
    # A candidate that waits so long needs only MinimumDays, or Faginux gets one message.
    LimitDays     = 21
    MinimumDays   = 2
    # An error that stays so long gives one message.
    ErrorDays     = 3
    MaxPerRun     = 2
    # The same version can fail with no fault of the image (network, Komodo). Then the job stops trying.
    MaxFailures   = 2
    ToolServer    = 'the-grid'
    ToolDirectory = '/usr/local/bin'
    ToolClone     = '/home/ops/github/homelab'
    Telegram      = 'S:\Scripts\Tmm\telegram.config.psd1'
    # One line with the push URL of Uptime Kuma. It is a secret: outside the repository.
    HeartbeatFile = 'S:\Scripts\DockerAutoUpdate\kuma-push-url.txt'
}

# ---------------------------------------------------------------- small seams (the tests replace them)

function Get-RunTime { Get-Date }

function Invoke-CheckTool {
    # release-check and komodo-gate on the-grid. The two print JSON. An exit code that is not 0 throws.
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string[]]$Arguments)
    Invoke-HostProgram -ServerName $script:Settings.ToolServer -Program "$($script:Settings.ToolDirectory)/$Name" -Arguments $Arguments
}

function Send-Telegram {
    # Returns ok, not-configured or error. Never the text of the error: it can have the token.
    param([Parameter(Mandatory)][string]$Text)
    if (-not (Test-Path -LiteralPath $script:Settings.Telegram)) { return 'not-configured' }
    try {
        $telegram = Import-PowerShellDataFile -Path $script:Settings.Telegram
        $body = @{ chat_id = $telegram.ChatId; text = $Text } | ConvertTo-Json -Compress
        Invoke-RestMethod -Method Post -Uri "https://api.telegram.org/bot$($telegram.BotToken)/sendMessage" -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 15 | Out-Null
        return 'ok'
    }
    catch { return 'error' }
}

function Send-Heartbeat {
    # Tells Uptime Kuma that the job ran to its end. Never returns the URL.
    if (-not (Test-Path -LiteralPath $script:Settings.HeartbeatFile)) { return 'not-configured' }
    try {
        $url = ((Get-Content -LiteralPath $script:Settings.HeartbeatFile -Raw).Trim() -split '\?')[0]
        Invoke-RestMethod -Uri "${url}?status=up&msg=OK" -TimeoutSec 15 | Out-Null
        return 'ok'
    }
    catch { return 'error' }
}

# ---------------------------------------------------------------- rules (no input or output)

function Get-ShortImageName {
    # The name that release-check uses: no registry host. "ghcr.io/a/b" -> "a/b", "a/b" -> "a/b".
    param([Parameter(Mandatory)][string]$ImageRepo)
    $first, $rest = $ImageRepo -split '/', 2
    if ($rest -and ($first -match '[.:]' -or $first -eq 'localhost')) { $rest } else { $ImageRepo }
}

function ConvertTo-VersionPart {
    # "v3.5.2", "5.0.1-full" -> parts. $null if the text is not a version with three numbers.
    param([AllowEmptyString()][AllowNull()][string]$Text)
    $m = [regex]::Match("$Text", '^v?(\d+)\.(\d+)\.(\d+)(-[A-Za-z0-9._-]+)?$')
    if (-not $m.Success) { return $null }
    [pscustomobject]@{ Number = [version]"$($m.Groups[1].Value).$($m.Groups[2].Value).$($m.Groups[3].Value)"; Suffix = $m.Groups[4].Value }
}

function Get-VersionDecision {
    # Kind: rebuild, patch, minor. Or a reason why this version is not for the job.
    param([Parameter(Mandatory)]$Policy, [Parameter(Mandatory)]$Candidate, [string]$MaxVersion)
    $result = { param($Go, $Kind, $Reason) [pscustomobject]@{ Go = $Go; Kind = $Kind; Reason = $Reason } }
    $old = ConvertTo-VersionPart $Candidate.CurrentVersion
    $new = ConvertTo-VersionPart $Candidate.NewVersion
    if (-not $old -or -not $new) { return & $result $false '' "versione non leggibile ('$($Candidate.CurrentVersion)' -> '$($Candidate.NewVersion)')" }
    # "3.6.0-rc1": a floating tag can point to a test version.
    if ($old.Suffix -ne $new.Suffix) { return & $result $false '' "suffisso diverso ($($Candidate.CurrentVersion) -> $($Candidate.NewVersion))" }
    if ($new.Number -lt $old.Number) { return & $result $false '' "versione più vecchia ($($Candidate.NewVersion))" }
    if ($Policy.MaxVersionOf) {
        $max = ConvertTo-VersionPart $MaxVersion
        if (-not $max) { return & $result $false '' 'versione dell''hub non leggibile' }
        if ($new.Number -gt $max.Number) { return & $result $false '' "prima va aggiornato l'hub ($MaxVersion)" }
    }
    if ($new.Number.Major -ne $old.Number.Major) { return & $result $false 'major' 'nuova major: a mano' }
    if ($new.Number.Minor -ne $old.Number.Minor) {
        if (-not $Policy.AllowMinor) { return & $result $false 'minor' 'nuova minor: a mano per questo servizio' }
        return & $result $true 'minor' ''
    }
    & $result $true $(if ($new.Number -eq $old.Number) { 'rebuild' } else { 'patch' }) ''
}

function Get-ReleaseDecision {
    # Release: the object that release-check -release prints.
    param([Parameter(Mandatory)]$Release)
    $reason = if (-not $Release.found) { 'la release non esiste su GitHub' }
    elseif ($Release.prerelease) { 'è una pre-release' }
    elseif (@($Release.breaking).Count) { "note da leggere: $(@($Release.breaking) -join ', ')" }
    elseif (@($Release.empty_notes).Count) { "note vuote: $(@($Release.empty_notes) -join ', ')" }
    else { '' }
    # A person can read notes and decide. A release that is missing or a test version is not a choice.
    $byHand = $Release.found -and -not $Release.prerelease
    # Only the ID of an advisory makes the wait shorter. Many releases have the bare word "Security".
    $advisory = @($Release.security | Where-Object { $_ -match 'CVE-\d{4}-\d+|GHSA(-[0-9a-z]{4}){3}' })
    [pscustomobject]@{ Go = -not $reason; Security = [bool]$advisory.Count; Reason = $reason; ByHand = $byHand }
}

function Get-WaitDecision {
    # Whole days, so the minute of the run does not matter.
    param([Parameter(Mandatory)][string]$Kind, [bool]$Security, [Parameter(Mandatory)][datetime]$FirstSeen, [Parameter(Mandatory)][datetime]$PendingSince, [Parameter(Mandatory)][datetime]$Now)
    $s = $script:Settings
    $need = if ($Security) { $s.SecurityDays } elseif ($Kind -eq 'minor') { $s.MinorDays } else { $s.PatchDays }
    $age = ($Now.Date - $FirstSeen.Date).Days
    if (($Now.Date - $PendingSince.Date).Days -ge $s.LimitDays) { $need = [Math]::Min($need, $s.MinimumDays) }
    [pscustomobject]@{ Go = $age -ge $need; Reason = "attesa: $age giorni su $need" }
}

# ---------------------------------------------------------------- state of the job

function Get-JobStatePath { Join-Path (Get-StateDirectory) 'auto-update.json' }

function Read-JobState {
    $state = Read-JsonFile (Get-JobStatePath)
    if (-not $state) { $state = @{} }
    # pending: a newer digest for each service. errors: problems that stay. outbox: texts to send.
    # judged: digests that went through the full chain.
    foreach ($name in 'pending', 'errors') { if (-not $state[$name]) { $state[$name] = @{} } }
    foreach ($name in 'outbox', 'judged') { $state[$name] = @($state[$name] | Where-Object { $_ }) }
    return $state
}

function Add-Notice {
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Icon, [Parameter(Mandatory)][string]$Text)
    $State['outbox'] = @($State['outbox']) + "$Icon `u{1F5A5} ARCADE `u{00B7} `u{1F504} Aggiornamenti automatici`n`n$Text"
}

function Limit-Text {
    param([AllowEmptyString()][AllowNull()][string]$Text, [int]$Length = 250)
    $line = ("$Text" -replace '\s+', ' ').Trim()
    if ($line.Length -gt $Length) { $line.Substring(0, $Length) + '...' } else { $line }
}

function Add-JobError {
    # Remembers since when a problem is there. One message after ErrorDays.
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][datetime]$Now)
    if (-not $State['errors'][$Key]) { $State['errors'][$Key] = @{ since = $Now.ToString('s'); notified = $false } }
    $problem = $State['errors'][$Key]
    $problem['text'] = Limit-Text $Text
    if (-not $problem['notified'] -and ($Now.Date - ([datetime]$problem['since']).Date).Days -ge $script:Settings.ErrorDays) {
        Add-Notice $State "`u{26A0}`u{FE0F}" "$Key non si controlla da $($script:Settings.ErrorDays) giorni.`nErrore: $($problem['text'])"
        $problem['notified'] = $true
    }
}

function Update-PendingRecord {
    # The clock of a candidate. A newer digest starts firstSeen again, but not pendingSince.
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)]$Candidate, [Parameter(Mandatory)][datetime]$Now)
    $record = $State['pending'][$Key]
    if (-not $record) { $record = @{ pendingSince = $Now.ToString('s'); digest = ''; stuckNotified = $false } }
    if ($record['digest'] -ne $Candidate.NewDigest) {
        $record['digest'] = $Candidate.NewDigest; $record['version'] = $Candidate.NewVersion
        $record['firstSeen'] = $Now.ToString('s'); $record['failures'] = 0; $record['dryGo'] = $false
    }
    $State['pending'][$Key] = $record
    return $record
}

# ---------------------------------------------------------------- one service

function Get-ServiceDecision {
    # Steps 1 to 5 of the chain. Throws when a fact is missing: the caller counts that as an error.
    param([Parameter(Mandatory)]$Policy, [Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$PinNews, [Parameter(Mandatory)][datetime]$Now)
    $row = [ordered]@{ key = $Policy.Key; tier = $Policy.Tier; decision = 'none'; reason = ''; from = ''; to = ''; digest = ''; policy = $Policy; candidate = $null; byHand = $false }
    $newTag = ''
    if ($Policy.Mode -eq 'pin') {
        if ($PinNews.ContainsKey('error')) { throw $PinNews['error'] }
        $news = $PinNews[(Get-ShortImageName $Policy.ImageRepo)]
        if ($news) {
            if ($news.PSObject.Properties['error'] -and $news.error) { throw $news.error }
            # "safe" can be a newer minor. "patch" stays in the same minor.
            $field = if ($Policy.AllowMinor) { 'safe' } else { 'patch' }
            if ($news.PSObject.Properties[$field]) { $newTag = $news.$field }
            else {
                # Only a version that the job may not take. The report shows it.
                $row.decision = 'manual'
                $row.to = @(foreach ($name in 'safe', 'major') { if ($news.PSObject.Properties[$name]) { $news.$name } })[0]
                $row.reason = 'versione da aggiornare a mano'
            }
        }
    }
    $candidate = Get-UpdateCandidate -StackName $Policy.Stack -ServiceName $Policy.Service -NewTag $newTag
    $row.candidate = $candidate; $row.from = $candidate.CurrentVersion
    if (-not $candidate.NewDigest) { $State['pending'].Remove($Policy.Key); return $row }

    $record = Update-PendingRecord -State $State -Key $Policy.Key -Candidate $candidate -Now $Now
    $row.to = $candidate.NewVersion; $row.digest = $candidate.NewDigest; $row.decision = 'wait'
    if ($candidate.NewDigest -in @(Get-BadImageList)) { $row.reason = 'questa immagine è già fallita'; return $row }
    if ($record['failures'] -ge $script:Settings.MaxFailures) { $row.reason = "già fallita $($record['failures']) volte: aspetto una versione nuova"; return $row }

    $hub = if ($Policy.MaxVersionOf) { Get-VersionLabel -ServerName $Policy.MaxVersionOf['Server'] -Container $Policy.MaxVersionOf['Container'] } else { '' }
    $version = Get-VersionDecision -Policy $Policy -Candidate $candidate -MaxVersion $hub
    if (-not $version.Go) { $row.reason = $version.Reason; $row.byHand = $version.Kind -in @('minor', 'major'); return $row }

    $security = $false
    if ($version.Kind -ne 'rebuild') {
        $facts = Invoke-CheckTool 'release-check' @('-release', "https://github.com/$($Policy.Releases)/releases", $candidate.CurrentVersion, $candidate.NewVersion) | ConvertFrom-Json
        $release = Get-ReleaseDecision $facts
        if (-not $release.Go) { $row.reason = $release.Reason; $row.byHand = $release.ByHand; return $row }
        $security = $release.Security
    }
    $wait = Get-WaitDecision -Kind $version.Kind -Security $security -FirstSeen ([datetime]$record['firstSeen']) -PendingSince ([datetime]$record['pendingSince']) -Now $Now
    $row.reason = $wait.Reason
    if ($wait.Go) { $row.decision = 'ready' }
    return $row
}

function Test-GateVerdict {
    # Step 6. The scan is the slow part, so it runs only for a candidate that passed the rest.
    param([Parameter(Mandatory)]$Candidate)
    $pair = Invoke-CheckTool 'komodo-gate' @('-pair', "$($Candidate.Repository)@$($Candidate.CurrentDigest)", "$($Candidate.Repository)@$($Candidate.NewDigest)") | ConvertFrom-Json
    if (-not $pair.candidate.EndsWith("@$($Candidate.NewDigest)")) { throw 'the gate judged another digest' }
    [pscustomobject]@{ Go = $pair.verdict -ceq 'PASSA'; Reason = "gate: $($pair.verdict). $(Limit-Text $pair.detail 160)" }
}

function Invoke-ApprovedUpdate {
    param([Parameter(Mandatory)]$Row, [switch]$Execute)
    $target = @{ StackName = $Row.policy.Stack; ServiceName = $Row.policy.Service; ExpectedDigest = $Row.digest; Execute = $Execute }
    if ($Row.policy.Mode -eq 'pin') { Invoke-PinBump @target -NewTag $Row.to } else { Invoke-ServiceUpdate @target }
}

function Get-ManualCommand {
    # Only for a reason that a person can judge. The digest makes the engine refuse a tag that moved.
    param([Parameter(Mandatory)]$Row)
    $action = if ($Row.policy.Mode -eq 'pin') { "BumpPin -ToTag $($Row.to)" } else { 'Update' }
    "S:\github\homelab\tools\claude-ops\Invoke-ClaudeOps.ps1 -Action $action -Stack $($Row.policy.Stack) -Service $($Row.policy.Service) -Digest $($Row.digest) -Execute"
}

function Add-FailureNotice {
    # Key: "stack/service" of the catalog. Name: how the message names the update.
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][hashtable]$Result)
    $cause = Limit-Text $(foreach ($field in 'updateFailure', 'error', 'rollbackCheck') { if ($Result[$field]) { $Result[$field]; break } })
    if ($Result['exitCode'] -eq 2) {
        $text = "$Name`: aggiornamento fallito, sono tornato alla versione di prima. Il servizio funziona.`nCausa: $cause"
        if ($Result['imageRefusedFromNow']) { $text += "`nNon riprovo questa versione." }
        if ($Result['warning']) { $text += "`nGit non è ancora allineato: lo sistemo al prossimo giro." }
        Add-Notice $State "`u{26A0}`u{FE0F}" $text
        return
    }
    Add-Notice $State "`u{1F6A8}" ("$Name`: aggiornamento fallito e il ritorno alla versione di prima NON è riuscito, o non so l'esito. Serve il tuo intervento.`nCausa: $cause" +
        $(if ($Result['rollbackCheck']) { "`nRipristino: $(Limit-Text $Result['rollbackCheck'])" }) +
        "`nSu ARCADE, in PowerShell:`nS:\github\homelab\tools\claude-ops\Invoke-ClaudeOps.ps1 -Action Recover -Execute" +
        $(if (@(Get-AutoUpdateCatalog | Where-Object { $_.Key -eq $Key -and $_.HasData })) { "`nSe chiede cosa fare dei dati, aggiungi -Data Restore (torna alla copia di prima) o -Data Keep (tieni quelli attuali)." }))
}

# ---------------------------------------------------------------- the run

function Send-Outbox {
    # A text that did not go out stays for the next run.
    param([Parameter(Mandatory)][hashtable]$State, [switch]$NoSend)
    if ($NoSend) { return }
    $State['outbox'] = @(foreach ($text in $State['outbox']) { if ((Send-Telegram $text) -ne 'ok') { $text } })
}

function Repair-OpenOperation {
    # Finishes an earlier change that stopped in the middle. Returns $true if the run can go on.
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][datetime]$Now, [switch]$Execute)
    $open = @(Get-InterruptedOperation)
    if (-not $open.Count) { $State['errors'].Remove('Recover'); return $true }
    if (-not $Execute) { Add-JobError $State 'Recover' "operazione aperta: $($open[0]['stack']), fase $($open[0]['phase'])" $Now; return $false }
    $result = Invoke-Recovery -Execute
    if ($result['exitCode'] -eq 0) { $State['errors'].Remove('Recover'); return $true }
    # One message for each problem, not one each day.
    if (-not $State['errors']['Recover']) {
        $State['errors']['Recover'] = @{ since = $Now.ToString('s'); notified = $true; text = 'operazione aperta' }
        foreach ($part in @($result['recovered'] | Where-Object { $_['exitCode'] -ge 2 })) { Add-FailureNotice $State "$($part['stack'])/$($part['service'])" $part['stack'] $part }
    }
    return $false
}

function Invoke-AutoUpdateRun {
    # Execute: update the services of LiveTiers. All other services are only judged.
    param([switch]$Execute, [switch]$NoSend)
    $now = Get-RunTime
    $state = Read-JobState
    $rows = @()
    $stopped = -not (Repair-OpenOperation -State $state -Now $now -Execute:$Execute)

    if (-not $stopped) {
        $pinNews = @{}
        try {
            $names = @(Get-AutoUpdateCatalog | Where-Object Mode -EQ 'pin' | ForEach-Object { Get-ShortImageName $_.ImageRepo }) -join ','
            $list = if ($names) { Invoke-CheckTool 'release-check' @('-repo', $script:Settings.ToolClone, '-json', '-only', $names) | ConvertFrom-Json }
            foreach ($item in @($list)) { if ($item) { $pinNews[$item.name] = $item } }
        }
        catch { $pinNews = @{ error = "release-check: $($_.Exception.Message)" } }

        $rows = @(foreach ($policy in Get-AutoUpdateCatalog) {
                try {
                    $row = Get-ServiceDecision -Policy $policy -State $state -PinNews $pinNews -Now $now
                    # The gate and the engine come later. An error of theirs stays until they work again.
                    if ($row.decision -ne 'ready') { $state['errors'].Remove($policy.Key) }
                    $row
                }
                catch {
                    Add-JobError $state $policy.Key $_.Exception.Message $now
                    [ordered]@{ key = $policy.Key; tier = $policy.Tier; decision = 'error'; reason = (Limit-Text $_.Exception.Message); from = ''; to = ''; digest = ''; policy = $policy; candidate = $null; byHand = $false }
                }
            })
        Write-JsonFile -Path (Get-JobStatePath) -Value $state

        # The candidate that waits for the longest time goes first.
        $done = 0
        foreach ($row in @($rows | Where-Object { $_.decision -eq 'ready' } | Sort-Object { [datetime]$state['pending'][$_.key]['pendingSince'] }, { $_.key })) {
            if ($done -ge $script:Settings.MaxPerRun) { $row.reason = 'domani: limite di servizi al giorno'; continue }
            $live = $Execute -and $row.tier -in $script:Settings.LiveTiers
            $record = $state['pending'][$row.key]
            if (-not $live -and $record['dryGo']) { $row.decision = 'would-update'; $row.reason = 'già giudicato in prova'; continue }
            try {
                $gate = Test-GateVerdict $row.candidate
                if (-not $gate.Go) { $state['errors'].Remove($row.key); $row.decision = 'wait'; $row.reason = $gate.Reason; $state['judged'] = @(@($state['judged']) + $row.digest | Select-Object -Unique); continue }
                $result = Invoke-ApprovedUpdate -Row $row -Execute:$live
            }
            catch {
                $row.decision = 'error'; $row.reason = Limit-Text $_.Exception.Message
                Add-JobError $state $row.key $_.Exception.Message $now
                # The engine can stop in the middle of a change. Then nothing else may start.
                if (@(Get-InterruptedOperation).Count) { Add-FailureNotice $state $row.key $row.key @{ exitCode = 3; error = $_.Exception.Message }; $stopped = $true; break }
                continue
            }
            $state['judged'] = @(@($state['judged']) + $row.digest | Select-Object -Unique)
            if ($result['exitCode'] -eq 1) {
                $row.decision = 'refused'; $row.reason = Limit-Text "$($result['refusedBecause'] -join '; ')$($result['error'])"
                Add-JobError $state $row.key $row.reason $now
                continue
            }
            $state['errors'].Remove($row.key)
            $done++
            if ($result['exitCode'] -eq 0) {
                if ($live) { $row.decision = 'updated'; $row.reason = "$($result['check'])"; $state['pending'].Remove($row.key) }
                else { $row.decision = 'would-update'; $row.reason = $gate.Reason; $record['dryGo'] = $true }
                continue
            }
            $row.decision = 'failed'; $row.reason = Limit-Text "$($result['updateFailure'])$($result['error'])"
            $record['failures']++
            Add-FailureNotice $state $row.key "$($row.key) $($row.from) -> $($row.to)" $result
            # Never a second service after a failure.
            $stopped = $true
            break
        }
    }

    foreach ($row in $rows) {
        $record = $state['pending'][$row.key]
        if (-not $record -or $record['stuckNotified'] -or $row.decision -in @('updated', 'would-update')) { continue }
        if (($now.Date - ([datetime]$record['pendingSince']).Date).Days -lt $script:Settings.LimitDays) { continue }
        Add-Notice $state "`u{1F4CC}" "$($row.key): la versione $($record['version']) aspetta da $($script:Settings.LimitDays) giorni e non passa i controlli da sola.`nMotivo: $($row.reason)$(if ($row.byHand) { "`nIl gate non l'ha ancora controllata. Per aggiornare a mano su ARCADE, in PowerShell:`n$(Get-ManualCommand $row)" })"
        $record['stuckNotified'] = $true
    }

    # Save before the send: a crash in the send repeats a message, and never loses one.
    $state['lastRun'] = $now.ToString('s')
    if (-not $state['firstRun']) { $state['firstRun'] = $now.ToString('s') }
    Write-JsonFile -Path (Get-JobStatePath) -Value $state
    $texts = @($state['outbox'])
    Send-Outbox -State $state -NoSend:$NoSend
    Write-JsonFile -Path (Get-JobStatePath) -Value $state

    $public = @($rows | ForEach-Object { [ordered]@{ key = $_.key; tier = $_.tier; decision = $_.decision; from = $_.from; to = $_.to; reason = $_.reason; digest = $_.digest } })
    $log = [ordered]@{ time = $now.ToString('s'); execute = [bool]$Execute; stopped = $stopped; rows = $public; notices = $texts.Count; unsent = @($state['outbox']).Count }
    Add-Content -LiteralPath (Join-Path (Get-StateDirectory) 'auto-update-log.ndjson') -Value ($log | ConvertTo-Json -Compress -Depth 5) -Encoding utf8
    # A text that cannot go out is also a fault: then Uptime Kuma must tell it.
    $log['heartbeat'] = if ($NoSend -or $log['unsent']) { 'not-sent' } else { Send-Heartbeat }
    $log['texts'] = $texts
    [pscustomobject]$log
}

function Get-AutoUpdateReport {
    # For Faginux: how long the job runs, how many candidates it judged, and each decision that is not "none".
    $state = Read-JobState
    $path = Join-Path (Get-StateDirectory) 'auto-update-log.ndjson'
    $runs = @(if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Encoding utf8 | ForEach-Object { $_ | ConvertFrom-Json } })
    [pscustomobject]@{
        FirstRun  = $state['firstRun']; LastRun = $state['lastRun']; Runs = $runs.Count; Judged = @($state['judged']).Count
        Errors    = @($state['errors'].Keys | ForEach-Object { "$_ (dal $($state['errors'][$_]['since'])): $($state['errors'][$_]['text'])" })
        Decisions = @(foreach ($run in $runs) { foreach ($row in $run.rows) { if ($row.decision -ne 'none') { [pscustomobject]@{ Time = $run.time; Service = $row.key; Decision = $row.decision; From = $row.from; To = $row.to; Reason = $row.reason } } } })
    }
}

function Set-AutoUpdateToolDirectory {
    # For a test of new binaries before their installation.
    param([Parameter(Mandatory)][string]$Path)
    $script:Settings.ToolDirectory = $Path
}

Export-ModuleMember -Function Invoke-AutoUpdateRun, Get-AutoUpdateReport, Set-AutoUpdateToolDirectory, Enter-ClaudeOpsLock
