#Requires -Version 7
<#
.SYNOPSIS
    The only path from the automatic jobs to Komodo: status, update of one service, bump of
    one pinned image, rollback, recovery and one restart, with the safety rules in the code.

.DESCRIPTION
    This file is the command line. The engine is ClaudeOps.psm1. Claude Code uses it through
    the skill claude-ops. A headless task can call only this script, never
    Invoke-KomodoApi.ps1 directly (that script can send DestroyStack).

    Rules that the engine enforces (PLANS/PLAN-CLAUDE-OPS.md, PLANS/PLAN-AUTO-UPDATE.md):
    - Only the services in the catalog of the module. Never a database or a cache image.
    - Each service has a probe: a test from outside the container. No probe, no update.
    - Update: only the floating tag "latest", only stacks with auto_pull = false.
    - BumpPin: only a patch bump of an approved pinned image. The commit comes from a clone
      that only this engine uses. Never --force.
    - A service with data: stop, copy, deploy, compare the row counts. The rollback also puts
      the data back, but only in the first 10 minutes. Later it needs -Data.
    - Komodo requests: read, and Pull / Deploy / Restart / StopStack with exactly one
      service. Never Destroy, never a write request.
    - One change at a time (lock file). If an earlier change stopped in the middle, only
      Recover can run.
    - An image that failed goes into a permanent list. The engine never tries it again.
    - Restart: only a service that the engine changed in the last 24 h, and only one time.

    Without -Execute, each action does a dry run: it does the checks and shows the steps.

    Output: one JSON object on stdout. Exit codes: 0 = OK (also "no update" and dry run),
    1 = refused, or failed and the container did not change, 2 = the change failed and the
    rollback is OK, 3 = the rollback failed or the result is not known (Faginux must act).

.EXAMPLE
    .\Invoke-ClaudeOps.ps1 -Action Status

.EXAMPLE
    .\Invoke-ClaudeOps.ps1 -Action Update -Stack cleanuparr -Service cleanuparr -Execute

.EXAMPLE
    .\Invoke-ClaudeOps.ps1 -Action Recover -Execute
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Status', 'Update', 'BumpPin', 'Rollback', 'Restart', 'Recover')]
    [string]$Action,

    [string]$Stack,

    [string]$Service,

    # BumpPin only: the new image tag, for example 2.5.14-rootless.
    [string]$ToTag,

    # Update and BumpPin only: the digest that a check judged. If the registry now gives another
    # image for the tag, the script refuses.
    [ValidatePattern('^sha256:[0-9a-f]{64}$')]
    [string]$Digest,

    # Rollback and Recover only: what to do with the data that the new version could change.
    [ValidateSet('Restore', 'Keep')]
    [string]$Data,

    [switch]$Execute
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Result {
    param([Parameter(Mandatory)][hashtable]$Result)
    $Result['action'] = $Action
    $Result['execute'] = [bool]$Execute
    $Result['time'] = (Get-Date).ToString('s')
    [pscustomobject]$Result | ConvertTo-Json -Depth 8
}

$lock = $null
$result = $null
try {
    Import-Module (Join-Path $PSScriptRoot 'ClaudeOps.psm1') -Force
    if ($Action -notin @('Status', 'Recover') -and (-not $Stack -or -not $Service)) { throw "$Action needs -Stack and -Service." }
    if ($Digest -and $Action -notin @('Update', 'BumpPin')) { throw '-Digest is only for Update and BumpPin.' }
    if ($Action -eq 'BumpPin' -and -not $ToTag) { throw 'BumpPin needs -ToTag.' }

    if ($Action -ne 'Status') {
        $lock = Enter-ClaudeOpsLock
        if (-not $lock) { throw 'Another claude-ops action is running.' }
    }

    $target = @{ StackName = $Stack; ServiceName = $Service }
    $result = switch ($Action) {
        'Status' { Get-ServiceStatus -StackName $Stack }
        'Update' { Invoke-ServiceUpdate @target -ExpectedDigest "$Digest" -Execute:$Execute }
        'BumpPin' { Invoke-PinBump @target -NewTag $ToTag -ExpectedDigest "$Digest" -Execute:$Execute }
        'Rollback' { Invoke-ManualRollback @target -DataDecision "$Data" -Execute:$Execute }
        'Restart' { Invoke-ServiceRestart @target -Execute:$Execute }
        'Recover' { Invoke-Recovery -DataDecision "$Data" -Execute:$Execute }
    }
}
catch {
    $result = @{ ok = $false; exitCode = 1; stack = $Stack; service = $Service; error = $_.Exception.Message }
    # With the lock, an open operation is ours: the change is not complete, so this is not "nothing
    # happened". Without the lock, it belongs to the other action.
    if ($lock) {
        $open = @(Get-InterruptedOperation)
        if ($open.Count) { $result['exitCode'] = 3; $result['interrupted'] = @($open | ForEach-Object { "$($_['stack'])/$($_['service']): $($_['phase'])" }) }
    }
}
finally {
    if ($lock) { $lock.Dispose() }
}
$exitCode = [int]$result['exitCode']
$result.Remove('exitCode')
Write-Result $result
exit $exitCode
