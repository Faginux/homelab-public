<#
  Get-CleanuparrShape.ps1  -  v0.1  (2026-12-06).
  Reads the answer of each configuration route of Cleanuparr and prints only its SHAPE:
  the names of the properties and the types of the values. It prints no value.

  The script only sends GET requests to http://127.0.0.1:11011. It writes no file. The API
  key is in S:\docker-appdata\arr-api\secrets\cleanuparr.key (outside the repo).

  -Name gives one resource or more, separated by a comma. The default is all of them.

  Made with Claude Code (Anthropic).
#>
[CmdletBinding()]
param([string[]]$Name = @())

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'CleanuparrApi.psm1') -Force

$all = Get-CleanuparrResourceName
$list = @($Name -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($list.Count -eq 0) { $list = $all }
foreach ($item in $list) {
    if ($item -notin $all) { throw "'$item' is not a resource of Cleanuparr. Use: $($all -join ', ')." }
}

foreach ($item in $list) {
    "== $item =="
    try {
        $result = Get-CleanuparrShape -Name $item
        $result.Shape
        if ($result.SecretName.Count) { "-- names that can hold a secret: $($result.SecretName -join ', ')" }
    } catch {
        "FAILED: $($_.Exception.Message)"
    }
}
