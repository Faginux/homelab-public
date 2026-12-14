#Requires -Version 7.0
<#
  Export-HomelabV4.ps1  -  v1.0  (2026-12-12)
  Makes docs/map/homelab-v4.svg: the inside of ARCADE. The case and the
  board come from docs/map/hardware, the disks from Hardware.Volumes of the
  inventory:
    NVMe  on the board, in the slot of the key Slot
    SATA  in the drive bay, each with a cable to a SATA port (four ports)
    USB   outside the case, each with a cable to a rear port (three ports)

  The SVG has the SHA-256 of the inventory in a comment. Test-HomelabMap.ps1
  compares it with the inventory.

  This file is not in the allowlist of the public repo. It shows no IP address
  and no path.

  Read only, except for the output file. Needs no network and no draw.io.

  Created with Claude Code (Anthropic).
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$InventoryPath     = (Join-Path $PSScriptRoot '..\..\docs\map\inventory.psd1'),
    [string]$HardwareDirectory = (Join-Path $PSScriptRoot '..\..\docs\map\hardware'),
    [string]$OutputPath        = (Join-Path $PSScriptRoot '..\..\docs\map\homelab-v4.svg'),
    [string]$HostId            = 'arcade'
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'HomelabMap.psm1') -Force

$Theme     = Get-HomelabTheme
$inventory = Import-HomelabInventory -Path $InventoryPath
$item      = $inventory.Hosts | Where-Object { $_.Id -eq $HostId } | Select-Object -First 1
if (-not $item) { throw "No host '$HostId' in the inventory" }
$volumes = @($item.Hardware.Volumes | Where-Object { $_ })
if ($volumes.Count -eq 0) { throw "The host '$HostId' has no Hardware.Volumes" }

$Width  = 1460
$Height = 940
$Sans   = "'Segoe UI', Inter, 'Helvetica Neue', Arial, sans-serif"
$Mono   = "'Cascadia Mono', Consolas, 'DejaVu Sans Mono', monospace"
$svg    = [System.Text.StringBuilder]::new()

function Add-Text {
    [CmdletBinding()]
    param(
        [double]$X, [double]$Y, [string]$Text, [double]$Size = 13, [string]$Color = $Theme.Text,
        [string]$Weight = '400', [ValidateSet('start', 'middle', 'end')][string]$Anchor = 'start', [switch]$Monospace
    )

    $family = if ($Monospace) { $Mono } else { $Sans }
    [void]$svg.AppendLine("<text x=`"$X`" y=`"$Y`" font-family=`"$family`" font-size=`"$Size`" font-weight=`"$Weight`" fill=`"$Color`" text-anchor=`"$Anchor`">$([System.Security.SecurityElement]::Escape($Text))</text>")
}

function Add-Shape {
    <# A drawing of docs/map/hardware at X, Y. Returns its anchors. #>
    [CmdletBinding()]
    param([string]$Name, [double]$X, [double]$Y)

    $shape = Get-HomelabShape -Directory $HardwareDirectory -Name $Name -X $X -Y $Y
    [void]$svg.AppendLine($shape.Svg)
    return $shape.Anchor
}

function Add-Cable {
    [CmdletBinding()]
    param([object[]]$Point, [string]$Color)

    $data = Get-HomelabWirePath -Point $Point
    $end  = $Point[$Point.Count - 1]
    [void]$svg.AppendLine("<path d=`"$data`" fill=`"none`" stroke=`"$($Theme.Background)`" stroke-width=`"8`"/>")
    [void]$svg.AppendLine("<path d=`"$data`" fill=`"none`" stroke=`"$Color`" stroke-width=`"3`"/>")
    [void]$svg.AppendLine("<circle cx=`"$($end[0])`" cy=`"$($end[1])`" r=`"4`" fill=`"$Color`"/>")
}

function Add-DiskLabel {
    <# Letter, size, model and role of one disk. #>
    [CmdletBinding()]
    param([double]$X, [double]$Y, [hashtable]$Volume, [string]$Kind, [string]$Color, [string]$Anchor = 'start')

    Add-Text -X $X -Y $Y -Text "$($Volume.Letter):" -Size 30 -Color $Color -Weight '800' -Anchor $Anchor -Monospace
    Add-Text -X $X -Y ($Y + 24) -Text "$($Volume.SizeTb) TB $Kind" -Size 15 -Weight '700' -Anchor $Anchor
    Add-Text -X $X -Y ($Y + 43) -Text $Volume.Model -Size 12 -Color $Theme.Muted -Anchor $Anchor
    Add-Text -X $X -Y ($Y + 60) -Text $Volume.Role -Size 12 -Color $Theme.Muted -Anchor $Anchor
}

# --- Heading ---

$hardware = $item.Hardware
Add-Text -X 40 -Y 52 -Text $item.Name -Size 34 -Weight '800'
Add-Text -X 42 -Y 78 -Text "$($hardware.Cpu) / $($hardware.RamGb) GB RAM" -Size 13 -Color $Theme.Muted
Add-Text -X 42 -Y 97 -Text $hardware.Gpu -Size 13 -Color $Theme.Muted

# --- Case and board ---

$caseX = 330
$caseY = 76
$case  = Add-Shape -Name 'x570-case' -X $caseX -Y $caseY

# --- NVMe on the board ---

foreach ($volume in @($volumes | Where-Object { $_.Bus -eq 'NVMe' } | Sort-Object { $_.Slot })) {
    $place = if ($volume.Slot) { $case[$volume.Slot] } else { $null }
    if (-not $place) { throw "Volume $($volume.Letter): NVMe needs Slot = M2_1, M2_2 or M2_3" }
    [void](Add-Shape -Name 'disk-nvme' -X $place[0] -Y $place[1])
    Add-Text -X ($place[0] + 22) -Y ($place[1] + 32) -Text "$($volume.Letter):" -Size 22 -Weight '800' -Monospace
    $side = if ($volume.Slot -eq 'M2_1') { 'CPU' } else { 'chipset' }
    Add-Text -X $place[0] -Y ($place[1] - 8) -Text "$($volume.Slot) · $side / $($volume.SizeTb) TB NVMe · $($volume.Role)" -Size 12.5 -Color $Theme.Network -Weight '700'
}

# --- SATA disks in the drive bay: hard disks first ---

$sata = @($volumes | Where-Object { $_.Bus -eq 'SATA' } | Sort-Object { $_.Media }, { $_.Letter })
if ($sata.Count -gt 4) { throw "The board has four SATA ports, the inventory has $($sata.Count) SATA disks" }
$cables = for ($index = 0; $index -lt $sata.Count; $index++) {
    $volume = $sata[$index]
    $shape  = if ($volume.Media -eq 'HDD') { 'disk-hdd' } else { 'disk-ssd' }
    $diskX  = $case.Bay[0]
    $diskY  = $case.Bay[1] + $index * 182
    $anchor = Add-Shape -Name $shape -X $diskX -Y $diskY
    $kind   = if ($volume.Media -eq 'HDD') { 'HDD SATA' } else { 'SSD SATA' }
    Add-DiskLabel -X ($diskX + 124) -Y ($diskY + 40) -Volume $volume -Kind $kind -Color $Theme.Secondary
    [pscustomobject]@{ From = $case["Sata$($index + 1)"]; To = $anchor.Data }
}
# No crossing: the cables that go up, then the cables that go down, each with its own channel.
$up   = @($cables | Where-Object { $_.To[1] -le $_.From[1] } | Sort-Object { $_.From[1] })
$down = @($cables | Where-Object { $_.To[1] -gt $_.From[1] } | Sort-Object { $_.From[1] } -Descending)
foreach ($group in $up, $down) {
    for ($rank = 0; $rank -lt @($group).Count; $rank++) {
        $cable   = @($group)[$rank]
        $channel = $cable.From[0] + 22 + $rank * 20
        Add-Cable -Point @($cable.From, @($channel, $cable.From[1]), @($channel, $cable.To[1]), $cable.To) -Color $Theme.Secondary
    }
}

# --- USB disks outside the case ---

$usb = @($volumes | Where-Object { $_.Bus -eq 'USB' } | Sort-Object { $_.Letter })
if ($usb.Count -gt 3) { throw "The drawing of the board has three USB ports, the inventory has $($usb.Count) USB disks" }
for ($index = 0; $index -lt $usb.Count; $index++) {
    $volume = $usb[$index]
    $shape  = if ($volume.Media -eq 'HDD') { 'disk-usb-hdd' } else { 'disk-usb-ssd' }
    $diskY  = 150 + $index * 250
    $anchor = Add-Shape -Name $shape -X 56 -Y $diskY
    Add-DiskLabel -X 120 -Y ($diskY + 128) -Volume $volume -Kind "$($volume.Media) USB" -Color $Theme.Accent -Anchor middle
    $port    = $case["Usb$($index + 1)"]
    $channel = 306 - $index * 22
    Add-Cable -Point @($anchor.Data, @($channel, $anchor.Data[1]), @($channel, $port[1]), $port) -Color $Theme.Accent
}

# --- Network ---

$lan = $case.Lan
Add-Cable -Point @($lan, @(352, $lan[1]), @(352, 36), @(680, 36)) -Color $Theme.Primary
Add-Text -X 692 -Y 40 -Text 'LAN 2.5G → switch' -Size 12 -Color $Theme.Primary -Weight '700' -Monospace

# --- Write the file ---

$hash = (Get-FileHash -LiteralPath $InventoryPath -Algorithm SHA256).Hash.ToLowerInvariant()
$document = @(
    "<svg xmlns=`"http://www.w3.org/2000/svg`" width=`"$Width`" height=`"$Height`" viewBox=`"0 0 $Width $Height`">"
    "<!-- Made by tools/homelab-map/Export-HomelabV4.ps1. Do not change by hand. inventory-sha256: $hash -->"
    "<title>$($item.Name): board and disks</title>"
    "<rect width=`"100%`" height=`"100%`" fill=`"$($Theme.Background)`"/>"
    $svg.ToString().TrimEnd()
    '</svg>'
) -join "`n"

if ($PSCmdlet.ShouldProcess($OutputPath, 'Write the view of ARCADE')) {
    [System.IO.File]::WriteAllText([System.IO.Path]::GetFullPath($OutputPath), ($document -replace "`r`n", "`n") + "`n", [System.Text.UTF8Encoding]::new($false))
    [pscustomobject]@{ File = (Resolve-Path -LiteralPath $OutputPath).Path; Width = $Width; Height = $Height; Bytes = (Get-Item -LiteralPath $OutputPath).Length }
}
