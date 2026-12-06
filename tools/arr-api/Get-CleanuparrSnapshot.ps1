<#
  Get-CleanuparrSnapshot.ps1  -  v0.1  (2026-12-06).
  Reads the configuration of Cleanuparr and writes one snapshot folder with one JSON file for
  each resource. Only the properties of the Keep table of CleanuparrApi.psm1 go into a file: no
  API key, no password, no token, no address of an app or a client.

  The script only sends GET requests to http://127.0.0.1:11011. It writes only into a new
  folder below -OutputRoot. It does not overwrite and does not delete a file. The API key is in
  S:\docker-appdata\arr-api\secrets\cleanuparr.key (outside the repo).

  The output on the screen has counts only. Read the JSON files for the data.

  Made with Claude Code (Anthropic).
#>
[CmdletBinding()]
param(
    # The parent folder of the snapshots, outside the repo.
    [string]$OutputRoot = 'S:\docker-appdata\arr-api\cleanuparr-snapshots'
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'CleanuparrApi.psm1') -Force

$stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$outputDir = Join-Path $OutputRoot $stamp
$suffix = 1
while (Test-Path -LiteralPath $outputDir) {
    $suffix++
    $outputDir = Join-Path $OutputRoot "$stamp-$suffix"
}
New-Item -ItemType Directory -Path $outputDir -Force | Out-Null

$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$summary = [System.Collections.Generic.List[object]]::new()
foreach ($name in Get-CleanuparrResourceName) {
    try {
        $result = Get-CleanuparrResourceJson -Name $name
        [IO.File]::WriteAllText((Join-Path $outputDir "cleanuparr-$name.json"), $result.Json, $utf8NoBom)
        $summary.Add([pscustomobject]@{ Resource = $name; Bytes = $result.Json.Length; Result = 'ok' })
    } catch {
        # The module gives error texts with no data and no key.
        $summary.Add([pscustomobject]@{ Resource = $name; Bytes = 0; Result = $_.Exception.Message })
    }
}

$manifest = [ordered]@{
    script  = 'Get-CleanuparrSnapshot.ps1 v0.1'
    created = (Get-Date).ToString('o')
    results = $summary
}
[IO.File]::WriteAllText((Join-Path $outputDir 'manifest.json'), (ConvertTo-Json -InputObject $manifest -Depth 5), $utf8NoBom)

$summary | Format-Table -AutoSize -Wrap | Out-String -Width 160
"Snapshot: $outputDir"
$failed = @($summary | Where-Object Result -ne 'ok').Count
if ($failed -gt 0) { throw "$failed resource(s) failed. Read the table." }
