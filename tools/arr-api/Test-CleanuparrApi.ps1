<#
  Test-CleanuparrApi.ps1  -  v0.1  (2026-12-06).
  Tests of CleanuparrApi.psm1 against a false Cleanuparr on 127.0.0.1 (a thread job).
  The false answers hold a canary value in each secret property. The tests check that the
  canary never goes out, that only GET requests arrive, and that the key goes only in the
  header X-Api-Key. The tests use a false key file in a temporary folder.

  Made with Claude Code (Anthropic).
#>
[CmdletBinding()]
param()

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$module = Import-Module (Join-Path $PSScriptRoot 'CleanuparrApi.psm1') -Force -PassThru
$canary = 'CANARY-pw-0123456789'
# A false key that code builds, so that no key-like text is in the file.
$fakeKey = -join (1..64 | ForEach-Object { '{0:x}' -f (($_ * 7) % 16) })
$script:FailCount = 0

function Test-Case {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Condition)
    $passed = $false
    try { $passed = [bool](& $Condition) } catch { $passed = $false }
    if ($passed) { "PASS  $Name" } else { "FAIL  $Name"; $script:FailCount++ }
}

function Get-ErrorText {
    param([scriptblock]$Script)
    try { & $Script | Out-Null; '' } catch { $_.Exception.Message }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ("cleanuparr-test-{0}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $work | Out-Null
$keyFile = Join-Path $work 'cleanuparr.key'
[System.IO.File]::WriteAllText($keyFile, $fakeKey)

$tcp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$tcp.Start(); $port = $tcp.LocalEndpoint.Port; $tcp.Stop()
$requests = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()

$answers = @{
    '/api/Status'                                = @{ Application = @{ Version = '2.11.1'; UpTime = '1.02:03:04'; MemoryUsageMB = 100.5 }; MediaManagers = @{ sonarr = @{ InstanceCount = 1 } } }
    '/api/configuration/general'                 = @{ DryRun = $false; Auth = @{ DisableAuthForLocalAddresses = $false; TrustedNetworks = @() }; ConnectivityCheckUrls = @("https://user:$canary@example.test/") }
    '/api/configuration/sonarr'                  = @{ Type = 'Sonarr'; Instances = @(@{ Id = 'a'; Name = 'S'; Url = 'http://x'; ApiKey = $canary; NewThing = $canary }, @{ Id = 'b'; Name = 'S2'; Url = 'http://y'; ApiKey = $canary; ExternalUrl = $null }) }
    '/api/configuration/download_client'         = @{ clients = @(@{ id = 'c'; name = 'qb'; password = $canary; enabled = $true }) }
    '/api/configuration/notification_providers'  = @{ Providers = @(@{ Id = 1; Configuration = @{ BotToken = $canary; ChatId = '123' } }) }
    '/api/configuration/leaky'                   = @{ $fakeKey = 1 }
    '/api/configuration/leaky2'                  = @{ Fine = 1; Password = 'x' }
}
$job = Start-ThreadJob -ScriptBlock {
    param($Port, $Answers, $Requests, $Key)
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add("http://127.0.0.1:$Port/")
    $listener.Start()
    while ($listener.IsListening) {
        $context = $listener.GetContext()
        $path = $context.Request.Url.AbsolutePath
        $Requests.Enqueue([pscustomobject]@{ Method = $context.Request.HttpMethod; Path = $path; Key = $context.Request.Headers['X-Api-Key']; Query = $context.Request.Url.Query })
        if ($path -eq '/stop') { $context.Response.Close(); $listener.Stop(); break }
        if ($context.Request.Headers['X-Api-Key'] -ne $Key) { $context.Response.StatusCode = 401; $context.Response.Close(); continue }
        if ($path -eq '/api/configuration/queue_cleaner') { $context.Response.StatusCode = 404; $context.Response.Close(); continue }
        $body = if ($Answers.ContainsKey($path)) { ConvertTo-Json -InputObject $Answers[$path] -Depth 20 -Compress } else { $null }
        if ($null -eq $body) { $context.Response.StatusCode = 404; $context.Response.Close(); continue }
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
        $context.Response.ContentType = 'application/json'
        $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $context.Response.Close()
    }
} -ArgumentList $port, $answers, $requests, $fakeKey

try {
    Start-Sleep -Milliseconds 500
    & $module { param($url, $path) $script:BaseUrl = $url; $script:KeyPath = $path } "http://127.0.0.1:$port" $keyFile

    $shapes = @{}
    foreach ($name in 'status', 'general', 'sonarr', 'download_client', 'notifications') { $shapes[$name] = Get-CleanuparrShape -Name $name }
    Test-Case 'Each shape has no canary value' { -not (($shapes.Values | ForEach-Object { $_.Shape }) -join ' ' | Select-String -SimpleMatch $canary) }
    Test-Case 'Each shape has no value of the answer' { -not (($shapes.Values | ForEach-Object { $_.Shape }) -join ' ' | Select-String -SimpleMatch '2.11.1') }
    Test-Case 'The shape has the property names and the types' { $shapes['status'].Shape -match '"Version":\s*"string"' -and $shapes['status'].Shape -match '"MemoryUsageMB":\s*"number"' }
    Test-Case 'The shape of a list merges the entries (ExternalUrl is null in one entry)' { $shapes['sonarr'].Shape -match '"ExternalUrl":\s*"null"' -and $shapes['sonarr'].Shape -match '"ApiKey":\s*"string"' }
    Test-Case 'The shape marks the names that can hold a secret' {
        $names = $shapes['sonarr'].SecretName
        ($names -contains 'Instances[].ApiKey') -and ($names -contains 'Instances[].Url') -and ($shapes['notifications'].SecretName -contains 'Providers[].Configuration.BotToken')
    }
    $safe = @{}
    foreach ($name in 'status', 'general', 'sonarr', 'download_client', 'notifications') { $safe[$name] = (Get-CleanuparrResourceJson -Name $name).Json }
    Test-Case 'The snapshot JSON has no canary value' { -not (($safe.Values -join ' ') -match [regex]::Escape($canary)) }
    Test-Case 'A property that the Keep table does not list never goes out (also a new one)' {
        $safe['sonarr'] -match '"Id"' -and $safe['sonarr'] -match '"Name"' -and $safe['sonarr'] -notmatch 'ApiKey|"Url"|NewThing'
    }
    Test-Case 'The snapshot of the notifications has no configuration' { $safe['notifications'] -notmatch 'Configuration|BotToken|ChatId' }
    Test-Case 'The snapshot of general drops the URL list and keeps the flags' { $safe['general'] -match '"DryRun"' -and $safe['general'] -notmatch 'ConnectivityCheckUrls|example.test' }
    Test-Case 'The snapshot of the download clients has no password' { $safe['download_client'] -notmatch '(?i)password' }
    & $module { $script:Resource['leaky2'] = @{ Path = 'api/configuration/leaky2'; Keep = $true } }
    Test-Case 'A secret property name stops the output also if the Keep table allows it' { (Get-ErrorText { Get-CleanuparrResourceJson -Name leaky2 }) -match 'Leak check: a secret property' }
    & $module { $script:Resource.Remove('leaky2') }
    Test-Case 'The false server got only GET requests, with the key only in the header' {
        $list = @($requests.ToArray())
        $list.Count -ge 5 -and @($list | Where-Object Method -NE 'GET').Count -eq 0 -and @($list | Where-Object { $_.Query }).Count -eq 0 -and @($list | Where-Object Key -NE $fakeKey).Count -eq 0
    }
    Test-Case 'The requests went only to the routes of the table' {
        $allowed = @('/api/Status', '/api/configuration/general', '/api/configuration/sonarr', '/api/configuration/download_client', '/api/configuration/notification_providers')
        # The two routes with 'leaky' belong to the leak tests: the test adds them to the table for a moment.
        $allowed += '/api/configuration/leaky', '/api/configuration/leaky2'
        @($requests.ToArray() | Where-Object { $_.Path -notin $allowed }).Count -eq 0
    }
    Test-Case 'A status 404 gives a fixed error with the status' { (Get-ErrorText { Get-CleanuparrShape -Name queue_cleaner }) -match 'failed \(404\)' }
    Test-Case 'The error text has no part of the key' { -not ((Get-ErrorText { Get-CleanuparrShape -Name queue_cleaner }).Contains($fakeKey)) }
    Test-Case 'A name that is not in the table is refused before the key is read' {
        $before = $requests.Count
        $text = Get-ErrorText { Get-CleanuparrShape -Name 'account' }
        ($text -match 'not in the list') -and $requests.Count -eq $before
    }
    Test-Case 'The routes of /api/account and /api/auth are not in the table' {
        $paths = & $module { $script:Resource.Values | ForEach-Object { $_.Path } }
        @($paths | Where-Object { $_ -match '(?i)account|auth|login|api-key' }).Count -eq 0
    }
    & $module { $script:Resource['leaky'] = @{ Path = 'api/configuration/leaky' } }
    Test-Case 'The leak check stops a shape that has the key as a property name' { (Get-ErrorText { Get-CleanuparrShape -Name leaky }) -match 'Leak check' }
    & $module { $script:Resource.Remove('leaky') }
    & $module { param($path) $script:KeyPath = $path } (Join-Path $work 'missing.key')
    Test-Case 'A missing key file gives a fixed error and no request' {
        $before = $requests.Count
        $text = Get-ErrorText { Get-CleanuparrShape -Name status }
        ($text -match 'Cannot read the key file') -and $requests.Count -eq $before
    }
    & $module { param($path) $script:KeyPath = $path } $keyFile
    Test-Case 'A wrong key gives status 401' {
        [System.IO.File]::WriteAllText($keyFile, ('f' * 64))
        $text = Get-ErrorText { Get-CleanuparrShape -Name status }
        [System.IO.File]::WriteAllText($keyFile, $fakeKey)
        $text -match 'failed \(401\)'
    }
} finally {
    try { Invoke-RestMethod -Uri "http://127.0.0.1:$port/stop" -TimeoutSec 5 | Out-Null } catch { }
    Wait-Job $job -Timeout 10 | Out-Null
    Remove-Job $job -Force -ErrorAction SilentlyContinue
}

if ($script:FailCount -gt 0) { throw "$($script:FailCount) test(s) failed." }
"Work folder: $work"
'All tests passed.'
