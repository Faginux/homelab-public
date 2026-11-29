#Requires -Version 7.0
<#
.SYNOPSIS
Offline tests of the tool qbit-api. A fake transport answers each request. No test talks to
qBittorrent.

.DESCRIPTION
All values are synthetic. Each secret field has a canary text. A test fails if a canary is in
an output.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'QbitApi.psm1') -Force

$script:Results = [Collections.Generic.List[object]]::new()
function Add-Result {
    param([string]$Group, [string]$Name, [bool]$Ok)
    $script:Results.Add([pscustomobject]@{ Ok = $Ok; Group = $Group; Name = $Name })
}
function Test-Throw {
    param([scriptblock]$Action, [string]$Pattern)
    try { $null = & $Action; return $false }
    catch { return $_.Exception.Message -match $Pattern }
}

$canary = 'CANARY'
# Built at run time. A literal of this form looks like a key to the secret scanner.
$longCode = 'abcdef0123456789' * 2

# --- The fake qBittorrent -----------------------------------------------------
$fake = @{
    Calls       = [Collections.Generic.List[object]]::new()
    Preferences = $null
    # Names that the fake does not change at a write.
    Ignore      = @()
    # A preference that changes alone at the first write.
    SideEffect  = $null
    FailPost    = 0
}
function Reset-Fake {
    $fake.Calls.Clear()
    $fake.Ignore = @()
    $fake.SideEffect = $null
    $fake.FailPost = 0
    $fake.Preferences = [ordered]@{
        max_active_downloads              = 3L
        max_active_torrents               = 5L
        dl_limit                          = 0L
        queueing_enabled                  = $true
        max_ratio_enabled                 = $false
        max_ratio                         = 2.0
        max_ratio_act                     = 0L
        listen_port                       = 6881L
        save_path                         = 'T:/Downloads_torrent/complete'
        web_ui_username                   = "$canary-user"
        web_ui_api_key                    = "$canary-key"
        proxy_password                    = "$canary-proxy"
        mail_notification_password        = ''
        autorun_program                   = "$canary-program"
        add_trackers                      = "https://tracker.example.org/$canary/announce"
        announce_ip                       = "$canary-ip"
        new_field_of_a_later_version      = "$canary-new"
        scan_dirs                         = [pscustomobject]@{ "$canary-dir" = 1 }
        excluded_file_names               = '*.exe'
    }
}
$torrents = @(
    [pscustomobject]@{
        name = "Film.2020`e[31m https://x.example.org/$canary $longCode"; state = 'stalledUP'; progress = 1.0; ratio = 1.234
        seeding_time = 7200; size = 2GB; dlspeed = 0; upspeed = 2048; category = 'Radarr 4K'; tags = 'a'
        tracker = "https://$canary$longCode.tracker.example.org/a/$canary$longCode/announce?passkey=$canary"
        magnet_uri = "magnet:?xt=urn:btih:1&tr=$canary"; comment = "$canary-comment"; added_on = 1700000000
    }
    [pscustomobject]@{
        name = 'Broken'; state = 'missingFiles'; progress = 0.5; ratio = 0; seeding_time = 0; size = 1GB
        dlspeed = 0; upspeed = 0; category = ''; tags = ''; tracker = ''; magnet_uri = "magnet:?tr=$canary"
        comment = ''; added_on = 0
    }
)
$transport = {
    param($Method, $Path, $Body)
    $fake.Calls.Add([pscustomobject]@{ Method = $Method; Path = $Path; Body = $Body })
    switch ($Path) {
        'app/version' { 'v5.3.0' }
        'app/preferences' { [pscustomobject]$fake.Preferences }
        'torrents/info' { $torrents }
        'transfer/info' { [pscustomobject]@{ connection_status = 'connected'; dl_info_speed = 1024; up_info_speed = 2048; dl_rate_limit = 0; up_rate_limit = 0; last_external_address_v4 = "$canary-public-ip" } }
        'sync/maindata' { [pscustomobject]@{ server_state = [pscustomobject]@{ free_space_on_disk = 500GB; last_external_address_v4 = "$canary-public-ip" }; torrents = [pscustomobject]@{ x = "$canary-all" } } }
        'app/setPreferences' {
            if ($fake.FailPost -gt 0) { $fake.FailPost--; throw 'synthetic failure of the write' }
            $values = $Body.json | ConvertFrom-Json -AsHashtable
            foreach ($key in $values.Keys) { if ($key -notin $fake.Ignore) { $fake.Preferences[$key] = $values[$key] } }
            if ($fake.SideEffect) { $fake.Preferences[$fake.SideEffect] = 999L }
        }
    }
}
Reset-Fake
Set-QbitConnection -BaseUrl 'http://localhost:8082' -Transport $transport
function Get-PostCount { @($fake.Calls | Where-Object Method -EQ 'Post').Count }
# Invoke-QbitRequest is private. The tests call it in the scope of the module.
$module = Get-Module QbitApi
Add-Result 'module' 'the raw request is not exported' (-not $module.ExportedFunctions.ContainsKey('Invoke-QbitRequest'))

# --- Address and endpoints ----------------------------------------------------
foreach ($url in 'http://example.org:8082', 'https://localhost:8082', 'http://user:x@localhost:8082', 'http://localhost.example.org', 'localhost:8082') {
    Add-Result 'address: refused' $url (Test-Throw { Set-QbitConnection -BaseUrl $url -Transport $transport } 'address must be')
}
foreach ($request in 'Post torrents/delete', 'Post torrents/stop', 'Post torrents/add', 'Post app/shutdown', 'Get torrents/delete', 'Post app/preferences') {
    $method, $path = $request -split ' '
    Add-Result 'endpoint: refused' $request (Test-Throw { & $module { param($m, $p) Invoke-QbitRequest -Method $m -Path $p } $method $path } 'does not send')
}
Add-Result 'endpoint: refused' 'no refused request reached the transport' ($fake.Calls.Count -eq 0)

# --- Safe output ----------------------------------------------------------------
$list = @(Get-QbitTorrent)
$listText = ($list | Format-List * | Out-String -Width 500) + ($list | ConvertTo-Json -Depth 5)
Add-Result 'list' 'two torrents' ($list.Count -eq 2)
$header = (Format-QbitTable $list) -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1
$missing = @($list[0].PSObject.Properties.Name | Where-Object { $header -notmatch "\b$_\b" })
Add-Result 'list' 'the table shows each column' ($missing.Count -eq 0 -and @($list[0].PSObject.Properties).Count -gt 10)
Add-Result 'list' 'no canary and no token' ($listText -notmatch "$canary|$longCode")
Add-Result 'list' 'no escape character in a name' ($list[0].Name -notmatch '\p{C}')
Add-Result 'list' 'only the tracker domain' ($list[0].Tracker -ceq 'example.org')
Add-Result 'list' 'state filter' (@(Get-QbitTorrent -State 'missing*').Count -eq 1)
Add-Result 'list' 'name filter' (@(Get-QbitTorrent -Name 'film').Count -eq 1)
Add-Result 'list' 'category filter' (@(Get-QbitTorrent -Category 'Radarr*').Count -eq 1)

foreach ($case in @(
        @{ Url = ''; Expect = '' }, @{ Url = 'udp://tracker.opentrackr.org:1337/announce'; Expect = 'opentrackr.org' }
        @{ Url = "http://10.0.0.1/$canary"; Expect = '(IP address)' }, @{ Url = "not a url $canary"; Expect = '(unreadable)' }
        @{ Url = "http://$longCode.example/announce"; Expect = '[code hidden].example' }
    )) {
    Add-Result 'tracker domain' "expect '$($case.Expect)'" ((Get-QbitTrackerDomain $case.Url) -ceq $case.Expect)
}

$status = Get-QbitStatus
$statusText = ($status | Format-List * | Out-String -Width 500) + ($status | ConvertTo-Json -Depth 5)
Add-Result 'status' 'no canary, also no public IP' ($statusText -notmatch "$canary|$longCode")
Add-Result 'status' 'free space and count' ($status.FreeSpaceGB -eq 500 -and $status.TorrentCount -eq 2)
Add-Result 'status' 'one torrent with a problem' (@($status.Problems).Count -eq 1)

$settings = @(Get-QbitSetting)
$settingText = ($settings | Format-List * | Out-String -Width 500) + ($settings | ConvertTo-Json -Depth 5)
$byName = @{}
foreach ($entry in $settings) { $byName[$entry.Name] = $entry }
Add-Result 'settings' 'no canary' ($settingText -notmatch $canary)
Add-Result 'settings' 'a number shows' ($byName.listen_port.Value -eq 6881)
Add-Result 'settings' 'a visible text shows' ($byName.save_path.Value -ceq 'T:/Downloads_torrent/complete')
Add-Result 'settings' 'an unknown new text stays hidden' ($byName.new_field_of_a_later_version.Value -ceq '(hidden: set)')
Add-Result 'settings' 'an empty hidden text' ($byName.mail_notification_password.Value -ceq '(hidden: empty)')
Add-Result 'settings' 'a structure stays hidden' ($byName.scan_dirs.Value -ceq '(hidden: set)')
Add-Result 'settings' 'writable flag' ($byName.max_active_downloads.Writable -and -not $byName.save_path.Writable -and -not $byName.max_ratio_act.Writable -and -not $byName.max_ratio.Writable)
Add-Result 'settings' 'wildcard' (@(Get-QbitSetting -Name 'max_*').Count -eq 5)
Add-Result 'settings' 'reads send no write' ((Get-PostCount) -eq 0)

# --- Refused changes ------------------------------------------------------------
foreach ($case in @(
        @{ Change = @{ autorun_program = 'calc.exe' }; Why = 'not in the list' }
        @{ Change = @{ autorun_enabled = $true }; Why = 'not in the list' }
        @{ Change = @{ web_ui_username = 'x' }; Why = 'not in the list' }
        @{ Change = @{ bypass_local_auth = $false }; Why = 'not in the list' }
        @{ Change = @{ max_ratio_act = 3 }; Why = 'not in the list' }
        @{ Change = @{ max_ratio = 1 }; Why = 'not in the list' }
        @{ Change = @{ max_ratio_enabled = $true }; Why = 'not in the list' }
        @{ Change = @{ max_seeding_time = 60 }; Why = 'not in the list' }
        @{ Change = @{ max_seeding_time_enabled = $true }; Why = 'not in the list' }
        @{ Change = @{ max_inactive_seeding_time = 60 }; Why = 'not in the list' }
        @{ Change = @{ max_inactive_seeding_time_enabled = $true }; Why = 'not in the list' }
        @{ Change = @{ save_path = 'C:/x' }; Why = 'not in the list' }
        @{ Change = @{ MAX_ACTIVE_DOWNLOADS = 4 }; Why = 'not in the list' }
        @{ Change = @{ max_active_downloads = 4; proxy_password = 'x' }; Why = 'not in the list' }
        @{ Change = @{ alt_up_limit = 4 }; Why = 'has no preference' }
        @{ Change = @{ max_active_downloads = '4' }; Why = 'needs a number' }
        @{ Change = @{ max_active_downloads = $true }; Why = 'needs a number' }
        @{ Change = @{ queueing_enabled = 1 }; Why = 'needs a boolean' }
        @{ Change = @{ max_active_downloads = $null }; Why = 'needs a number' }
        @{ Change = @{ max_active_downloads = 2.5 }; Why = 'whole number' }
        @{ Change = @{ max_active_downloads = 3 }; Why = 'nothing to do' }
        @{ Change = @{}; Why = 'empty' }
    )) {
    Reset-Fake
    $label = ($case.Change.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' '
    $stopped = Test-Throw { New-QbitChangePlan -Change $case.Change } $case.Why
    Add-Result 'plan: refused' "$label ($($case.Why))" ($stopped -and (Get-PostCount) -eq 0)
}

# --- A good plan ----------------------------------------------------------------
Reset-Fake
$plan = New-QbitChangePlan -Change @{ max_active_downloads = 4; max_active_torrents = 5 }
Add-Result 'plan' 'only the real change is a row' (@($plan.Rows).Count -eq 1 -and $plan.Rows[0].Old -eq 3 -and $plan.Rows[0].New -eq 4)
Add-Result 'plan' 'a plan sends no write' ((Get-PostCount) -eq 0)
Add-Result 'plan' 'the plan object has no secret' (($plan | ConvertTo-Json -Depth 10) -notmatch $canary)
# A temporary folder for each test that can write a backup, also if the module is broken.
$folder = Join-Path ([IO.Path]::GetTempPath()) "qbit-api-test-$([guid]::NewGuid())"
$forged = [pscustomobject]@{ Rows = @([pscustomobject]@{ Name = 'autorun_program'; Old = ''; New = 'calc.exe' }); Hash = $plan.Hash }
Add-Result 'apply' 'a plan with changed rows is refused' ((Test-Throw { Invoke-QbitChangePlan -Plan $forged -BackupDirectory $folder } 'not a plan') -and (Get-PostCount) -eq 0)
$forged.Hash = 'F' * 64
Add-Result 'apply' 'a plan with an unknown hash is refused' ((Test-Throw { Invoke-QbitChangePlan -Plan $forged -BackupDirectory $folder } 'not a plan') -and (Get-PostCount) -eq 0)
Add-Result 'plan' 'the same plan has the same hash' ($plan.Hash -ceq (New-QbitChangePlan -Change @{ max_active_downloads = 4 }).Hash)
$fake.Preferences.max_active_downloads = 2L
Add-Result 'plan' 'a different live value gives a different hash' ($plan.Hash -cne (New-QbitChangePlan -Change @{ max_active_downloads = 4 }).Hash)
Reset-Fake
$whole = (New-QbitChangePlan -Change @{ max_active_downloads = [double]4 }).Rows[0].New
Add-Result 'plan' 'a whole number with a decimal point becomes a whole number' ($whole -is [long] -and $whole -eq 4)

try {
    Reset-Fake
    $plan = New-QbitChangePlan -Change @{ max_active_downloads = 4; queueing_enabled = $false }
    $result = Invoke-QbitChangePlan -Plan $plan -BackupDirectory $folder
    $post = @($fake.Calls | Where-Object Method -EQ 'Post')
    $sent = $post[0].Body.json | ConvertFrom-Json -AsHashtable
    Add-Result 'apply' 'exit 0 and one write' ($result.ExitCode -eq 0 -and $post.Count -eq 1)
    Add-Result 'apply' 'the write has the planned names only' ((($sent.Keys | Sort-Object) -join ',') -ceq 'max_active_downloads,queueing_enabled')
    $backupText = Get-Content -LiteralPath $result.BackupPath -Raw
    $backup = $backupText | ConvertFrom-Json -AsHashtable
    Add-Result 'apply' 'the backup has the old values and no canary' ($backup['values']['max_active_downloads'] -eq 3 -and $backup['values']['queueing_enabled'] -eq $true -and $backup['values'].Count -eq 2 -and $backupText -notmatch $canary)
    Add-Result 'apply' 'no canary in the messages' (($result.Messages -join "`n") -notmatch $canary)
    $undo = New-QbitChangePlan -Change $backup['values']
    Add-Result 'restore' 'the backup gives the reverse plan' (@($undo.Rows).Count -eq 2)

    Reset-Fake
    $fake.Ignore = @('queueing_enabled')
    $plan = New-QbitChangePlan -Change @{ max_active_downloads = 4; queueing_enabled = $false }
    # The ignored preference keeps its old value, so the restore is complete.
    $result = Invoke-QbitChangePlan -Plan $plan -BackupDirectory $folder
    Add-Result 'apply' 'a value that does not change gives exit 1 and a restore' ($result.ExitCode -eq 1 -and $fake.Preferences.max_active_downloads -eq 3)

    Reset-Fake
    $fake.FailPost = 2
    $plan = New-QbitChangePlan -Change @{ max_active_downloads = 4 }
    $result = Invoke-QbitChangePlan -Plan $plan -BackupDirectory $folder
    Add-Result 'apply' 'a failed write and a failed restore give exit 2' ($result.ExitCode -eq 2)

    Reset-Fake
    $fake.SideEffect = 'listen_port'
    $plan = New-QbitChangePlan -Change @{ max_active_downloads = 4 }
    $result = Invoke-QbitChangePlan -Plan $plan -BackupDirectory $folder
    Add-Result 'apply' 'a different change gives exit 2 with the name' ($result.ExitCode -eq 2 -and ($result.Messages -join ' ') -match 'listen_port')
}
finally {
    if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force }
}

# --- The command line -------------------------------------------------------------
$script = Join-Path $PSScriptRoot 'Invoke-Qbit.ps1'
$output = & pwsh -NoProfile -File $script -Action Status -BaseUrl 'http://example.org' | Out-String
Add-Result 'command line' 'an address of a different host gives exit 3' ($LASTEXITCODE -eq 3 -and $output -match 'nothing was written')
# Port 9 of this host has no service. Thus this test does not talk to qBittorrent.
$output = & pwsh -NoProfile -File $script -Action Set -BaseUrl 'http://localhost:9' | Out-String
Add-Result 'command line' 'Set with no file gives exit 3' ($LASTEXITCODE -eq 3 -and $output -match 'ChangeFile')
$output = & pwsh -NoProfile -File $script -Action Status -BaseUrl 'http://localhost:9' | Out-String
Add-Result 'command line' 'no service gives exit 3 with a short message' ($LASTEXITCODE -eq 3 -and $output -match 'Make sure that qBittorrent runs')

$script:Results | Format-Table -AutoSize | Out-String -Width 200
$failed = @($script:Results | Where-Object { -not $_.Ok })
"Tests: $($script:Results.Count). Failed: $($failed.Count)."
exit ($failed.Count ? 1 : 0)
