# CleanuparrApi.psm1 - v0.2 (2026-12-06). Read-only access to Cleanuparr for the arr-api tool.
#
# Safety rules of this module:
# - It sends one kind of request: GET. It has no write operation and no delete.
# - A caller gives a resource NAME from the table below, not a path. The table has no path of
#   /api/account (that route returns the API key of Cleanuparr) and no route of /api/auth.
# - The API key is in a file outside the repo. The module reads it for each request, keeps no
#   copy and returns it never. The file is not a config file of the app.
# - Get-CleanuparrShape returns only the SHAPE of an answer: the names of the properties and
#   the types of the values. It returns no value. A shape is safe also if the answer holds a
#   password.
# - Get-CleanuparrResourceJson returns only the properties of the Keep table of the resource.
#   A property that the table does not list never goes out.
# - A leak check stops the output if the loaded key is in it, or if a secret property name or
#   a URL with a secret parameter is in it.
#
# Made with Claude Code (Anthropic).

Set-StrictMode -Version 3.0

# The tests of this tool change these two values. No parameter of a function does it, thus a
# caller cannot send the key to a different address.
$script:BaseUrl = 'http://127.0.0.1:11011'
$script:KeyPath = 'S:\docker-appdata\arr-api\secrets\cleanuparr.key'

# The routes that a person compared with the source code of Cleanuparr v2.11.1 and with the
# real answer (the shape) on 2026-12-06. /api/Status/arrs is not here: it starts live health
# checks of the arr instances.
#
# Keep is the allowlist of the snapshot. $true keeps a value as it is. A table keeps only the
# listed properties and applies to each entry of a list. The key '*' applies to each property
# that the table does not list.
$script:Resource = [ordered]@{
    status           = @{ Path = 'api/Status'; Keep = @{
            application = @{ version = $true; upTime = $true }
            mediaManagers = @{ '*' = @{ instanceCount = $true } } } }
    general          = @{ Path = 'api/configuration/general'; Keep = @{
            auth = @{ disableAuthForLocalAddresses = $true; trustForwardedHeaders = $true }
            connectivityCheckEnabled = $true; displaySupportBanner = $true; dryRun = $true
            historyRetentionDays = $true; httpCertificateValidation = $true; httpMaxRetries = $true
            httpSendUserAgent = $true; httpTimeout = $true; ignoredDownloads = $true; log = $true
            statusCheckEnabled = $true; strikeInactivityWindowHours = $true } }
    sonarr           = @{ Path = 'api/configuration/sonarr'; Keep = @{
            id = $true; type = $true; failedImportMaxStrikes = $true
            instances = @{ id = $true; enabled = $true; name = $true; version = $true } } }
    radarr           = @{ Path = 'api/configuration/radarr'; Keep = @{
            id = $true; type = $true; failedImportMaxStrikes = $true
            instances = @{ id = $true; enabled = $true; name = $true; version = $true } } }
    download_client  = @{ Path = 'api/configuration/download_client'; Keep = @{
            clients = @{ id = $true; name = $true; type = $true; typeName = $true; enabled = $true } } }
    notifications    = @{ Path = 'api/configuration/notification_providers'; Keep = @{
            providers = @{ id = $true; name = $true; type = $true; isEnabled = $true; events = $true } } }
    download_cleaner = @{ Path = 'api/configuration/download_cleaner'; Keep = @{
            enabled = $true; cronExpression = $true; useAdvancedScheduling = $true
            clients = @{ downloadClientId = $true; downloadClientName = $true; downloadClientEnabled = $true } } }
    queue_cleaner    = @{ Path = 'api/configuration/queue_cleaner'; Keep = $true }
    blacklist_sync   = @{ Path = 'api/configuration/blacklist_sync'; Keep = @{ enabled = $true; cronExpression = $true } }
    malware_blocker  = @{ Path = 'api/configuration/malware_blocker'; Keep = @{
            enabled = $true; cronExpression = $true; useAdvancedScheduling = $true
            deleteIfAnyFileBlocked = $true; deletePrivate = $true; ignorePrivate = $true; processNoContentId = $true
            chaptarr = @{ enabled = $true; blocklistType = $true }
            lazyLibrarian = @{ enabled = $true; blocklistType = $true }
            lidarr = @{ enabled = $true; blocklistType = $true }
            radarr = @{ enabled = $true; blocklistType = $true }
            readarr = @{ enabled = $true; blocklistType = $true }
            sonarr = @{ enabled = $true; blocklistType = $true }
            sportarr = @{ enabled = $true; blocklistType = $true }
            whisparr = @{ enabled = $true; blocklistType = $true } } }
}

# A property name with one of these words can hold a secret. The shape marks it.
$script:SecretWord = '(?i)pass|secret|key|token|webhook|cookie|credential|auth|url|uri|host|chat|user'

# The keys that the module read in this process. Only for the leak check.
$script:LoadedKey = [System.Collections.Generic.HashSet[string]]::new()

function Get-CleanuparrResourceName {
    [CmdletBinding()]
    param()
    @($script:Resource.Keys)
}

function Get-CleanuparrKey {
    # Not exported: the result is the API key.
    [CmdletBinding()]
    param()
    try {
        $key = (Get-Content -LiteralPath $script:KeyPath -Raw -ErrorAction Stop).Trim()
    } catch {
        # A fixed text: no part of the file goes into an error.
        throw "Cannot read the key file of Cleanuparr: $script:KeyPath"
    }
    if ($key.Length -lt 20 -or $key -match '\s') { throw "The key file of Cleanuparr has no valid key: $script:KeyPath" }
    [void]$script:LoadedKey.Add($key)
    $key
}

function Get-CleanuparrStatusCode {
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $responseProperty = $ErrorRecord.Exception.PSObject.Properties['Response']
    if ($responseProperty -and $responseProperty.Value) { return [int]$responseProperty.Value.StatusCode }
    'no HTTP status'
}

function Invoke-CleanuparrGet {
    # Not exported. The only request of this module. The answer holds secrets: only the
    # functions of this module see it.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)

    # Check the name BEFORE the module reads the key.
    if (-not $script:Resource.Contains($Name)) { throw "The resource '$Name' is not in the list of Cleanuparr." }
    $resource = $script:Resource[$Name]
    $key = Get-CleanuparrKey
    $uri = '{0}/{1}' -f $script:BaseUrl, $resource.Path
    try {
        # A redirect stops the request, thus the key does not go to a second address.
        Invoke-RestMethod -Uri $uri -Method Get -Headers @{ 'X-Api-Key' = $key } `
            -MaximumRedirection 0 -TimeoutSec 60 -ErrorAction Stop
    } catch {
        throw "GET $($resource.Path) of Cleanuparr failed ($(Get-CleanuparrStatusCode $_))."
    }
}

function Assert-CleanuparrNoLeak {
    # Not exported. Stops if a text has a loaded key, a secret property name or a URL with a
    # secret parameter. The error gives no part of the text.
    param([Parameter(Mandatory)][string]$Json, [Parameter(Mandatory)][string]$Name)

    foreach ($loaded in $script:LoadedKey) {
        if ($Json.Contains($loaded)) { throw "Leak check: the API key is in the data of $Name. Nothing was written for it." }
    }
    if ($Json -match '(?i)"(apikey|api_key|password|passkey|cookie|bottoken|token|secret|username|webhook[a-z]*)"\s*:') {
        throw "Leak check: a secret property is in the data of $Name. Nothing was written for it."
    }
    if ($Json -match '(?i)[?&](apikey|api_key|passkey|token)=[^&"\s]{6,}') {
        throw "Leak check: a URL with a secret parameter is in the data of $Name. Nothing was written for it."
    }
}

function Get-CleanuparrShapeNode {
    # Not exported. Builds the shape of a list of values that have the same role.
    # A leaf is a type name. An object is a table of the property names. A list is a one-entry list.
    param([AllowNull()][object[]]$Value)

    $present = @($Value | Where-Object { $null -ne $_ })
    if ($present.Count -eq 0) { return 'null' }
    $types = [System.Collections.Generic.SortedSet[string]]::new()
    if ($present.Count -lt @($Value).Count) { [void]$types.Add('null') }

    $objects = @($present | Where-Object { $_ -is [System.Management.Automation.PSCustomObject] })
    $lists = @($present | Where-Object { $_ -is [array] })
    foreach ($item in $present) {
        if ($item -is [System.Management.Automation.PSCustomObject] -or $item -is [array]) { continue }
        if ($item -is [bool]) { [void]$types.Add('bool') }
        elseif ($item -is [string] -or $item -is [datetime]) { [void]$types.Add('string') }
        else { [void]$types.Add('number') }
    }
    if ($objects.Count -eq 0 -and $lists.Count -eq 0) { return ($types -join '|') }

    $parts = [System.Collections.Generic.List[object]]::new()
    if ($types.Count) { $parts.Add(($types -join '|')) }
    if ($objects.Count) {
        $names = [System.Collections.Generic.List[string]]::new()
        foreach ($object in $objects) { foreach ($property in $object.PSObject.Properties) { if (-not $names.Contains($property.Name)) { $names.Add($property.Name) } } }
        $table = [ordered]@{}
        foreach ($name in ($names | Sort-Object)) {
            $values = @(foreach ($object in $objects) { $property = $object.PSObject.Properties[$name]; if ($property) { , $property.Value } else { $null } })
            $table[$name] = Get-CleanuparrShapeNode -Value $values
        }
        $parts.Add($table)
    }
    if ($lists.Count) {
        $elements = @(foreach ($list in $lists) { foreach ($element in $list) { , $element } })
        $parts.Add(@(, (Get-CleanuparrShapeNode -Value $elements)))
    }
    # The comma keeps a one-entry list as a list: a function result is unrolled once.
    if ($parts.Count -eq 1) { return , $parts[0] }
    # A mix of kinds in one role. This is rare. Say so.
    'mixed'
}

function Get-CleanuparrSecretName {
    # Not exported. The paths of the properties with a name that can hold a secret.
    param([Parameter(Mandatory)][AllowNull()][object]$Shape, [string]$Path = '')

    if ($Shape -is [System.Collections.IDictionary]) {
        foreach ($name in $Shape.Keys) {
            $here = if ($Path) { "$Path.$name" } else { $name }
            if ($name -match $script:SecretWord) { $here }
            Get-CleanuparrSecretName -Shape $Shape[$name] -Path $here
        }
    } elseif ($Shape -is [array]) {
        foreach ($entry in $Shape) { Get-CleanuparrSecretName -Shape $entry -Path "$Path[]" }
    }
}

function Get-CleanuparrShape {
    # Reads one resource with a GET and returns its shape. No value goes out.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)

    $data = Invoke-CleanuparrGet -Name $Name
    $shape = Get-CleanuparrShapeNode -Value @($data)
    $json = ConvertTo-Json -InputObject $shape -Depth 32
    foreach ($loaded in $script:LoadedKey) {
        if ($json.Contains($loaded)) { throw "Leak check: the API key is in the shape of $Name." }
    }
    [pscustomobject]@{
        Name       = $Name
        Shape      = $json
        SecretName = @(Get-CleanuparrSecretName -Shape $shape | Select-Object -Unique)
    }
}

function Select-CleanuparrSafe {
    # Not exported. Keeps only what the Keep table lists. A value that the table does not
    # list never goes out, also if the app adds a new property in a later version.
    param([AllowNull()]$Value, [Parameter(Mandatory)]$Spec)

    if ($Spec -is [bool]) { return , $Value }
    if ($null -eq $Value) { return }
    if ($Value -is [array]) {
        $kept = @(foreach ($entry in $Value) { Select-CleanuparrSafe -Value $entry -Spec $Spec })
        return , $kept
    }
    if ($Value -isnot [System.Management.Automation.PSCustomObject]) { return }
    $safe = [ordered]@{}
    foreach ($property in $Value.PSObject.Properties) {
        if ($Spec.Contains($property.Name)) { $rule = $Spec[$property.Name] }
        elseif ($Spec.Contains('*')) { $rule = $Spec['*'] }
        else { continue }
        $result = Select-CleanuparrSafe -Value $property.Value -Spec $rule
        $safe[$property.Name] = $result
    }
    , [pscustomobject]$safe
}

function Get-CleanuparrResourceJson {
    # Reads one resource with a GET and returns only the properties of its Keep table.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)

    $data = Invoke-CleanuparrGet -Name $Name
    $safe = Select-CleanuparrSafe -Value $data -Spec $script:Resource[$Name].Keep
    $json = ConvertTo-Json -InputObject $safe -Depth 32
    Assert-CleanuparrNoLeak -Json $json -Name $Name
    [pscustomobject]@{ Name = $Name; Json = $json }
}

Export-ModuleMember -Function Get-CleanuparrResourceName, Get-CleanuparrShape, Get-CleanuparrResourceJson
