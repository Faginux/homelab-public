#Requires -Version 7.0
<#
  HomelabDiagram.psm1  -  v1.0  (2026-12-21)
  Makes the project of the network diagram (a homelab-diagram file,
  https://github.com/Goblinmine/homelab-diagram) from the inventory of the map.
  New-HomelabDiagram.ps1 writes the file. Test-HomelabMap.ps1 compares the file
  with the inventory. All the functions read only.

  Created with Claude Code (Anthropic).
#>

# Version 1 only: the inventory is a set of hashtables with optional keys.
Set-StrictMode -Version 1.0

function Get-DiagramPortId {
    param([string]$Name)
    return ($Name.ToLowerInvariant() -replace '\s+', '-')
}

function Get-DiagramIconList {
    <# Embeds a pinned icon of docs/map/icons as a custom icon, so the editor does not use a CDN. #>
    param([string]$Name, [string]$IconDirectory, [System.Collections.IDictionary]$Store)

    if (-not $Name) { return @() }
    $key = "custom-$Name"
    if (-not $Store.Contains($key)) {
        $svg = Join-Path $IconDirectory "$Name.svg"
        $png = Join-Path $IconDirectory "$Name.png"
        if (Test-Path -LiteralPath $svg) {
            $Store[$key] = Get-Content -LiteralPath $svg -Raw
        }
        elseif (Test-Path -LiteralPath $png) {
            $data = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $png).Path))
            $Store[$key] = "<svg xmlns=`"http://www.w3.org/2000/svg`" viewBox=`"0 0 64 64`"><image width=`"64`" height=`"64`" href=`"data:image/png;base64,$data`"/></svg>"
        }
        else {
            return @()
        }
    }
    return @($key)
}

function New-DiagramCable {
    param([string]$Id, [string]$From, [string]$FromPort, [string]$To, [string]$ToPort, [string]$Speed)

    # The editor shows "1G" for a cable with no speed. Thus each cable must give its speed.
    if (-not $Speed) { throw "Cable '$Id' has no speed. Add LinkSpeed (hosts) or Speed (links) to the inventory." }
    return [ordered]@{
        id = $Id; kind = 'cable'; speed = $Speed
        a  = [ordered]@{ node = $From; port = $FromPort }
        b  = [ordered]@{ node = $To; port = $ToPort }
    }
}

function Get-HomelabDiagramProject {
    <#
    .SYNOPSIS
    Gives the diagram project (the content of a .homelab.json file) of the
    inventory, with no positions.
    .PARAMETER Inventory
    The result of Import-HomelabInventory.
    .PARAMETER IconDirectory
    docs/map/icons.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Inventory,
        [Parameter(Mandatory)][string]$IconDirectory
    )

    $nodes = [System.Collections.Generic.List[object]]::new()
    $links = [System.Collections.Generic.List[object]]::new()
    $icons = [ordered]@{}

    $hostById = @{}
    foreach ($item in $Inventory.Hosts) { $hostById[$item.Id] = $item }

    # The network chain: the ONT is the source of the link that ends at the router.
    $switch  = $Inventory.Hosts | Where-Object { $_.Kind -eq 'network' -and $_.PortCount -and $_.Uplink } | Select-Object -First 1
    $router  = $hostById[$switch.Uplink]
    $wanLink = $Inventory.Links | Where-Object { $_.View -eq 'Hosts' -and $_.To -eq $router.Id } | Select-Object -First 1
    $ont     = $hostById[$wanLink.From]
    $isp     = $Inventory.Nodes | Where-Object { $_.Kind -eq 'provider' } | Select-Object -First 1
    $wifi    = $Inventory.Nodes | Where-Object { $_.Kind -eq 'wireless' } | Select-Object -First 1

    $nodes.Add([ordered]@{ kind = 'title'; id = 'title' })
    $nodes.Add([ordered]@{ kind = 'vlanTable'; id = 'networks' })
    $nodes.Add([ordered]@{ kind = 'legend'; id = 'legend' })
    $nodes.Add([ordered]@{ kind = 'internet'; id = 'internet'; name = 'Internet'; note = "$($isp.Name) · $($isp.Detail)"; ports = @(@{ id = 'wan' }) })

    $nodes.Add([ordered]@{
            kind = 'device'; id = $ont.Id; role = 'isp'; name = $ont.Name; type = 'ONT'; showPortRow = $true
            ports = @([ordered]@{ id = 'pon'; label = 'PON' }, [ordered]@{ id = 'lan'; label = 'LAN' })
        })
    $links.Add([ordered]@{ id = "internet-$($ont.Id)"; kind = 'tunnel'; a = [ordered]@{ node = 'internet'; port = 'wan' }; b = [ordered]@{ node = $ont.Id; port = 'pon' }; label = 'FTTH' })

    $routerPorts = foreach ($name in $router.Ports) {
        $port = [ordered]@{ id = Get-DiagramPortId $name; label = $name }
        if ($name -ne 'WAN') { $port.untagged = 'lan' }
        $port
    }
    $nodes.Add([ordered]@{
            kind = 'device'; id = $router.Id; role = 'firewall'; name = 'router'; type = 'router'; model = $router.Name
            ip = $router.Lan; os = $router.Os; icons = @(Get-DiagramIconList $router.Icon $IconDirectory $icons)
            vlan = 'lan'; showPortRow = $true; ports = @($routerPorts)
            services = @(
                [ordered]@{ icon = 'glyph-dhcp'; name = 'DHCP'; note = 'LAN' }
                [ordered]@{ icon = 'glyph-shield'; name = 'NextDNS'; note = 'DNS' }
                [ordered]@{ icon = 'glyph-block'; name = 'Port forward'; note = '443 -> the-grid' }
            )
        })
    $links.Add((New-DiagramCable -Id "$($ont.Id)-$($router.Id)" -From $ont.Id -FromPort 'lan' -To $router.Id -ToPort 'wan' -Speed $wanLink.Speed))

    # The switch has PortCount jacks: one for the uplink, then the wired hosts in inventory order.
    $onSwitch = @($Inventory.Hosts | Where-Object { $_.Uplink -eq $switch.Id })
    if ($onSwitch.Count -gt $switch.PortCount - 1) {
        throw "The switch has $($switch.PortCount) ports: the uplink and $($onSwitch.Count) hosts do not fit."
    }
    $switchPorts = @([ordered]@{ id = 'up'; label = 'UP'; untagged = 'lan' })
    $switchPorts += foreach ($number in 1..($switch.PortCount - 1)) { [ordered]@{ id = "p$number"; label = "$number"; untagged = 'lan' } }
    $nodes.Add([ordered]@{
            kind = 'device'; id = $switch.Id; role = 'switch'; name = 'switch'; type = 'switch'; model = $switch.Name
            config = 'unmanaged'; icons = @(Get-DiagramIconList $switch.Icon $IconDirectory $icons); vlan = 'lan'
            showPortRow = $true; ports = @($switchPorts)
        })
    $routerPort = Get-DiagramPortId ($switch.UplinkLabel -replace '\s+port$', '')
    $links.Add((New-DiagramCable -Id "$($router.Id)-$($switch.Id)" -From $router.Id -FromPort $routerPort -To $switch.Id -ToPort 'up' -Speed $switch.LinkSpeed))

    # The wired hosts: on the switch, or on a port of the router (UplinkPort).
    $wired = $onSwitch + @($Inventory.Hosts | Where-Object { $_.Uplink -eq $router.Id -and $_.Id -ne $switch.Id })
    $switchNumber = 0
    foreach ($item in $wired) {
        $count = if ($item.PortCount) { $item.PortCount } else { 1 }
        $ports = @(foreach ($index in 0..($count - 1)) { [ordered]@{ id = "eth$index"; untagged = 'lan' } })
        $isServer = $item.Kind -eq 'server'
        $node = [ordered]@{
            kind = 'device'; id = $item.Id; role = if ($isServer) { 'server' } else { 'other' }
            name = $item.Name; type = if ($isServer) { 'server' } else { $item.Detail }
            icons = @(Get-DiagramIconList $item.Icon $IconDirectory $icons); vlan = 'lan'; ports = $ports
        }
        if ($item.Lan) { $node.ip = $item.Lan }
        if ($item.Os) { $node.os = $item.Os }
        if ($item.Tailnet) { $node.overlays = @('ts') }
        if ($isServer) {
            $node.model = $item.Detail
            $hardware = $item.Hardware
            $tiles = [System.Collections.Generic.List[object]]::new()
            $tiles.Add([ordered]@{ icon = 'glyph-cpu'; label = 'CPU'; value = $hardware.Cpu; sub = $hardware.Cores })
            $tiles.Add([ordered]@{ icon = 'glyph-ram'; label = 'MEMORY'; value = "$($hardware.RamGb) GB" })
            if ($hardware.Gpu) { $tiles.Add([ordered]@{ icon = 'glyph-gpu'; label = 'GPU'; value = $hardware.Gpu }) }
            foreach ($disk in $hardware.Disks) {
                $glyph = if ($disk.Label -match 'HDD|USB') { 'glyph-hdd' } else { 'glyph-ssd' }
                $tiles.Add([ordered]@{ icon = $glyph; label = $disk.Label.ToUpperInvariant(); value = $disk.Value })
            }
            $node.hardware = $tiles.ToArray()
        }
        $nodes.Add($node)

        if ($item.Uplink -eq $switch.Id) {
            $switchNumber++
            $from, $fromPort = $switch.Id, "p$switchNumber"
        }
        else {
            $from, $fromPort = $router.Id, (Get-DiagramPortId $item.UplinkPort)
        }
        $links.Add((New-DiagramCable -Id "$from-$($item.Id)" -From $from -FromPort $fromPort -To $item.Id -ToPort 'eth0' -Speed $item.LinkSpeed))
    }

    foreach ($item in @($Inventory.Hosts | Where-Object { $_.Uplink -eq $wifi.Id })) {
        $node = [ordered]@{
            kind = 'device'; id = $item.Id; role = 'other'; name = $item.Name
            type = if ($item.Kind -eq 'device') { 'device' } else { 'client' }
            icons = @(Get-DiagramIconList $item.Icon $IconDirectory $icons); vlan = 'lan'
        }
        if ($item.Tailnet) { $node.overlays = @('ts') }
        $nodes.Add($node)
        $links.Add([ordered]@{ id = "wifi-$($item.Id)"; kind = 'wireless'; a = [ordered]@{ node = $router.Id }; b = [ordered]@{ node = $item.Id }; label = 'Wi-Fi'; vlan = 'lan' })
    }

    # The services: one zone for each server and kind. Scheduled Tasks stay on the page Media.
    $routeByService = @{}
    foreach ($route in $Inventory.Routes) { $routeByService[$route.Service] = $route }
    $zoneName = [ordered]@{ container = 'Docker'; baremetal = 'Bare metal'; job = 'Job' }

    foreach ($server in @($Inventory.Hosts | Where-Object { $_.Kind -eq 'server' })) {
        foreach ($kind in $zoneName.Keys) {
            $services = @($Inventory.Services | Where-Object { $_.Host -eq $server.Id -and $_.Kind -eq $kind })
            if (-not $services) { continue }
            $zoneId  = "$($server.Id)-$kind"
            $columns = if ($services.Count -gt 6) { 3 } else { 1 }
            $nodes.Add([ordered]@{ kind = 'zone'; id = $zoneId; parent = $server.Id; name = $zoneName[$kind]; columns = $columns })
            for ($index = 0; $index -lt $services.Count; $index++) {
                $service = $services[$index]
                $node = [ordered]@{
                    kind = 'item'; id = $service.Id; parent = $zoneId; name = $service.Name
                    icons = @(Get-DiagramIconList $service.Icon $IconDirectory $icons); column = $index % $columns
                }
                $containers = @($service.Containers | Where-Object { $_ }).Count
                if ($kind -eq 'container' -and $containers -gt 1) { $node.note = "$containers container" }
                $route = $routeByService[$service.Id]
                if ($route) {
                    $node.host = $route.Hostname -replace ([regex]::Escape(".$($Inventory.Domain)") + '$'), ''
                    $node.exposure = if ($route.Exposure -eq 'public-crowdsec') { 'public' } else { 'local' }
                }
                $nodes.Add($node)
            }
        }
    }

    # The line ends on the box of the Caddy host, not on the Caddy card: it can then
    # enter the box from above and cross no other card.
    $edge = ($Inventory.Services | Where-Object { $_.Id -eq 'caddy' }).Host
    $links.Add([ordered]@{ id = 'forward-443'; kind = 'flow'; a = [ordered]@{ node = 'internet' }; b = [ordered]@{ node = $edge }; label = '443/tcp' })

    return [ordered]@{
        schemaVersion = 3
        meta          = [ordered]@{ title = 'ARCADE homelab'; labels = @('Network'); domain = $Inventory.Domain }
        redaction     = [ordered]@{ domain = $true; domainPlaceholder = 'redacted.com'; ssidNames = $true; fields = $true; publicIps = $true }
        vlans         = @(
            [ordered]@{ id = 'lan'; name = 'LAN'; subnet = "$($router.Lan -replace '\.\d+$', '.0')/24"; color = '#FCD303' }
            [ordered]@{ id = 'ts'; tag = 'tailnet'; name = 'Tailscale'; subnet = $Inventory.TailnetCidr; color = '#00E5FF'; overlay = $true }
        )
        nodes         = $nodes.ToArray()
        links         = $links.ToArray()
        icons         = $icons
    }
}

function Get-HomelabDiagramFact {
    <#
    .SYNOPSIS
    Gives the facts of a diagram project that must agree with the inventory, as
    a table id -> text. Positions and routes of lines are not facts. The panels
    and the items that only the editor makes (areas, notes) are not included.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Project)

    $fact = @{}
    foreach ($node in $Project.nodes) {
        if ($node.kind -notin 'internet', 'device', 'zone', 'item') { continue }
        $fact["node:$($node.id)"] = @($node.name, $node.parent, $node.ip, $node.host, $node.exposure) -join '|'
    }
    foreach ($link in $Project.links) {
        $fact["link:$($link.id)"] = @($link.kind, "$($link.a.node):$($link.a.port)", "$($link.b.node):$($link.b.port)", $link.speed) -join '|'
    }
    return $fact
}

Export-ModuleMember -Function 'Get-HomelabDiagramProject', 'Get-HomelabDiagramFact'
