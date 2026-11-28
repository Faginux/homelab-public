<#
.SYNOPSIS
    Point the download paths of qBittorrent to a new place.

.DESCRIPTION
    The paths are: the save paths of the Sonarr and Radarr categories, the default
    save path and the temp path.

    Dry run by default: the script only reads and prints the plan.
    With -Apply it does these steps. It stops at the first check that fails.

    1. Check that no torrent is downloading, moving, or checking.
    2. Make the new folders. qBittorrent makes the folder of a category only at its
       first download. Until then, Sonarr and Radarr show a health warning.
    3. Save the categories, the torrents and the path preferences to a backup file.
    4. Turn OFF "category_changed_tmm_enabled" and "save_path_changed_tmm_enabled".
       Without this, a change of a path moves the Automatic Torrent Management
       torrents that use it.
    5. Change ONE category first (canary): the category with the most torrents.
       Check that its torrents stay in place, are now in manual mode, and that no
       other field of the category changed.
    6. Change the other categories. Check all torrents again.
    7. Change the default save path and the temp path. Check all torrents again.
    8. Set the two preferences back to their old values.

    The PrivateTrackerA_* categories are not touched. Their torrents use the new temp
    path while they download.
    The script does not delete anything and does not move any file by itself.

    Rollback: run the script with -RestoreFrom and the backup file of the run.
    It sets the old paths again, with the same preference method. A backup file made
    before 2026-11-28 has no path preferences: then only the categories come back.
    Torrents that already finished on the new path stay there and finish their seeding.

.EXAMPLE
    .\Set-QbitCategoryPaths.ps1            # dry run, read only
    .\Set-QbitCategoryPaths.ps1 -Apply     # make the change

.EXAMPLE
    .\Set-QbitCategoryPaths.ps1 -RestoreFrom S:\docker-appdata\qbit_manage\category-backups\<file>.json -Apply
#>
[CmdletBinding()]
param(
    [string]$BaseUrl = 'http://localhost:8082',
    [string]$NewRoot = 'T:/Downloads_torrent/complete',
    [string]$NewTempPath = 'T:/Downloads_torrent/temp',
    [string[]]$Category = @('Radarr 1080p', 'Radarr 4K', 'Radarr Anime', 'Sonarr 1080p', 'Sonarr 4K', 'Sonarr anime'),
    [string]$BackupDir = 'S:\docker-appdata\qbit_manage\category-backups',
    [string]$RestoreFrom,
    [switch]$Apply
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The two preferences that make qBittorrent move torrents after a change of a path.
$moveSwitches = @('category_changed_tmm_enabled', 'save_path_changed_tmm_enabled')

function Get-QbitData {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $result = Invoke-RestMethod -Method Get -Uri "$BaseUrl/api/v2/$Path"
    # PowerShell 7 returns a JSON array as ONE object. Send the items one by one.
    if ($result -is [System.Array]) {
        foreach ($item in $result) { $item }
    }
    else {
        $result
    }
}

function Invoke-QbitPost {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][hashtable]$Body
    )
    # The qBittorrent API takes form fields, not JSON, in the request body.
    Invoke-RestMethod -Method Post -Uri "$BaseUrl/api/v2/$Path" -Body $Body | Out-Null
}

function ConvertTo-PathKey {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    ($Path -replace '\\', '/').TrimEnd('/').ToLowerInvariant()
}

function Get-TorrentSnapshot {
    [CmdletBinding()]
    param()
    Get-QbitData -Path 'torrents/info' |
        Select-Object hash, name, category, save_path, auto_tmm, state
}

function Get-CategoryObject {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)
    $all = Get-QbitData -Path 'torrents/categories'
    $property = $all.PSObject.Properties[$Name]
    if ($null -eq $property) { throw "Category '$Name' does not exist." }
    $property.Value
}

function Get-CategoryFingerprint {
    # All fields of a category except the save path, as one string.
    [CmdletBinding()]
    param([Parameter(Mandatory)]$CategoryObject)
    $CategoryObject | Select-Object -Property * -ExcludeProperty savePath | ConvertTo-Json -Compress
}

function Wait-NoMovingTorrent {
    [CmdletBinding()]
    param([int]$MaxSeconds = 20)
    $deadline = (Get-Date).AddSeconds($MaxSeconds)
    do {
        Start-Sleep -Seconds 2
        $moving = @(Get-TorrentSnapshot | Where-Object { $_.state -eq 'moving' })
    } while ($moving.Count -gt 0 -and (Get-Date) -lt $deadline)
    if ($moving.Count -gt 0) { throw "$($moving.Count) torrent(s) are still moving after $MaxSeconds s." }
}

function Assert-TorrentsInPlace {
    # Stop if a torrent is gone, moved, moves now, or is still in automatic mode.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Before,
        [Parameter(Mandatory)][string[]]$ChangedCategory,
        [Parameter(Mandatory)][string]$Step
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    $now = @(Get-TorrentSnapshot)
    foreach ($old in $Before) {
        $new = $now | Where-Object { $_.hash -eq $old.hash }
        if ($null -eq $new) { $problems.Add("Torrent '$($old.name)' is gone."); continue }
        if ((ConvertTo-PathKey $new.save_path) -ne (ConvertTo-PathKey $old.save_path)) {
            $problems.Add("Torrent '$($old.name)' moved: $($old.save_path) -> $($new.save_path)")
        }
        if ($new.state -eq 'moving') { $problems.Add("Torrent '$($old.name)' is moving.") }
        if ($old.category -in $ChangedCategory -and $new.auto_tmm) {
            $problems.Add("Torrent '$($old.name)' is still in automatic mode.")
        }
    }
    if ($problems.Count -gt 0) {
        $problems | ForEach-Object { Write-Host "  PROBLEM: $_" }
        throw "$Step failed. Stop. The two move preferences are still OFF."
    }
}

function Set-CategoryPath {
    # Change the save path of one category. Stop if a different field changed.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$SavePath
    )
    $before = Get-CategoryObject -Name $Name
    Invoke-QbitPost -Path 'torrents/editCategory' -Body @{
        category = $Name
        savePath = $SavePath
    }
    $after = Get-CategoryObject -Name $Name
    if ((Get-CategoryFingerprint $before) -ne (Get-CategoryFingerprint $after)) {
        throw "Category '$Name': a field other than savePath changed. Before: $(Get-CategoryFingerprint $before) After: $(Get-CategoryFingerprint $after). Stop. The two move preferences are still OFF."
    }
    if ((ConvertTo-PathKey $after.savePath) -ne (ConvertTo-PathKey $SavePath)) {
        throw "Category '$Name' has the path '$($after.savePath)', not '$SavePath'. Stop. The two move preferences are still OFF."
    }
}

function Set-QbitPreference {
    # Set preferences, then read them back. Stop if one did not change.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Values)
    Invoke-QbitPost -Path 'app/setPreferences' -Body @{ json = ($Values | ConvertTo-Json -Compress) }
    $now = Get-QbitData -Path 'app/preferences'
    foreach ($name in $Values.Keys) {
        $expected = $Values[$name]
        $actual = $now.$name
        $same = if ($expected -is [bool]) { [bool]$actual -eq $expected }
        else { (ConvertTo-PathKey $actual) -eq (ConvertTo-PathKey $expected) }
        if (-not $same) {
            throw "Preference '$name' is '$actual' after the change, not '$expected'. Check it by hand."
        }
    }
}

function Get-MoveSwitchValue {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Preferences)
    $values = [ordered]@{}
    foreach ($name in $moveSwitches) { $values[$name] = [bool]$Preferences.$name }
    $values
}

function Disable-MoveSwitch {
    [CmdletBinding()]
    param()
    $off = [ordered]@{}
    foreach ($name in $moveSwitches) { $off[$name] = $false }
    Set-QbitPreference -Values $off
    Write-Host 'The two move preferences are OFF.'
}

$preferences = Get-QbitData -Path 'app/preferences'
$oldSwitches = Get-MoveSwitchValue -Preferences $preferences

# --- Rollback mode -------------------------------------------------------
if ($RestoreFrom) {
    $backup = Get-Content -Raw -Path $RestoreFrom | ConvertFrom-Json
    $plan = foreach ($name in $Category) {
        [pscustomobject]@{
            Name     = $name
            Current  = (Get-CategoryObject -Name $name).savePath
            SavePath = $backup.categories.PSObject.Properties[$name].Value.savePath
        }
    }
    Write-Host 'Restore plan (current path -> saved path):'
    foreach ($item in $plan) {
        '  {0,-14} {1}  ->  {2}' -f $item.Name, $item.Current, $item.SavePath
    }
    $savedPaths = if ($backup.PSObject.Properties['paths']) { $backup.paths } else { $null }
    if ($savedPaths) {
        '  {0,-14} {1}  ->  {2}' -f 'default', $preferences.save_path, $savedPaths.save_path
        '  {0,-14} {1}  ->  {2}' -f 'temp', $preferences.temp_path, $savedPaths.temp_path
    }
    else {
        Write-Host '  This backup file has no path preferences. Only the categories come back.'
    }
    if (-not $Apply) {
        Write-Host 'Dry run: nothing was changed. Add -Apply to restore.'
        return
    }
    Disable-MoveSwitch
    foreach ($item in $plan) {
        Set-CategoryPath -Name $item.Name -SavePath $item.SavePath
        Write-Host "Category '$($item.Name)' restored."
    }
    if ($savedPaths) {
        Set-QbitPreference -Values ([ordered]@{ save_path = $savedPaths.save_path; temp_path = $savedPaths.temp_path })
        Write-Host 'Default save path and temp path restored.'
    }
    Wait-NoMovingTorrent
    Set-QbitPreference -Values $oldSwitches
    Write-Host 'Restore done. The two move preferences have their old values.'
    return
}

# --- Step 1: read the state and check it ---------------------------------
$torrents = @(Get-TorrentSnapshot)
$busy = @($torrents | Where-Object { $_.state -notmatch '^(uploading|stalledUP|queuedUP|forcedUP|pausedUP|stoppedUP)$' })
$countByName = @{}
foreach ($name in $Category) {
    $countByName[$name] = @($torrents | Where-Object { $_.category -eq $name }).Count
}
$canary = $Category | Sort-Object -Property { $countByName[$_] } -Descending -Stable | Select-Object -First 1

Write-Host "qBittorrent API $(Get-QbitData -Path 'app/webapiVersion') at $BaseUrl"
Write-Host "Torrents: $($torrents.Count). Not only seeding: $($busy.Count)."
foreach ($name in $moveSwitches) { Write-Host "$name now: $($oldSwitches[$name])" }
Write-Host ''
Write-Host 'Plan (old path -> new path):'
foreach ($name in $Category) {
    $cat = Get-CategoryObject -Name $name
    $mark = if ($name -eq $canary) { ' <- canary' } else { '' }
    '  {0,-14} {1}  ->  {2}/{0}   ({3} torrent(s)){4}' -f $name, $cat.savePath, $NewRoot, $countByName[$name], $mark
}
'  {0,-14} {1}  ->  {2}' -f 'default', $preferences.save_path, $NewRoot
'  {0,-14} {1}  ->  {2}' -f 'temp', $preferences.temp_path, $NewTempPath
Write-Host ''

if ($busy.Count -gt 0) {
    $busy | Format-Table name, state -AutoSize | Out-String | Write-Host
    throw 'A torrent is downloading, moving, or checking. Try again when all torrents only seed.'
}
if (-not $Apply) {
    Write-Host 'Dry run: nothing was changed. Add -Apply to make the change.'
    return
}

# --- Step 2: new folders -------------------------------------------------
foreach ($folder in @($NewTempPath) + @($Category | ForEach-Object { "$NewRoot/$_" })) {
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
}
Write-Host 'The new folders exist.'

# --- Step 3: backup ------------------------------------------------------
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
$backupFile = Join-Path $BackupDir "qbit-categories-backup-$stamp.json"
[pscustomobject]@{
    categories = Get-QbitData -Path 'torrents/categories'
    # Only the path keys: the full preferences can hold secrets.
    paths      = [pscustomobject]@{ save_path = $preferences.save_path; temp_path = $preferences.temp_path }
    torrents   = $torrents
} | ConvertTo-Json -Depth 6 | Set-Content -Path $backupFile -Encoding utf8
Write-Host "Backup written: $backupFile"

# --- Step 4: turn the move preferences OFF -------------------------------
Disable-MoveSwitch

# --- Step 5: canary ------------------------------------------------------
Set-CategoryPath -Name $canary -SavePath "$NewRoot/$canary"
Wait-NoMovingTorrent
Assert-TorrentsInPlace -Before $torrents -ChangedCategory @($canary) -Step "Canary '$canary'"
Write-Host "Canary '$canary' OK: torrents in place, manual mode, other fields unchanged."

# --- Step 6: the other categories ----------------------------------------
foreach ($name in $Category | Where-Object { $_ -ne $canary }) {
    Set-CategoryPath -Name $name -SavePath "$NewRoot/$name"
    Write-Host "Category '$name' changed."
}
Wait-NoMovingTorrent
Assert-TorrentsInPlace -Before $torrents -ChangedCategory $Category -Step 'Check after the categories'

# --- Step 7: default save path and temp path -----------------------------
Set-QbitPreference -Values ([ordered]@{ save_path = $NewRoot; temp_path = $NewTempPath })
Wait-NoMovingTorrent
Assert-TorrentsInPlace -Before $torrents -ChangedCategory $Category -Step 'Check after the default paths'
Write-Host "Default save path and temp path changed. All $($torrents.Count) torrents are in place."

# --- Step 8: set the move preferences back -------------------------------
Set-QbitPreference -Values $oldSwitches
Write-Host 'The two move preferences have their old values.'
Write-Host ''
Write-Host 'Final paths:'
foreach ($name in $Category) {
    '  {0,-14} {1}' -f $name, (Get-CategoryObject -Name $name).savePath
}
$final = Get-QbitData -Path 'app/preferences'
'  {0,-14} {1}' -f 'default', $final.save_path
'  {0,-14} {1}  (enabled: {2})' -f 'temp', $final.temp_path, $final.temp_path_enabled
Write-Host "Rollback data: $backupFile"
