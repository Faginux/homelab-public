#Requires -Version 7.0
<#
  New-HomelabDiagram.ps1  -  v1.0  (2026-12-21)
  Makes docs/map/network.homelab.json, the network diagram for the editor
  homelab-diagram, from docs/map/inventory.psd1.

  The inventory gives the content. The file gives the layout: a second run keeps
  the positions, the sizes, the locks, the line routes, the columns and the order
  of the items in a box, and the areas and notes that you made in the editor. All
  other changes made in the editor are lost: change the inventory instead.

  -LayoutPath takes the layout from another file, for example the file that
  "Save file" of the editor downloads.

  -WhatIf writes nothing.

  Created with Claude Code (Anthropic).
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$InventoryPath = (Join-Path $PSScriptRoot '..\..\docs\map\inventory.psd1'),
    [string]$IconDirectory = (Join-Path $PSScriptRoot '..\..\docs\map\icons'),
    [string]$OutputPath    = (Join-Path $PSScriptRoot '..\..\docs\map\network.homelab.json'),
    [string]$LayoutPath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'HomelabMap.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'HomelabDiagram.psm1') -Force

function Copy-LayoutKey {
    param([System.Collections.IDictionary]$From, [System.Collections.IDictionary]$To, [string[]]$Key)
    foreach ($name in $Key) {
        if ($null -ne $From[$name]) { $To[$name] = $From[$name] }
    }
}

$inventory = Import-HomelabInventory -Path $InventoryPath
$project   = Get-HomelabDiagramProject -Inventory $inventory -IconDirectory $IconDirectory
$target    = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($OutputPath)
$source    = if ($LayoutPath) { $PSCmdlet.GetUnresolvedProviderPathFromPSPath($LayoutPath) } else { $target }
$kept      = 0

if ($LayoutPath -and -not (Test-Path -LiteralPath $source)) { throw "No layout file at '$source'" }
if (Test-Path -LiteralPath $source) {
    $old = Get-Content -LiteralPath $source -Raw | ConvertFrom-Json -AsHashtable -Depth 50

    $oldNode = @{}
    foreach ($node in $old.nodes) { $oldNode[$node.id] = $node }
    foreach ($node in $project.nodes) {
        if (-not $oldNode.ContainsKey($node.id)) { continue }
        $before = $oldNode[$node.id]
        Copy-LayoutKey -From $before -To $node -Key 'x', 'y', 'w', 'h', 'locked'
        if ($node.kind -eq 'zone') { Copy-LayoutKey -From $before -To $node -Key 'columns' }
        # A column is valid only in the box where you gave it. The editor omits column 0.
        if ($node.kind -eq 'item' -and $before.parent -eq $node.parent) { $node.column = [int]$before['column'] }
        if ($null -ne $node['x']) { $kept++ }
    }
    # A new item, or an item of a box that now has fewer columns, must use a column that exists.
    $columnCount = @{}
    foreach ($node in $project.nodes) { if ($node.kind -eq 'zone') { $columnCount[$node.id] = [math]::Max(1, [int]$node.columns) } }
    foreach ($node in $project.nodes) {
        if ($node.kind -eq 'item' -and $node.column -ge $columnCount[$node.parent]) { $node.column = $columnCount[$node.parent] - 1 }
    }
    # The order in the list is the order on screen. Keep the old order; new nodes go to the end.
    $rank = @{}
    for ($index = 0; $index -lt @($old.nodes).Count; $index++) { $rank[@($old.nodes)[$index].id] = $index }
    $next = $rank.Count
    foreach ($node in $project.nodes) { if (-not $rank.ContainsKey($node.id)) { $rank[$node.id] = $next++ } }
    $project.nodes = @($project.nodes | Sort-Object -Stable -Property { $rank[$_.id] })
    # Areas and free notes exist only in the editor.
    $newId = @($project.nodes | ForEach-Object { $_.id })
    $project.nodes = @($project.nodes) + @($old.nodes | Where-Object { $_.kind -in 'area', 'note' -and $_.id -notin $newId })

    $oldLink = @{}
    foreach ($link in $old.links) { $oldLink[$link.id] = $link }
    foreach ($link in $project.links) {
        if (-not $oldLink.ContainsKey($link.id)) { continue }
        $before = $oldLink[$link.id]
        # A hand-made route is valid only while the two ends stay the same.
        if ($before.a.node -ne $link.a.node -or $before.b.node -ne $link.b.node) { continue }
        Copy-LayoutKey -From $before -To $link -Key 'waypoints', 'labelAt'
        Copy-LayoutKey -From $before.a -To $link.a -Key 'side', 'at'
        Copy-LayoutKey -From $before.b -To $link.b -Key 'side', 'at'
    }
    foreach ($key in 'themeColors', 'hiddenLayers') {
        if ($old[$key]) { $project[$key] = $old[$key] }
    }
}

if ($PSCmdlet.ShouldProcess($target, 'Write the diagram project')) {
    $json = ($project | ConvertTo-Json -Depth 20) -replace "`r`n", "`n"
    [IO.File]::WriteAllText($target, "$json`n", [Text.UTF8Encoding]::new($false))
}

[pscustomobject]@{
    File      = $target
    Nodes     = @($project.nodes).Count
    Links     = @($project.links).Count
    Positions = $kept
}
