<#
.SYNOPSIS
    Install the Scrutiny collector on ARCADE and register its daily Scheduled Task.

.DESCRIPTION
    Part of "Sauron" (PLANS/PLAN-SAURON.md). The collector reads the S.M.A.R.T. data of the disks
    with smartctl and sends it to the Scrutiny hub on the-grid.

    Without -Apply the script changes nothing: it shows each step (dry run).
    With -Apply, in an elevated PowerShell, it does these steps:
      1. Download the collector of the pinned release and check its SHA-256.
      2. Copy the binary and collector.yaml to C:\Program Files\Scrutiny.
      3. Register the task "Scrutiny-Collector": every day at 11:41, as SYSTEM, highest rights.
    At the end it shows the rollback commands.

    Why SYSTEM and Program Files: smartctl needs administrator rights to open a disk. Only an
    administrator can write in Program Files, so a normal user cannot change the program or
    the config that SYSTEM runs.

    Why 11:41: no other task of ARCADE runs near this time (inventory of 2026-12-06). The
    minutes :07, :23 and :53 are taken, and the TMM watcher uses the even minutes.
    The run wakes the two USB hard disks (WD My Passport, Toshiba) once a day.

.PARAMETER Apply
    Do the changes. Without it, the script only shows them.

.EXAMPLE
    pwsh -NoProfile -File .\Install-ScrutinyCollector.ps1
    Dry run: shows the steps.

.EXAMPLE
    pwsh -NoProfile -File .\Install-ScrutinyCollector.ps1 -Apply
    Installs (elevated PowerShell only).
#>
[CmdletBinding()]
param(
    [switch]$Apply,

    [string]$TaskName = 'Scrutiny-Collector',

    [ValidatePattern('^\d{2}:\d{2}$')]
    [string]$RunAt = '11:41',

    [string]$InstallDir = 'C:\Program Files\Scrutiny'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Pinned release. The SHA-256 comes from the asset digest of the GitHub release
# (read on 2026-12-06). Change version and hash together.
$releaseVersion = 'v0.10.0'
$assetName = 'scrutiny-collector-metrics-windows-amd64.exe'
$expectedSha256 = '07402ecc08ff9bd09e2bb34e481fb75da2eb9926c1286d16b91215eee52d321a'
$downloadUrl = "https://github.com/AnalogJ/scrutiny/releases/download/$releaseVersion/$assetName"

$smartctlPath = 'C:\Program Files\smartmontools\bin\smartctl.exe'
$configSource = Join-Path $PSScriptRoot 'collector.yaml'
$exeTarget = Join-Path $InstallDir 'scrutiny-collector.exe'
$configTarget = Join-Path $InstallDir 'collector.yaml'

function Test-IsAdministrator {
    [CmdletBinding()]
    param()
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Step {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)
    $prefix = if ($Apply) { '[APPLY]' } else { '[DRY RUN]' }
    Write-Host "$prefix $Text"
}

# --- Checks (also in the dry run) ---------------------------------------------
if (-not (Test-Path -LiteralPath $smartctlPath)) {
    throw "smartctl not found: $smartctlPath. Install smartmontools first (winget install smartmontools.smartmontools)."
}
if (-not (Test-Path -LiteralPath $configSource)) {
    throw "Config not found: $configSource"
}
if ($Apply -and -not (Test-IsAdministrator)) {
    throw 'Run -Apply in an elevated PowerShell.'
}

# --- Step 1: download and check -----------------------------------------------
Write-Step "Download $downloadUrl"
Write-Step "Check SHA-256 = $expectedSha256"
$downloadPath = Join-Path ([IO.Path]::GetTempPath()) "$assetName.download"
if ($Apply) {
    Invoke-WebRequest -Uri $downloadUrl -OutFile $downloadPath -UseBasicParsing
    $actualSha256 = (Get-FileHash -LiteralPath $downloadPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualSha256 -ne $expectedSha256) {
        Remove-Item -LiteralPath $downloadPath -Force
        throw "SHA-256 mismatch. Expected $expectedSha256, got $actualSha256. Nothing installed."
    }
    Write-Host '         SHA-256 OK'
}

# --- Step 2: copy to Program Files --------------------------------------------
Write-Step "Create $InstallDir (inherits the ACL of Program Files: only administrators write)"
Write-Step "Copy the binary to $exeTarget"
Write-Step "Copy $configSource to $configTarget"
if ($Apply) {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    Move-Item -LiteralPath $downloadPath -Destination $exeTarget -Force
    Copy-Item -LiteralPath $configSource -Destination $configTarget -Force
}

# --- Step 3: Scheduled Task ---------------------------------------------------
$arguments = 'run --config "{0}"' -f $configTarget
Write-Step "Register task '$TaskName': every day at $RunAt, SYSTEM, highest rights"
Write-Step "Action: `"$exeTarget`" $arguments (start in $InstallDir)"
if ($Apply) {
    $action = New-ScheduledTaskAction -Execute $exeTarget -Argument $arguments -WorkingDirectory $InstallDir
    $firstStart = [datetime]::Today.Add([timespan]::Parse($RunAt))
    $trigger = New-ScheduledTaskTrigger -Daily -At $firstStart
    # New-ScheduledTaskTrigger writes a UTC offset, and with it the task does not follow
    # winter time (found on 2026-10-25). A start time without an offset follows local time.
    $trigger.StartBoundary = $firstStart.ToString('s')
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 15) `
        -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
        -Settings $settings -Description 'Send the S.M.A.R.T. data of the disks to Scrutiny on the-grid (tools/scrutiny-windows, PLANS/PLAN-SAURON.md).' `
        -Force | Out-Null
    $info = Get-ScheduledTaskInfo -TaskName $TaskName
    Write-Host "         Registered. Next run: $($info.NextRunTime)"
}

# --- Rollback -------------------------------------------------------------------
Write-Host ''
Write-Host 'Rollback (elevated PowerShell):'
Write-Host "  Unregister-ScheduledTask -TaskName '$TaskName' -Confirm:`$false"
Write-Host "  Remove-Item -LiteralPath '$InstallDir' -Recurse -Force"
Write-Host 'The disks of ARCADE stay in Scrutiny: delete them in its UI if necessary.'

if (-not $Apply) {
    Write-Host ''
    Write-Host 'Dry run: nothing changed. Use -Apply to install.'
}
