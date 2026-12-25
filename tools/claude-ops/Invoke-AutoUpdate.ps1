#Requires -Version 7
<#
.SYNOPSIS
    Daily job: judge each service of the claude-ops catalog and update the ones that pass.

.DESCRIPTION
    The rules are in AutoUpdate.psm1 and in PLANS/PLAN-AUTO-UPDATE.md. Without -Execute, the job
    changes no container, no image and no compose file. It writes its own state and log in
    %LOCALAPPDATA%\claude-ops\state, and it can send a message about an error that stays.
    With -Execute, it updates only the tiers that Faginux opened (LiveTiers in AutoUpdate.psm1).

    Exit codes: 0 = the run came to its end (also after a failed update: the message tells it),
    1 = the run did not come to its end. Then Uptime Kuma gets no heartbeat.

.EXAMPLE
    .\Invoke-AutoUpdate.ps1 -NoSend

.EXAMPLE
    .\Invoke-AutoUpdate.ps1 -Report
#>
[CmdletBinding()]
param(
    [switch]$Execute,

    # No Telegram and no heartbeat. The texts stay in the state for the next run.
    [switch]$NoSend,

    # Print the history of the decisions and stop.
    [switch]$Report,

    # Folder of release-check and komodo-gate on the-grid, for a test of new binaries.
    [string]$ToolDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$lock = $null
try {
    Import-Module (Join-Path $PSScriptRoot 'AutoUpdate.psm1') -Force
    if ($Report) {
        $history = Get-AutoUpdateReport
        $history | Select-Object FirstRun, LastRun, Runs, Judged, Errors | Format-List
        $history.Decisions | Format-Table -AutoSize -Wrap
        exit 0
    }
    if ($ToolDirectory) { Set-AutoUpdateToolDirectory $ToolDirectory }
    $lock = Enter-ClaudeOpsLock
    if (-not $lock) { throw 'Another claude-ops action is running.' }
    Invoke-AutoUpdateRun -Execute:$Execute -NoSend:$NoSend | ConvertTo-Json -Depth 6
    exit 0
}
catch {
    [Console]::Error.WriteLine("Invoke-AutoUpdate: $($_.Exception.Message)")
    exit 1
}
finally {
    if ($lock) { $lock.Dispose() }
}
