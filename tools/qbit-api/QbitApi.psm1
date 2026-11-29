#Requires -Version 7.0
# Safe access to the WebUI API of qBittorrent on this host.
#
# The raw answers of the API have secrets: tracker addresses with a personal token, passwords,
# an API key and the public IP address. For this reason, no function gives a raw answer back.
# Each function gives only the fields that it names.
#
# The API needs no credentials from this host (LocalHostAuth=false).

Set-StrictMode -Version Latest

$script:BaseUrl = 'http://localhost:8082'
# The tests set a script block here. Then no request goes to qBittorrent.
$script:Transport = $null
# All preferences before a change, for each plan hash. They have secrets, so they stay in the
# module and are not a part of the plan object.
$script:Snapshots = @{}

# The only requests that this module can send. There is one write endpoint. Thus the module
# cannot delete, stop or add a torrent.
$script:Endpoints = @(
    'Get app/version'
    'Get app/preferences'
    'Get torrents/info'
    'Get transfer/info'
    'Get sync/maindata'
    'Post app/setPreferences'
)

# A text preference shows its value only if its name is here. Each other text stays hidden,
# also a new one of a later version. A number and a boolean always show.
$script:VisibleText = @(
    'current_interface_name', 'excluded_file_names', 'locale', 'proxy_type',
    'resume_data_storage_type', 'save_path', 'share_limits_mode', 'temp_path',
    'torrent_content_layout', 'torrent_content_remove_option', 'torrent_files_backup_dir',
    'torrent_files_finished_backup_dir', 'torrent_stop_condition'
)

# The module changes only these preferences. All of them are a boolean or a whole number.
# Not here, on purpose:
#   max_ratio*, max_seeding_time*, max_inactive_seeding_time*   the share limits. Sonarr and
#       Radarr delete a torrent that stopped at its limit, with its files. max_ratio_act can
#       also delete a torrent. (Decision of Faginux, 2026-11-29)
#   save_path, temp_path   use tools/qbit-category-paths, which stops the move of torrents
#   web_ui_*, bypass_*, proxy_*, mail_notification_*, dyndns_*   access and credentials
#   autorun_*       qBittorrent starts a program
$script:WritableNames = @(
    # Speed
    'dl_limit', 'up_limit', 'alt_dl_limit', 'alt_up_limit', 'limit_utp_rate',
    'limit_tcp_overhead', 'limit_lan_peers'
    # Schedule of the alternative speed limits
    'scheduler_enabled', 'schedule_from_hour', 'schedule_from_min', 'schedule_to_hour',
    'schedule_to_min', 'scheduler_days'
    # Queue
    'queueing_enabled', 'max_active_downloads', 'max_active_torrents', 'max_active_uploads',
    'max_active_checking_torrents', 'dont_count_slow_torrents', 'slow_torrent_dl_rate_threshold',
    'slow_torrent_ul_rate_threshold', 'slow_torrent_inactive_timer'
    # Connections
    'max_connec', 'max_connec_per_torrent', 'max_uploads', 'max_uploads_per_torrent'
    # New torrents and files
    'add_stopped_enabled', 'add_to_top_of_queue', 'preallocate_all', 'incomplete_files_ext'
)

function Set-QbitConnection {
    <#
    .SYNOPSIS
    Sets the address of the API. Only an address of this host is correct.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [scriptblock]$Transport
    )
    $uri = [uri]$BaseUrl
    if (-not $uri.IsAbsoluteUri -or $uri.Scheme -ne 'http' -or $uri.Host -notin 'localhost', '127.0.0.1' -or $uri.UserInfo) {
        throw 'The address must be http://localhost or http://127.0.0.1 with no user name.'
    }
    $script:BaseUrl = $BaseUrl.TrimEnd('/')
    $script:Transport = $Transport
}

function Invoke-QbitRequest {
    [CmdletBinding()]
    param(
        [ValidateSet('Get', 'Post')][string]$Method = 'Get',
        [Parameter(Mandatory)][string]$Path,
        [hashtable]$Body
    )
    if ("$Method $Path" -cnotin $script:Endpoints) { throw "This module does not send the request: $Method $Path" }

    if ($script:Transport) {
        $result = & $script:Transport $Method $Path $Body
    }
    else {
        $parameters = @{ Method = $Method; Uri = "$($script:BaseUrl)/api/v2/$Path"; TimeoutSec = 15 }
        if ($Body) { $parameters.Body = $Body }
        try {
            $result = Invoke-RestMethod @parameters
        }
        catch {
            # The error text can have a part of the answer. Give only the type or the status code.
            $response = $_.Exception.PSObject.Properties['Response']
            $detail = ($response -and $response.Value) ? "HTTP $([int]$response.Value.StatusCode)" : $_.Exception.GetType().Name
            throw "The request '$Method $Path' failed ($detail). Make sure that qBittorrent runs."
        }
    }
    # PowerShell 7 gives a JSON list back as one object. Send the items one by one.
    if ($result -is [array]) { foreach ($item in $result) { $item } } else { $result }
}

function Get-QbitValue {
    # A field that is not in the answer gives $null and no error.
    param($Object, [string]$Name)
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { $Object.$Name }
}

function Protect-QbitText {
    <#
    .SYNOPSIS
    Makes a text safe to show: no control character, no link and no long code.
    .NOTES
    A torrent name comes from the internet. It is data, not an instruction.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text)
    $clean = "$Text" -replace '\p{C}', ' '
    $clean = $clean -replace '(?i)(magnet:|\b[a-z][a-z0-9+.-]*://)\S+', '[link hidden]'
    return $clean -replace '(?i)[0-9a-f]{32,}', '[code hidden]'
}

function Get-QbitTrackerDomain {
    <#
    .SYNOPSIS
    Gives the last two labels of the host of a tracker address. The path and the query can have
    a personal token, and a first label can have one too.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Url)
    if (-not $Url) { return '' }
    $uri = $null
    if (-not [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri) -or -not $uri.Host) { return '(unreadable)' }
    if ($uri.HostNameType -ne [UriHostNameType]::Dns) { return '(IP address)' }
    $labels = @($uri.Host -split '\.' | Where-Object { $_ })
    return Protect-QbitText (($labels | Select-Object -Last 2) -join '.')
}

function Get-QbitTorrent {
    <#
    .SYNOPSIS
    Gives the torrents with safe fields only.
    #>
    [CmdletBinding()]
    param(
        # Wildcards are correct in each filter.
        [string]$State,
        [string]$Category,
        [string]$Name
    )
    foreach ($torrent in @(Invoke-QbitRequest -Path 'torrents/info')) {
        if ($null -eq $torrent) { continue }
        if ($State -and $torrent.state -notlike $State) { continue }
        if ($Category -and $torrent.category -notlike $Category) { continue }
        if ($Name -and $torrent.name -notlike "*$Name*") { continue }
        $added = [long]$torrent.added_on
        [pscustomobject]@{
            Name        = Protect-QbitText $torrent.name
            State       = Protect-QbitText $torrent.state
            Percent     = [int][math]::Floor([double]$torrent.progress * 100)
            Ratio       = [math]::Round([double]$torrent.ratio, 2)
            SeedHours   = [math]::Round([double]$torrent.seeding_time / 3600, 1)
            SizeGB      = [math]::Round([double]$torrent.size / 1GB, 2)
            DownKiBs    = [long][math]::Round([double]$torrent.dlspeed / 1KB)
            UpKiBs      = [long][math]::Round([double]$torrent.upspeed / 1KB)
            Category    = Protect-QbitText $torrent.category
            Tags        = Protect-QbitText $torrent.tags
            Tracker     = Get-QbitTrackerDomain $torrent.tracker
            Added       = ($added -gt 0) ? [DateTimeOffset]::FromUnixTimeSeconds($added).LocalDateTime : $null
        }
    }
}

function Get-QbitStatus {
    <#
    .SYNOPSIS
    Gives the version, the speed, the free space and a count of the torrents for each state.
    #>
    [CmdletBinding()]
    param()
    $version = Invoke-QbitRequest -Path 'app/version'
    # transfer/info and sync/maindata also have the public IP address and the full torrent list.
    # Take the named fields only.
    $transfer = Invoke-QbitRequest -Path 'transfer/info'
    $server = Get-QbitValue (Invoke-QbitRequest -Path 'sync/maindata') 'server_state'
    $freeBytes = Get-QbitValue $server 'free_space_on_disk'
    $torrents = @(Get-QbitTorrent)
    [pscustomobject]@{
        Version         = Protect-QbitText $version
        Connection      = Protect-QbitText $transfer.connection_status
        DownKiBs        = [math]::Round([double]$transfer.dl_info_speed / 1KB)
        UpKiBs          = [math]::Round([double]$transfer.up_info_speed / 1KB)
        DownLimitKiBs   = [math]::Round([double]$transfer.dl_rate_limit / 1KB)
        UpLimitKiBs     = [math]::Round([double]$transfer.up_rate_limit / 1KB)
        FreeSpaceGB     = ($null -ne $freeBytes) ? [math]::Round([double]$freeBytes / 1GB, 1) : $null
        TorrentCount    = $torrents.Count
        States          = @($torrents | Group-Object State | Sort-Object Name | ForEach-Object { [pscustomobject]@{ State = $_.Name; Count = $_.Count } })
        Problems        = @($torrents | Where-Object { $_.State -in 'error', 'missingFiles' } | Select-Object Name, State, Category, Tracker)
    }
}

function Test-QbitScalar {
    param($Value)
    return $Value -is [bool] -or $Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]
}

function Get-QbitSetting {
    <#
    .SYNOPSIS
    Gives the preferences. A text that is not in the visible list stays hidden.
    #>
    [CmdletBinding()]
    param([string]$Name = '*')
    $preferences = Invoke-QbitRequest -Path 'app/preferences'
    foreach ($property in $preferences.PSObject.Properties | Sort-Object Name) {
        if ($property.Name -notlike $Name) { continue }
        $value = $property.Value
        $shown = if (Test-QbitScalar $value) { $value }
        elseif ($property.Name -cin $script:VisibleText) { Protect-QbitText "$value" }
        elseif ($null -eq $value -or "$value" -eq '') { '(hidden: empty)' }
        else { '(hidden: set)' }
        [pscustomobject]@{
            Name     = $property.Name
            Value    = $shown
            Writable = $property.Name -cin $script:WritableNames
        }
    }
}

function Test-QbitSameValue {
    param($Left, $Right)
    if ($Left -is [bool] -or $Right -is [bool]) { return $Left -is [bool] -and $Right -is [bool] -and $Left -eq $Right }
    return [double]$Left -eq [double]$Right
}

function Get-QbitPlanHash {
    param($Rows)
    $text = ($Rows | ForEach-Object { "$($_.Name)|$($_.Old)|$($_.New)" }) -join "`n"
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text)))
}

function New-QbitChangePlan {
    <#
    .SYNOPSIS
    Examines a change against the live preferences. It writes nothing. It throws if a part of
    the change is not permitted.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Change)
    if (-not $Change.Count) { throw 'The change is empty.' }
    $preferences = Invoke-QbitRequest -Path 'app/preferences'
    $rows = foreach ($key in $Change.Keys | Sort-Object) {
        if ($key -cnotin $script:WritableNames) { throw "The preference '$key' is not in the list of writable preferences." }
        if (-not $preferences.PSObject.Properties[$key]) { throw "qBittorrent has no preference '$key'." }
        $old = $preferences.$key
        $new = $Change[$key]
        if (-not (Test-QbitScalar $old) -or -not (Test-QbitScalar $new) -or ($old -is [bool]) -ne ($new -is [bool])) {
            throw "The preference '$key' needs a $(($old -is [bool]) ? 'boolean' : 'number')."
        }
        if ($new -isnot [bool]) {
            if ([double]$new -ne [math]::Truncate([double]$new)) { throw "The preference '$key' needs a whole number." }
            $new = [long]$new
        }
        if (-not (Test-QbitSameValue $old $new)) { [pscustomobject]@{ Name = $key; Old = $old; New = $new } }
    }
    $rows = @($rows)
    if (-not $rows.Count) { throw 'Each value of the change is equal to the live value. There is nothing to do.' }

    $hash = Get-QbitPlanHash $rows
    $script:Snapshots[$hash] = $preferences
    [pscustomobject]@{
        Rows = $rows
        Hash = $hash
    }
}

function Send-QbitPreference {
    param([System.Collections.IDictionary]$Values)
    # The API takes a form field with the name "json".
    Invoke-QbitRequest -Method Post -Path 'app/setPreferences' -Body @{ json = ($Values | ConvertTo-Json -Compress) } | Out-Null
}

function Invoke-QbitChangePlan {
    <#
    .SYNOPSIS
    Writes a plan: backup, write, read back. If a planned value is not correct, it writes the old
    values again.
    .OUTPUTS
    ExitCode 0: done. 1: failed, and the old values are back. 2: examine by hand.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)][string]$BackupDirectory
    )
    # Only a plan of New-QbitChangePlan is correct. Its rows passed each check there.
    if (-not $script:Snapshots.ContainsKey($Plan.Hash) -or (Get-QbitPlanHash $Plan.Rows) -cne $Plan.Hash) {
        throw 'This is not a plan of New-QbitChangePlan, or its rows changed.'
    }
    $before = $script:Snapshots[$Plan.Hash]
    $oldValues = [ordered]@{}
    $newValues = [ordered]@{}
    foreach ($row in $Plan.Rows) { $oldValues[$row.Name] = $row.Old; $newValues[$row.Name] = $row.New }

    # The backup has the planned preferences only. All of them are a number or a boolean, so the
    # backup has no secret.
    $null = New-Item -ItemType Directory -Force -Path $BackupDirectory
    $backupPath = Join-Path $BackupDirectory "qbit-settings-$(Get-Date -Format 'yyyyMMdd-HHmmss-fff').json"
    [ordered]@{ created = (Get-Date -Format 'o'); values = $oldValues } |
        ConvertTo-Json | Set-Content -LiteralPath $backupPath -Encoding utf8

    $messages = [Collections.Generic.List[string]]::new()
    $messages.Add("Backup: $backupPath")
    try {
        Send-QbitPreference -Values $newValues
        $after = Invoke-QbitRequest -Path 'app/preferences'
        $wrong = @($Plan.Rows | Where-Object { -not (Test-QbitSameValue (Get-QbitValue $after $_.Name) $_.New) } | ForEach-Object Name)
        if ($wrong.Count) { throw "These preferences do not have the new value: $($wrong -join ', ')" }
    }
    catch {
        $messages.Add("The write failed: $($_.Exception.Message)")
        try {
            Send-QbitPreference -Values $oldValues
            $restored = Invoke-QbitRequest -Path 'app/preferences'
            $left = @($Plan.Rows | Where-Object { -not (Test-QbitSameValue (Get-QbitValue $restored $_.Name) $_.Old) } | ForEach-Object Name)
            if (-not $left.Count) {
                $messages.Add('The old values are back.')
                return [pscustomobject]@{ ExitCode = 1; Messages = $messages; BackupPath = $backupPath }
            }
            $messages.Add("These preferences do not have the old value: $($left -join ', '). Examine them by hand.")
        }
        catch {
            $messages.Add("The restore failed: $($_.Exception.Message) Examine qBittorrent by hand.")
        }
        return [pscustomobject]@{ ExitCode = 2; Messages = $messages; BackupPath = $backupPath }
    }

    # A different preference must not change. Give only the names: a value can be a secret.
    $other = @(
        foreach ($property in $before.PSObject.Properties) {
            if ($newValues.Contains($property.Name)) { continue }
            $was = ConvertTo-Json -InputObject $property.Value -Depth 10 -Compress
            $is = ConvertTo-Json -InputObject (Get-QbitValue $after $property.Name) -Depth 10 -Compress
            if ($was -cne $is) { $property.Name }
        }
    )
    $messages.Add("Changed and read back: $($newValues.Keys -join ', ')")
    if ($other.Count) {
        $messages.Add("Also changed, and not in the plan: $($other -join ', '). Examine them by hand.")
        return [pscustomobject]@{ ExitCode = 2; Messages = $messages; BackupPath = $backupPath }
    }
    return [pscustomobject]@{ ExitCode = 0; Messages = $messages; BackupPath = $backupPath }
}

function Format-QbitTable {
    <#
    .SYNOPSIS
    Gives the rows as a text table with all columns.
    .NOTES
    With no -Property, Format-Table shows the first ten properties only.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Rows)
    ($Rows | Format-Table -Property * -AutoSize | Out-String -Width 250).TrimEnd()
}

# Invoke-QbitRequest is not here: it gives a raw answer.
Export-ModuleMember -Function Set-QbitConnection, Protect-QbitText, Get-QbitTrackerDomain,
Get-QbitTorrent, Get-QbitStatus, Get-QbitSetting, New-QbitChangePlan, Invoke-QbitChangePlan, Format-QbitTable
