<#
.SYNOPSIS
    Register the Scheduled Task that runs Invoke-DiskSpaceCheck.ps1 every 30 minutes.

.DESCRIPTION
    The task runs as Faginux with limited rights (the script only reads). It starts at
    00:23 and repeats every 30 minutes: at :23 and :53 of each hour. No other task of
    ARCADE starts at these minutes (checked on 2026-10-25): the TMM watcher runs
    on even minutes, qbit_manage on minutes that end in 7, the other tasks at :07,
    :20, :30, :40 and :10.

    The start time has no UTC offset, so the task follows summer and winter time
    (see tools/scheduled-task-local-time).
    Use -WhatIf to see the task without a change. Run it again to update the task.

    -Disabled registers the task turned off.

.EXAMPLE
    pwsh -NoProfile -File .\Register-DiskSpaceCheck.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$TaskName = 'DiskSpace-Check',

    # Write the full name: the bare name is also the name of the computer.
    [string]$UserName = ('{0}\{1}' -f $env:COMPUTERNAME, $env:USERNAME),

    [ValidatePattern('^\d{2}:\d{2}$')]
    [string]$FirstRun = '00:23',

    [int]$EveryMinutes = 30,

    # Register the task turned off (restore of a new system, PLANS/PLAN-PRE-REINSTALL-EXPORT.md).
    [switch]$Disabled
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$launcher = Join-Path $PSScriptRoot 'Invoke-DiskSpaceCheck.vbs'
if (-not (Test-Path -LiteralPath $launcher)) {
    throw "Launcher not found: $launcher"
}

$firstStart = [datetime]::Today.Add([timespan]::Parse($FirstRun))
$action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"{0}"' -f $launcher)
$trigger = New-ScheduledTaskTrigger -Once -At $firstStart `
    -RepetitionInterval (New-TimeSpan -Minutes $EveryMinutes) -RepetitionDuration (New-TimeSpan -Days 3650)
# New-ScheduledTaskTrigger writes a UTC offset. Without the offset the task follows the local time.
$trigger.StartBoundary = $firstStart.ToString('s')
$principal = New-ScheduledTaskPrincipal -UserId $UserName -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 2) `
    -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
if ($Disabled) { $settings.Enabled = $false }

Write-Host "Task:     $TaskName"
Write-Host "User:     $UserName (limited)"
Write-Host "Schedule: from $FirstRun, every $EveryMinutes minutes (start $($trigger.StartBoundary))"
Write-Host "Action:   wscript.exe `"$launcher`""
Write-Host "Enabled:  $(-not $Disabled)"

if ($PSCmdlet.ShouldProcess($TaskName, 'Register the Scheduled Task')) {
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
        -Settings $settings -Description 'Tell Faginux on Telegram when T: has less than 200 GB free (tools/disk-space-check).' `
        -Force | Out-Null
    $info = Get-ScheduledTaskInfo -TaskName $TaskName
    Write-Host "Registered. Next run: $($info.NextRunTime)"
}
