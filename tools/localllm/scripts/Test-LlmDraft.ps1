#Requires -Version 7.0
<#
.SYNOPSIS
    Check a PowerShell draft from a local LLM before review.

.DESCRIPTION
    Run three read-only checks on one PowerShell file:
      1. Parse the file with the PowerShell language parser to collect syntax errors.
      2. Inspect the AST for dangerous commands, member calls, and encoded-command flags.
      3. Run Invoke-ScriptAnalyzer (without -Fix) when PSScriptAnalyzer is installed.

    The script writes one PSCustomObject to stdout. It never runs the draft and never changes
    the file.

.PARAMETER Path
    Path to the PowerShell file to check. The path must point to a regular file.

.PARAMETER SkipScriptAnalyzer
    Skip the PSScriptAnalyzer check even when the module is installed.

.PARAMETER Strict
    Exit with code 1 after writing the result object when Ok is false.

.EXAMPLE
    $result = & .\Test-LlmDraft.ps1 -Path C:\ollama\staging\2026-12-02\draft.ps1

    Check one draft and store the result object in a variable.

.EXAMPLE
    pwsh -NoProfile -File .\Test-LlmDraft.ps1 -Path .\draft.ps1 -Strict

    Check one draft and return exit code 1 when any check fails.

.NOTES
    v1.0 (2026-12-02). Safety gate for local LLM drafts (PLANS/PLAN-LOCAL-LLM.md, sections 6 and 11).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Path,

    [switch]$SkipScriptAnalyzer,

    [switch]$Strict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Commands that can run code, change system state, or reach external hosts.
$dangerousCommands = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@(
        'Invoke-Expression', 'iex',
        'Start-Process', 'saps',
        'Remove-Item', 'ri', 'del', 'rm', 'rmdir',
        'Format-Volume', 'Clear-Disk',
        'Stop-Service', 'Restart-Service',
        'sc.exe', 'sc',
        'reg.exe', 'reg',
        'docker', 'docker.exe',
        'ssh', 'ssh.exe',
        'scp', 'scp.exe'
    ),
    [System.StringComparer]::OrdinalIgnoreCase
)

# .NET methods that download remote payloads or decode hidden scripts.
$dangerousMembers = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@(
        'DownloadString',
        'DownloadFile',
        'FromBase64String'
    ),
    [System.StringComparer]::OrdinalIgnoreCase
)

# Parameter tokens that pass base64 commands to PowerShell.
$encodedCommandTokens = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@(
        'EncodedCommand',
        '-EncodedCommand'
    ),
    [System.StringComparer]::OrdinalIgnoreCase
)

function Get-DangerousCall {
    <#
    .SYNOPSIS
        Inspect a PowerShell AST for dangerous commands, member calls, and flags.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.Language.Ast]$Ast
    )

    $findings = [System.Collections.Generic.List[PSCustomObject]]::new()

    $commandNodes = $Ast.FindAll(
        { param($node) $node -is [System.Management.Automation.Language.CommandAst] },
        $true
    )
    foreach ($commandAst in $commandNodes) {
        $rawName = $commandAst.GetCommandName()
        if (-not [string]::IsNullOrWhiteSpace($rawName)) {
            # Strip module prefixes and directory paths before lookup.
            $leafName = $rawName -replace '^.*[\\/]', ''
            if ($dangerousCommands.Contains($leafName)) {
                $findings.Add([PSCustomObject]@{
                    Line = $commandAst.Extent.StartLineNumber
                    Kind = 'Command'
                    Name = $leafName
                    Text = $commandAst.Extent.Text
                })
            }
        }

        foreach ($element in $commandAst.CommandElements) {
            if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
                if ($encodedCommandTokens.Contains($element.ParameterName)) {
                    $findings.Add([PSCustomObject]@{
                        Line = $element.Extent.StartLineNumber
                        Kind = 'Parameter'
                        Name = $element.Extent.Text
                        Text = $commandAst.Extent.Text
                    })
                }
            }
            elseif ($element -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                if ($encodedCommandTokens.Contains($element.Value)) {
                    $findings.Add([PSCustomObject]@{
                        Line = $element.Extent.StartLineNumber
                        Kind = 'Parameter'
                        Name = $element.Value
                        Text = $commandAst.Extent.Text
                    })
                }
            }
        }
    }

    $memberNodes = $Ast.FindAll(
        { param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] },
        $true
    )
    foreach ($memberAst in $memberNodes) {
        $memberName = if ($memberAst.Member -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
            $memberAst.Member.Value
        }
        else {
            $memberAst.Member.Extent.Text
        }

        if ($dangerousMembers.Contains($memberName)) {
            $findings.Add([PSCustomObject]@{
                Line = $memberAst.Extent.StartLineNumber
                Kind = 'MemberCall'
                Name = $memberName
                Text = $memberAst.Extent.Text
            })
        }
    }

    $findings | Sort-Object -Property Line, Kind, Name
}

if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    throw "File not found or not a regular file: $Path"
}

$resolvedPath = (Resolve-Path -LiteralPath $Path).ProviderPath

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($resolvedPath, [ref]$tokens, [ref]$parseErrors)
$null = $tokens

$syntaxErrors = @(
    foreach ($parseError in $parseErrors) {
        [PSCustomObject]@{
            Line    = $parseError.Extent.StartLineNumber
            Column  = $parseError.Extent.StartColumnNumber
            ErrorId = $parseError.ErrorId
            Message = $parseError.Message
        }
    }
)

$dangerousCalls = @(
    if ($null -ne $ast) {
        Get-DangerousCall -Ast $ast
    }
)

$analyzerWarnings = @()
if (-not $SkipScriptAnalyzer) {
    $analyzerModule = Get-Module -ListAvailable -Name 'PSScriptAnalyzer' | Select-Object -First 1
    if ($null -ne $analyzerModule) {
        # Never pass -Fix to Invoke-ScriptAnalyzer.
        $analyzerResults = @(Invoke-ScriptAnalyzer -Path $resolvedPath)
        $analyzerWarnings = @(
            foreach ($finding in $analyzerResults) {
                [PSCustomObject]@{
                    Line     = $finding.Line
                    Severity = $finding.Severity.ToString()
                    RuleName = $finding.RuleName
                    Message  = $finding.Message
                }
            }
        )
    }
    else {
        Write-Warning 'PSScriptAnalyzer is not installed. Skip analyzer check.'
    }
}

$ok = ($syntaxErrors.Count -eq 0) -and ($dangerousCalls.Count -eq 0) -and ($analyzerWarnings.Count -eq 0)

$result = [PSCustomObject]@{
    Path             = $resolvedPath
    Ok               = $ok
    SyntaxErrors     = $syntaxErrors
    DangerousCalls   = $dangerousCalls
    AnalyzerWarnings = $analyzerWarnings
}

$result

if ($Strict -and -not $ok) {
    exit 1
}
