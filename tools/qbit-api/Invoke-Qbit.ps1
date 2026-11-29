#Requires -Version 7.0
<#
.SYNOPSIS
Reads the state of qBittorrent, and reads and changes some of its settings.

.DESCRIPTION
  -Action Status     version, speed, free space and the torrents for each state
  -Action List       the torrents, with filters
  -Action Settings   the preferences. -Name is a wildcard
  -Action Set        a change of preferences. The default is a dry run

For a change, write a JSON file such as {"max_active_downloads": 5}. Give it with -ChangeFile.
The dry run shows the old and the new values and a plan hash. To write, add -Apply and -PlanHash
with that hash. If a live value changed, the hash is different and the script writes nothing.

To undo a change, give the backup file with -RestoreFrom in place of -ChangeFile. It uses the
same dry run and hash.

Exit codes: 0 done or dry run. 1 failed, and the old values are back. 2 examine by hand.
3 refused or not possible, and nothing was written.

.EXAMPLE
pwsh -NoProfile -File Invoke-Qbit.ps1 -Action List -State 'stopped*' -Limit 20

.EXAMPLE
pwsh -NoProfile -File Invoke-Qbit.ps1 -Action Set -ChangeFile change.json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Status', 'List', 'Settings', 'Set')]
    [string]$Action,

    # List: a part of the torrent name. Settings: a wildcard for the preference name.
    [string]$Name,

    [string]$State,

    [string]$Category,

    [ValidateSet('Added', 'Name', 'Ratio', 'SeedHours', 'SizeGB', 'UpKiBs', 'DownKiBs')]
    [string]$SortBy = 'Added',

    # List: the maximum number of rows. 0 gives all rows.
    [ValidateRange(0, 100000)]
    [int]$Limit = 50,

    [string]$ChangeFile,

    [string]$RestoreFrom,

    [switch]$Apply,

    [string]$PlanHash,

    [string]$BackupDirectory = 'S:\docker-appdata\qbit-api\backups',

    [string]$BaseUrl = 'http://localhost:8082'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
Import-Module (Join-Path $PSScriptRoot 'QbitApi.psm1') -Force

# Format-Table drops the last columns if a text is too long.
function Limit-QbitText {
    param([string]$Text, [int]$Length = 70)
    if ($Text.Length -le $Length) { return $Text }
    return $Text.Substring(0, $Length - 3) + '...'
}

# True from the first write request. After that, an error does not mean "nothing was written".
$writeStarted = $false

try {
    Set-QbitConnection -BaseUrl $BaseUrl

    switch ($Action) {
        'Status' {
            $status = Get-QbitStatus
            ($status | Select-Object -Property * -ExcludeProperty States, Problems | Format-List | Out-String).Trim()
            if ($status.States.Count) { Format-QbitTable $status.States }
            if ($status.Problems.Count) {
                'Torrents with a problem:'
                Format-QbitTable $status.Problems
            }
        }
        'List' {
            $all = @(Get-QbitTorrent -State $State -Category $Category -Name $Name |
                    Sort-Object -Property $SortBy -Descending:($SortBy -ne 'Name'))
            $shown = @(if ($Limit -gt 0) { $all | Select-Object -First $Limit } else { $all })
            foreach ($torrent in $shown) { $torrent.Name = Limit-QbitText $torrent.Name }
            if ($shown.Count) { Format-QbitTable $shown }
            "Torrents shown: $($shown.Count) of $($all.Count)."
        }
        'Settings' {
            $settings = @(Get-QbitSetting -Name ($Name ? $Name : '*'))
            # The value goes last: a long value must not drop a column.
            if ($settings.Count) { Format-QbitTable ($settings | Select-Object Name, Writable, Value) }
            "Preferences shown: $($settings.Count)."
        }
        'Set' {
            if ([bool]$ChangeFile -eq [bool]$RestoreFrom) { throw 'Give -ChangeFile or -RestoreFrom, one of the two.' }
            $path = $ChangeFile ? $ChangeFile : $RestoreFrom
            $text = Get-Content -LiteralPath $path -Raw
            # The error of the JSON parser can show a part of the file. Do not show it.
            try { $content = $text | ConvertFrom-Json -AsHashtable } catch { throw 'The file is not correct JSON.' }
            if ($content -isnot [System.Collections.IDictionary]) { throw 'The file has no list of preferences and values.' }
            $change = $RestoreFrom ? $content['values'] : $content
            if ($change -isnot [System.Collections.IDictionary]) { throw 'The file has no list of preferences and values.' }

            $plan = New-QbitChangePlan -Change $change
            Format-QbitTable $plan.Rows
            "Plan hash: $($plan.Hash)"

            if (-not $Apply) {
                'Dry run: nothing was changed. To write, add -Apply -PlanHash with the hash above.'
                exit 0
            }
            if ($PlanHash -ne $plan.Hash) { throw 'The plan hash is not equal to the hash of this plan. Do a new dry run.' }
            $writeStarted = $true
            $result = Invoke-QbitChangePlan -Plan $plan -BackupDirectory $BackupDirectory
            $result.Messages
            exit $result.ExitCode
        }
    }
    exit 0
}
catch {
    if ($writeStarted) {
        "ERROR after the start of the write: $($_.Exception.Message) Examine qBittorrent by hand."
        exit 2
    }
    "STOPPED, nothing was written: $($_.Exception.Message)"
    exit 3
}
