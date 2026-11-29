#Requires -Version 7.0
<#
  Get-KometaLogIssue.ps1  -  v1.0  (2026-11-29).
  Reads a Kometa run log and returns the problems that do not change the exit
  code. Kometa ends such a run with exit 0, thus the operator gets no alert.
  Two types of problem (the two were found on 2026-11-29):
    - yaml     Kometa rejects a full YAML file (example: a duplicate key). All
               the overlays of that file are missing.
    - agent    Kometa cannot map a title because it does not support the Plex
               agent of its GUID. The builders that use an ID do not find it.

  Not reported, because they are in each run and are known: "YAML Error: File
  is empty" and the other "Mapping Error" rows ("No match in Plex").

  Output: one object for each different problem (Key, Kind, Name). The Key does
  not contain data that changes each day (line number or duplicate key name).
  Read only. Invoke-KometaRun.ps1 uses it.

  Made with Claude Code (Anthropic).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$LogPath
)
$ErrorActionPreference = 'Stop'

$lines = @(Get-Content -LiteralPath $LogPath -Encoding UTF8)
$issues = [ordered]@{}

for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match 'Mapping Error\s*\|[^|]*\|\s*Agent \S+ not supported for "(.+)"\s*\|') {
        $name = $Matches[1]
        $issues["agent|$name"] = [pscustomobject]@{ Key = "agent|$name"; Kind = 'agent'; Name = $name }
    }
    elseif ($lines[$i] -match 'YAML Error: (?!File is empty)') {
        # Kometa writes the file name in one of the next lines. The summary
        # table at the end of the log repeats the error without a file name.
        $last = [math]::Min($i + 6, $lines.Count - 1)
        for ($j = $i + 1; $j -le $last; $j++) {
            if ($lines[$j] -match 'in "(/config/[^"]+\.ya?ml)"') {
                $name = ($Matches[1] -split '/')[-1]
                $issues["yaml|$name"] = [pscustomobject]@{ Key = "yaml|$name"; Kind = 'yaml'; Name = $name }
                break
            }
        }
    }
}

$issues.Values
