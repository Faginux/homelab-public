#Requires -Version 7.0
<#
  Get-TwoLineFilter.ps1  -  v1.0  (2026-11-29).
  Returns the YAML lines of a Kometa "filters" list that matches the movies
  with the two-line "resolution + edition" badge (refer to two-line.psd1).
  Kometa applies OR between the items of the list and AND between the keys of
  one item. Thus -AndAudioRegex adds the audio filter to each item.

  Made with Claude Code (Anthropic).
#>
[CmdletBinding()]
param(
    [int]$Indent = 4,
    [string]$AndAudioRegex
)
$ErrorActionPreference = 'Stop'

$data = Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot 'two-line.psd1')
function ConvertTo-YamlString([string]$Text) { "'$($Text -replace "'", "''")'" }

$alternatives = ($data.Editions | ForEach-Object { [regex]::Escape($_) -replace '\\ ', ' ' }) -join '|'
$patterns = @($data.NamePatterns | ForEach-Object { $_.Replace('{0}', $alternatives) }) + @($data.ExtraPatterns)

$pad = ' ' * $Indent
$lines = [System.Collections.Generic.List[string]]::new()
$groups = @(
    @{ Key = 'edition'; Values = $data.Editions }
    @{ Key = 'filepath.regex'; Values = $patterns }
)
foreach ($g in $groups) {
    $lines.Add("$pad- $($g.Key): [$(($g.Values | ForEach-Object { ConvertTo-YamlString $_ }) -join ', ')]")
    if ($AndAudioRegex) { $lines.Add("$pad  audio_language.regex: $(ConvertTo-YamlString $AndAudioRegex)") }
}
$lines
