#Requires -Version 7.0
<#
  New-ImdbRankOverlay.ps1  -  v1.2  (2026-11-29).
  v1.2: on movies with the two-line "resolution + edition" badge, the rating
  badges (also Top 250) and the position text are lower, below that badge.
  v1.1: one overlay block for each rank. Two Plex entries of one title made a
  duplicate YAML key, and Kometa rejected the full file of that library.

  IMDb Top 250 position on the rating badge. It is a request of the operator.
  For a title in the IMDb Top 250 the badge shows three lines:
      250      (the Kometa "Top" logo)
      #32      (position in the chart)
      8.9      (IMDb rating)
  Movies and Anime movies use the chart "top_movies". TV series and Anime use
  the chart "top_shows".

  Why a script: Kometa knows if a title is in the Top 250 (the logo changes
  from "IMDb" to "250"), but it does not give the position. The source here is
  the Kometa IMDb service, that is the primary source of Kometa for
  `imdb_chart` (modules/imdb.py, v2.5.4). Thus the position and the "250" logo
  always come from the same data. The service gives `rank` for each title and
  it is refreshed one time each day.

  How the badge is replaced: the default `ratings` puts its overlays in the
  group "rating1_group" (Top variant: weight 110). Kometa keeps one group
  table for all the overlay files of a library (modules/overlays.py), so the
  badge here (same group, weight 200) replaces the Kometa badge only on the
  titles of the chart. It is taller (more space between logo and rating). A
  second text overlay writes the position in that space.

  Data: 1 request for each chart to the service, 1 request for each library
  to Plex (IDs of the titles). Plex read only. A few seconds.
  Output (Kometa reads them as config/overlays-custom/*.yml):
    imdb-rank-<library>.yml   made again at each run, one for each library.
  The files are written only when all the requests are successful.

  Invoke-KometaRun.ps1 starts it before Kometa (Full, and each Quick).
  Exit 0 = files written, 1 = error (old files not changed).

  Made with Claude Code (Anthropic).
#>
[CmdletBinding()]
param(
    [hashtable]$LibraryCharts = @{
        'Movies'       = 'top_movies'
        'Anime movies' = 'top_movies'
        'Serie TV'     = 'top_shows'
        'Anime'        = 'top_shows'
    },
    [string]$PlexConfig = 'S:\Scripts\Tmm\plex.config.psd1',
    [string]$OutDir     = 'S:\docker-appdata\kometa\config\overlays-custom',
    [string]$ServiceUrl = 'https://utilities.kometa.wiki/imdb-service/chart',
    # Geometry on the 1000x1500 Kometa canvas. The badge must have the same
    # offsets as the `ratings` default in config.yml (rating1_*_offset). The
    # backdrop goes 15 px (back_padding) out of the offset on each side.
    [int]$BadgeX        = 30,
    [int]$BadgeY        = 150,
    [int]$BadgeHeight   = 220,    # default 160 + space for the position line
    [int]$AddonOffset   = 75,     # default 15 + space for the position line
    [int]$RankY         = 250,    # top of the position text box
    [int]$RankFontSize  = 50,
    [int]$RankBoxHeight = 50,
    # Movies with the two-line "resolution + edition" badge (it ends at y=204):
    # the rating badges and the position text go down by this value.
    [int]$TwoLineShift  = 84,
    # Offsets of the `ratings` default badge in config.yml, for the copy that
    # replaces it on the two-line posters.
    [int]$PlainHeight   = 160,
    [int]$PlainAddon    = 15
)
$ErrorActionPreference = 'Stop'

function Get-PlexJson([string]$Path) {
    Invoke-RestMethod "$($script:plex.BaseUrl)$Path" -Headers @{ 'X-Plex-Token' = $script:plex.Token; Accept = 'application/json' }
}
function Get-PlexXml([string]$Path) {
    # with JSON + includeGuids Plex returns "Guid" and "guid": ConvertFrom-Json
    # (case-insensitive) loses them. XML does not (same as New-ItaOverlay.ps1).
    [xml](Invoke-WebRequest "$($script:plex.BaseUrl)$Path" -Headers @{ 'X-Plex-Token' = $script:plex.Token }).Content
}

function Get-ChartRanks([string]$Chart) {
    # Returns a hashtable: IMDb ID (tt...) -> rank. Stops on a short chart: a
    # partial answer must not remove the position from the posters.
    $data = Invoke-RestMethod "$ServiceUrl/$Chart" -Headers @{ 'User-Agent' = 'homelab-kometa-rank/1.0' } -TimeoutSec 60
    $results = @($data.results | Where-Object { $_.tconst -and $_.rank })
    if ($results.Count -lt 200) { throw "chart ${Chart}: only $($results.Count) titles (expected 250)" }
    $map = @{}
    foreach ($r in $results) { $map[[string]$r.tconst] = [int]$r.rank }
    # ConvertFrom-Json makes refreshed_at a DateTime: write it in ISO format
    $refreshed = if ($data.refreshed_at -is [datetime]) { $data.refreshed_at.ToUniversalTime().ToString('yyyy-MM-dd HH:mm') + ' UTC' } else { [string]$data.refreshed_at }
    [pscustomobject]@{ Ranks = $map; RefreshedAt = $refreshed }
}

function Add-BadgeStyle([System.Text.StringBuilder]$Sb, [string]$Image, [int]$Weight, [int]$Top, [int]$Height, [int]$Addon) {
    # The style values are the ones of the default (ratings.yml, v2.5.5).
    foreach ($line in @(
            '    overlay:', '      name: text(<<imdb_rating>>)', "      default: $Image",
            '      group: rating1_group', "      weight: $Weight", '      horizontal_align: left',
            "      horizontal_offset: $BadgeX", '      vertical_align: top', "      vertical_offset: $Top",
            '      font: fonts/Inter-Bold.ttf', '      font_size: 63', '      font_color: "#FFFFFF"',
            '      back_color: "#00000099"', '      back_width: 160', "      back_height: $Height",
            '      back_padding: 15', '      back_radius: 30', "      addon_offset: $Addon",
            '      addon_position: top')) { [void]$Sb.AppendLine($line) }
}

function Add-RankText([System.Text.StringBuilder]$Sb, [int]$Rank, [int]$Top) {
    foreach ($line in @(
            '    overlay:', "      name: 'text(#$Rank)'", '      horizontal_align: left',
            "      horizontal_offset: $BadgeX", '      vertical_align: top', "      vertical_offset: $Top",
            '      font: fonts/Inter-Bold.ttf', "      font_size: $RankFontSize", '      font_color: "#FFFFFF"',
            '      back_color: "#00000000"', '      back_width: 160', "      back_height: $RankBoxHeight",
            '      back_padding: 0')) { [void]$Sb.AppendLine($line) }
}

$script:plex = Import-PowerShellDataFile -Path $PlexConfig
$twoLineFilter = & (Join-Path $PSScriptRoot 'overlays\Get-TwoLineFilter.ps1') -Indent 6
$sections = (Get-PlexJson '/library/sections').MediaContainer.Directory

$charts = @{}
foreach ($chart in ($LibraryCharts.Values | Sort-Object -Unique)) { $charts[$chart] = Get-ChartRanks $chart }

# --- Collect all the data first: no file changes if one request fails -------
$files = [System.Collections.Generic.List[object]]::new()
$found = [System.Collections.Generic.List[object]]::new()
foreach ($libName in ($LibraryCharts.Keys | Sort-Object)) {
    $chartName = $LibraryCharts[$libName]
    $chart = $charts[$chartName]
    $sec = $sections | Where-Object { $_.title -eq $libName }
    if (-not $sec) { throw "library '$libName' non trovata in Plex" }
    $isMovie = $sec.type -eq 'movie'
    $plexType = if ($isMovie) { 1 } else { 2 }

    $xml = Get-PlexXml "/library/sections/$($sec.key)/all?type=$plexType&includeGuids=1"
    $nodes = if ($isMovie) { @($xml.MediaContainer.Video) } else { @($xml.MediaContainer.Directory) }

    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($n in $nodes) {
        if (-not $n) { continue }
        $ids = @($n.Guid | ForEach-Object { $_.id })
        $imdb = ($ids | Where-Object { $_ -like 'imdb://*' } | Select-Object -First 1) -replace '^imdb://'
        if (-not $imdb -or -not $chart.Ranks.ContainsKey($imdb)) { continue }
        $tmdb = ($ids | Where-Object { $_ -like 'tmdb://*' } | Select-Object -First 1) -replace '^tmdb://'
        $tvdb = ($ids | Where-Object { $_ -like 'tvdb://*' } | Select-Object -First 1) -replace '^tvdb://'
        # Builder: the IDs that Plex itself has, as New-ItaOverlay.ps1 does.
        $builder = if ($isMovie -and $tmdb) { "tmdb_movie: $tmdb" }
                   elseif ($isMovie)        { "imdb_id: $imdb" }
                   elseif ($tvdb)           { "tvdb_show: $tvdb" }
                   elseif ($tmdb)           { "tmdb_show: $tmdb" }
                   else                     { $null }
        if (-not $builder) { continue }
        $item = [pscustomobject]@{ Library = $libName; Rank = $chart.Ranks[$imdb]; Title = [string]$n.title; Imdb = $imdb; Builder = $builder }
        $items.Add($item)
        $found.Add($item)
    }

    $slug = ($libName.ToLower() -replace '[^a-z0-9]+', '-').Trim('-')
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine("# GENERATED by stacks/kometa/New-ImdbRankOverlay.ps1 on $(Get-Date -Format 'dd/MM/yyyy HH:mm') - do not edit by hand.")
    [void]$sb.AppendLine("# Library: $libName | chart: $chartName | service refreshed_at: $($chart.RefreshedAt)")
    if ($items.Count -eq 0) {
        [void]$sb.AppendLine('# No title of this library is in the chart.')
    }
    # A movie library also gets the lower rating badge for the two-line posters.
    if ($isMovie) {
        [void]$sb.AppendLine('templates:')
        [void]$sb.AppendLine('  two_line:')
        [void]$sb.AppendLine('    filters:')
        foreach ($line in $twoLineFilter) { [void]$sb.AppendLine($line) }
    }
    if ($isMovie -or $items.Count -gt 0) { [void]$sb.AppendLine('overlays:') }

    if ($isMovie) {
        # Replaces the badge of the default `ratings` on each two-line poster.
        # Weight 150: above the default (100 to 110), below the Top 250 badges.
        [void]$sb.AppendLine('  imdb_two_line:')
        [void]$sb.AppendLine('    template: [name: two_line]')
        [void]$sb.AppendLine('    ignore_blank_results: true')
        [void]$sb.AppendLine('    plex_all: true')
        Add-BadgeStyle $sb 'rating/IMDb' 150 ($BadgeY + $TwoLineShift) $PlainHeight $PlainAddon
    }

    if ($items.Count -gt 0) {
        # One badge for all the titles: same group as the default `ratings`,
        # higher weight, so Kometa shows this one and not its Top badge.
        $builders = @($items | Group-Object { ($_.Builder -split ':')[0] } | ForEach-Object {
            "    $($_.Name): $(($_.Group | ForEach-Object { ($_.Builder -split ':\s*')[1] } | Select-Object -Unique) -join ', ')"
        })
        [void]$sb.AppendLine('  imdb_rank_badge:')
        [void]$sb.AppendLine('    ignore_blank_results: true')
        Add-BadgeStyle $sb 'rating/IMDbTop' 200 $BadgeY $BadgeHeight $AddonOffset
        foreach ($b in $builders) { [void]$sb.AppendLine($b) }
        if ($isMovie) {
            [void]$sb.AppendLine('  imdb_rank_badge_two:')
            [void]$sb.AppendLine('    template: [name: two_line]')
            [void]$sb.AppendLine('    ignore_blank_results: true')
            Add-BadgeStyle $sb 'rating/IMDbTop' 300 ($BadgeY + $TwoLineShift) $BadgeHeight $AddonOffset
            foreach ($b in $builders) { [void]$sb.AppendLine($b) }
        }

        # One position text for each rank. Transparent box with the width of
        # the badge content: the text is in the center of the badge.
        # One title can have two or more Plex entries (two versions or two
        # editions). Make one block for each rank: a duplicate YAML key makes
        # Kometa reject the full file, and the run still ends with "ok".
        foreach ($r in ($items | Group-Object Rank | Sort-Object { [int]$_.Name })) {
            $i = $r.Group[0]
            # The entries of one title can have different ID types. Write one
            # line for each builder type, with each ID one time.
            $rankBuilders = @($r.Group | Group-Object { ($_.Builder -split ':')[0] } | ForEach-Object {
                "    $($_.Name): $(($_.Group | ForEach-Object { ($_.Builder -split ':\s*')[1] } | Select-Object -Unique) -join ', ')"
            })
            [void]$sb.AppendLine("  imdb_rank_$($i.Rank):")
            [void]$sb.AppendLine("    # $(($r.Group.Title | Select-Object -Unique) -join ' | ') ($($i.Imdb))")
            [void]$sb.AppendLine('    ignore_blank_results: true')
            Add-RankText $sb $i.Rank $RankY
            foreach ($b in $rankBuilders) { [void]$sb.AppendLine($b) }
            if ($isMovie) {
                # suppress_overlays removes the upper text. It works only
                # between overlays of the same file.
                [void]$sb.AppendLine("  imdb_rank_$($i.Rank)_two:")
                [void]$sb.AppendLine('    template: [name: two_line]')
                [void]$sb.AppendLine('    ignore_blank_results: true')
                [void]$sb.AppendLine("    suppress_overlays: imdb_rank_$($i.Rank)")
                Add-RankText $sb $i.Rank ($RankY + $TwoLineShift)
                foreach ($b in $rankBuilders) { [void]$sb.AppendLine($b) }
            }
        }
    }
    $files.Add([pscustomobject]@{ Name = "imdb-rank-$slug.yml"; Text = $sb.ToString() })
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
foreach ($f in $files) {
    $final = Join-Path $OutDir $f.Name
    $tmp = "$final.tmp"
    Set-Content -LiteralPath $tmp -Value $f.Text -NoNewline -Encoding utf8NoBOM
    Move-Item -LiteralPath $tmp -Destination $final -Force
}

$found | Sort-Object Library, Rank
