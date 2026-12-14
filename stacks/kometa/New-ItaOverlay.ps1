#Requires -Version 7.0
<#
  New-ItaOverlay.ps1  -  v1.4  (2026-11-29).
  v1.4: the position of the pill follows the badges above it. Series: 135 (no
  rating), 340 (rating), 400 (IMDb Top 250). Movies: a new file ita-movies.yml
  replaces the default `languages`: 400, or 424 and 484 below the lower rating
  badges of the two-line posters.
  v1.3: on season posters the pill is at y=135 (before: 223). The overlay name
  is now "italian_season".
  v1.2: the label for a series that is fully in Italian is "IT" (before:
  "IT A"). It is the same text as on the movie and season posters.
  v1.1: series with a Plex NFO agent GUID also get a plex_search builder
  (exact title and year). Kometa v2.5.5 cannot map them by TVDB or TMDB ID
  (Kometa issue #3879, the fix is only in the nightly branch).

  "Cascading" Italian flag for TV series and Anime. It is a request of the operator:
    - SERIES poster:    "IT"        all the episodes of all the seasons
                                     have Italian audio.
                        "IT S1-3,8" only some seasons are complete
                                     in Italian (list if it fits in the
                                     pill, if not only "IT S").
                        nothing     no complete season.
    - SEASON poster:    "IT"        all the episodes of the season.
  The specials (season 0) do not count for the series poster.

  Why a script: the Kometa default `languages` uses
  `plex_search: any: audio_language`. So ONE Italian episode is sufficient for
  the flag on the series (checked on 2026-09-28: Reacher 7/32). Kometa can do
  "all the episodes" (filter `episodes` with `percentage: 100`). But it cannot
  write WHICH seasons in the text. This script calculates that from Plex and
  writes it into an overlay file, as TSSK does. The season poster uses
  the native Kometa filter (a static file, that this script also writes).

  Data: 3 requests for each library to the Plex API (all the episodes +
  episodes filtered by audio language "Italiano"), a few seconds. Plex read only.
  Output (Kometa reads them as config/overlays-custom/*.yml):
    ita-show.yml    made again at each run.
    ita-season.yml  static, written again at each run from the base.
  Style and position are identical to the Kometa flag. The base is in
  overlays/ita-base.yml (= languages.yml of Kometa v2.5.1, refer to its header).

  Invoke-KometaRun.ps1 starts it before Kometa (Full, and Quick if it touches
  TV series or Anime). Exit 0 = files written, 1 = error (old files not changed).

  Made with Claude Code (Anthropic).
#>
[CmdletBinding()]
param(
    [string[]]$Libraries = @('Serie TV', 'Anime'),
    [string]$PlexConfig  = 'S:\Scripts\Tmm\plex.config.psd1',
    [string]$OutDir      = 'S:\docker-appdata\kometa\config\overlays-custom',
    [string]$BaseFile    = (Join-Path $PSScriptRoot 'overlays\ita-base.yml'),
    [string]$LanguageKey = 'it',          # Plex key (ISO 639-1): it takes it and it-IT
    # regex for the season filter: name in validation, languageCode on the tracks
    [string]$LanguageRegex = '(?i)^(ita|italian|italiano)$',
    [int]$MaxSeasonText  = 7,             # above this, the pill shows only "IT S"
    # Top of the pill on a season poster (1000x1500 canvas). A season poster has
    # no rating badge. 135 is 15 px below the resolution badge (it ends at 120).
    [int]$SeasonFlagTop  = 135,
    # Top of the pill on a series poster, by what is above it.
    [int]$ShowTopPlain   = 135,           # only the resolution badge
    [int]$ShowTopRated   = 340,           # rating badge (it ends at 325)
    [int]$ShowTopChart   = 400,           # IMDb Top 250 badge (it ends at 385)
    # Top of the pill on a movie poster. "TwoLine" = the two-line "resolution +
    # edition" badge, thus the rating badges are 84 px lower.
    [string[]]$MovieLibraries = @('Movies', 'Anime movies'),
    [int]$MovieTop       = 400,
    [int]$MovieTopTwoLine = 424,          # lower rating badge ends at 409
    [int]$MovieTopTwoLineChart = 484,     # lower Top 250 badge ends at 469
    [string]$RunLogDir   = 'S:\docker-appdata\kometa\run-logs',
    [string]$ServiceUrl  = 'https://utilities.kometa.wiki/imdb-service/chart'
)
$ErrorActionPreference = 'Stop'

function Get-ChartIds([string]$Chart) {
    # IMDb IDs of a chart. Stops on a short chart: with a partial answer the
    # pill can go on top of a Top 250 badge. The old files then stay.
    $data = Invoke-RestMethod "$ServiceUrl/$Chart" -Headers @{ 'User-Agent' = 'homelab-kometa-rank/1.0' } -TimeoutSec 60
    $ids = @($data.results | Where-Object { $_.tconst -and $_.rank } | ForEach-Object { [string]$_.tconst })
    if ($ids.Count -lt 200) { throw "chart ${Chart}: only $($ids.Count) titles (expected 250)" }
    , [System.Collections.Generic.HashSet[string]]::new([string[]]$ids)
}

function New-FlagBase([string]$Base, [int[]]$Tops) {
    # One overlay file can have more than one queue. Each queue is a copy of the
    # queue "flags" of the base with a fixed top position. The template variable
    # flag_queue selects the queue of an overlay.
    $parts = [regex]::Split($Base, '(?m)^queues:\r?\n')
    $queueLine = '(?m)^    queue: flags[ \t]*(?=\r?$)'
    $offsetLine = 'initial_vertical_offset: <<initial_vertical_offset>>'
    if ($parts.Count -ne 2 -or [regex]::Matches($parts[0], $queueLine).Count -ne 1 -or
        [regex]::Matches($parts[1], [regex]::Escape($offsetLine)).Count -ne 1 -or
        [regex]::Matches($parts[1], '(?m)^  flags:').Count -ne 1) {
        throw 'ita-base.yml: la struttura della coda "flags" non e quella attesa'
    }
    $head = [regex]::Replace($parts[0], $queueLine, '    queue: <<flag_queue>>')
    $queues = foreach ($top in $Tops) {
        ($parts[1] -replace '(?m)^  flags:', "  flags_p${top}:").Replace($offsetLine, "initial_vertical_offset: $top").TrimEnd()
    }
    "${head}queues:`n$($queues -join "`n")`n"
}

function Get-PlexJson([string]$Path) {
    Invoke-RestMethod "$($script:plex.BaseUrl)$Path" -Headers @{ 'X-Plex-Token' = $script:plex.Token; Accept = 'application/json' }
}
function Get-PlexXml([string]$Path) {
    # with JSON + includeGuids Plex returns "Guid" and "guid": ConvertFrom-Json
    # (case-insensitive) loses them. XML does not.
    [xml](Invoke-WebRequest "$($script:plex.BaseUrl)$Path" -Headers @{ 'X-Plex-Token' = $script:plex.Token }).Content
}

function Format-SeasonRange([int[]]$Seasons) {
    # 1,2,3,5,7,8 -> "1-3,5,7-8"
    $parts = @(); $i = 0; $s = @($Seasons | Sort-Object)
    while ($i -lt $s.Count) {
        $j = $i
        while ($j + 1 -lt $s.Count -and $s[$j + 1] -eq $s[$j] + 1) { $j++ }
        $parts += $(if ($j -gt $i) { "$($s[$i])-$($s[$j])" } else { "$($s[$i])" })
        $i = $j + 1
    }
    $parts -join ','
}

function Get-LabelWidth([string]$Text) {
    # 190 = Kometa default for "IT". ~27 px for each more character (Inter-Bold
    # 50), measured on the B99 poster on 2026-09-28 (40 px left the pill too wide)
    190 + 27 * [math]::Max(0, $Text.Length - 2)
}

$script:plex = Import-PowerShellDataFile -Path $PlexConfig
$base = Get-Content -LiteralPath $BaseFile -Raw
$sections = (Get-PlexJson '/library/sections').MediaContainer.Directory

$topShows = Get-ChartIds 'top_shows'

# Which series have no rating badge? The last Full run log tells it: Kometa
# writes a warning for each title with no IMDb rating. A new series with a Plex
# NFO GUID is not in that log. It has no rating while the log shows that Kometa
# does not support the NFO agent. After a Kometa fix, the next Full log has no
# such lines, and the positions correct themselves one run later.
$noRating = [System.Collections.Generic.HashSet[string]]::new()
$nfoUnmapped = $true
$fullLog = Get-ChildItem -LiteralPath $RunLogDir -Filter '*-full.log' -ErrorAction SilentlyContinue |
    Sort-Object Name | Select-Object -Last 1
if ($fullLog) {
    $logText = @(Get-Content -LiteralPath $fullLog.FullName -Encoding UTF8)
    foreach ($line in $logText) {
        if ($line -match "No 'imdb_rating' found for '(.+)'\s*\|") { [void]$noRating.Add($Matches[1]) }
    }
    $nfoUnmapped = [bool]($logText -match 'Agent series not supported')
}

$shows = [System.Collections.Generic.List[object]]::new()
foreach ($libName in $Libraries) {
    $sec = $sections | Where-Object { $_.title -eq $libName -and $_.type -eq 'show' }
    if (-not $sec) { throw "library '$libName' non trovata in Plex" }

    # keys of the language (TV series has two: it and it-IT). By key, not by
    # name: Plex localizes the name ("Italiano"/"Italian") on the client.
    $langKeys = @((Get-PlexJson "/library/sections/$($sec.key)/audioLanguage?type=4").MediaContainer.Directory |
        Where-Object { $_.key -eq $LanguageKey -or $_.key -like "$LanguageKey-*" } | ForEach-Object key)

    $episodes = @((Get-PlexJson "/library/sections/$($sec.key)/all?type=4").MediaContainer.Metadata)
    $itaKeys = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($k in $langKeys) {
        foreach ($e in @((Get-PlexJson "/library/sections/$($sec.key)/all?type=4&audioLanguage=$([uri]::EscapeDataString($k))").MediaContainer.Metadata)) {
            if ($e) { [void]$itaKeys.Add([string]$e.ratingKey) }
        }
    }

    $guidMap = @{}
    foreach ($d in @((Get-PlexXml "/library/sections/$($sec.key)/all?type=2&includeGuids=1").MediaContainer.Directory)) {
        $ids = @($d.Guid | ForEach-Object { $_.id })
        $guidMap[[string]$d.ratingKey] = [pscustomobject]@{
            Title = $d.title
            # GetAttribute is case-sensitive: it reads the "guid" attribute only,
            # not the "Guid" child elements above.
            Year    = $d.GetAttribute('year')
            ByTitle = $d.GetAttribute('guid') -like 'tv.plex.agents.nfo.series://*'
            Tvdb  = ($ids | Where-Object { $_ -like 'tvdb://*' } | Select-Object -First 1) -replace '^tvdb://'
            Tmdb  = ($ids | Where-Object { $_ -like 'tmdb://*' } | Select-Object -First 1) -replace '^tmdb://'
            Imdb  = ($ids | Where-Object { $_ -like 'imdb://*' } | Select-Object -First 1) -replace '^imdb://'
        }
    }

    foreach ($g in ($episodes | Where-Object { [int]$_.parentIndex -gt 0 } | Group-Object grandparentRatingKey)) {
        $full = @()
        $seasonCount = 0
        foreach ($sg in ($g.Group | Group-Object parentIndex)) {
            $seasonCount++
            $ita = @($sg.Group | Where-Object { $itaKeys.Contains([string]$_.ratingKey) }).Count
            if ($ita -eq $sg.Count) { $full += [int]$sg.Name }
        }
        if ($full.Count -eq 0) { continue }
        $info = $guidMap[[string]$g.Name]
        if (-not $info -or (-not $info.ByTitle -and -not $info.Tvdb -and -not $info.Tmdb)) { continue }
        $label = if ($full.Count -eq $seasonCount) { 'IT' } else {
            $r = Format-SeasonRange $full
            if ($r.Length -le $MaxSeasonText) { "IT S$r" } else { 'IT S' }
        }
        $top = if ($noRating.Contains([string]$info.Title) -or ($info.ByTitle -and $nfoUnmapped)) { $ShowTopPlain }
               elseif ($info.Imdb -and $topShows.Contains([string]$info.Imdb)) { $ShowTopChart }
               else { $ShowTopRated }
        $shows.Add([pscustomobject]@{ Library = $libName; Title = $info.Title; Label = $label; Top = $top; Tvdb = $info.Tvdb; Tmdb = $info.Tmdb; Year = $info.Year; ByTitle = $info.ByTitle; FullSeasons = ($full | Sort-Object) -join ',' })
    }
}

# --- ita-show.yml: one overlay for each different label and position ---------
$showTops = @($ShowTopPlain, $ShowTopRated, $ShowTopChart)
$showBase = (New-FlagBase $base $showTops) -replace '(?m)^(      label_width: 190)[ \t]*(?=\r?$)', "`$1`n      flag_queue: flags_p$ShowTopChart"
$sb = [System.Text.StringBuilder]::new()
[void]$sb.AppendLine("# GENERATED by stacks/kometa/New-ItaOverlay.ps1 on $(Get-Date -Format 'dd/MM/yyyy HH:mm') - do not edit by hand.")
[void]$sb.Append($showBase)
[void]$sb.AppendLine('overlays:')
$n = 0
foreach ($grp in ($shows | Group-Object Label, Top | Sort-Object Name)) {
    $n++
    $label = $grp.Group[0].Label
    $top = $grp.Group[0].Top
    # The position is in the name: Kometa does not compare queue positions, so
    # a series updates its poster only if it moves to an overlay with a new name.
    $key = 'ita_' + (($label.ToLower() -replace '[^a-z0-9]+', '_').Trim('_')) + "_p$top"
    $tvdb = @($grp.Group | Where-Object Tvdb | ForEach-Object Tvdb | Sort-Object -Unique)
    $tmdb = @($grp.Group | Where-Object { -not $_.Tvdb -and $_.Tmdb } | ForEach-Object Tmdb | Sort-Object -Unique)
    [void]$sb.AppendLine("  ${key}:")
    [void]$sb.AppendLine("    # $(($grp.Group.Title | Sort-Object) -join ' | ')")
    [void]$sb.AppendLine("    variables: {key: $key, country: it, text: `"$label`", weight: 510, label_width: $(Get-LabelWidth $label), flag_queue: flags_p$top}")
    [void]$sb.AppendLine('    template: [name: standard]')
    [void]$sb.AppendLine('    ignore_blank_results: true')
    if ($tvdb) { [void]$sb.AppendLine("    tvdb_show: $($tvdb -join ', ')") }
    if ($tmdb) { [void]$sb.AppendLine("    tmdb_show: $($tmdb -join ', ')") }

    # Kometa v2.5.5 cannot map a series that has a Plex NFO agent GUID without
    # the patch of docker-compose.nfo-patch.yml. Without it, tvdb_show and
    # tmdb_show do not find the series. For these series, also search by
    # exact title and year. Kometa adds the results of all the builders.
    $byTitle = @($grp.Group | Where-Object ByTitle | Sort-Object Title, Year -Unique)
    if ($byTitle) {
        [void]$sb.AppendLine('    plex_search:')
        [void]$sb.AppendLine('      any:')
        [void]$sb.AppendLine('        all:')
        foreach ($s in $byTitle) {
            [void]$sb.AppendLine("          - title.is: '$($s.Title -replace "'", "''")'")
            if ($s.Year) { [void]$sb.AppendLine("            year: $($s.Year)") }
        }
    }
}

# --- ita-season.yml: native Kometa filter, all the episodes of the season ---
# Use .regex on the 3-letter code, NOT "audio_language: Italiano". In Kometa
# v2.5.1 the simple filter checks the value in the Plex key ("it"). Then it
# compares the value with [language, languageCode] of the track ("Italian", "ita").
# They are never equal (and the name is also localized). Seen on 2026-09-28: "Plex
# Error: audio_language: Italiano not found". The .regex compares the tracks.
# BUT in its check it must find minimum one name of the Plex language list
# ("Italian"/"Italiano", not "ita"). If not, Kometa shows "No matches found with
# regex pattern ^ita$" and skips the overlay. For this reason the regex accepts
# all three.
# Each overlay file has its own queue. Thus the season file can have its own
# top position. Change the default in a copy of the base. If the base changes
# and the pattern does not match, stop: do not use the old position silently.
$offsetPattern = '(?m)(^\s+initial_vertical_offset:\r?\n\s+default: )223\b'
if ([regex]::Matches($base, $offsetPattern).Count -ne 1) {
    throw "ita-base.yml: 'initial_vertical_offset' con default 223 non trovato"
}
$seasonBase = [regex]::Replace($base, $offsetPattern, ('${{1}}{0}' -f $SeasonFlagTop))

# The overlay name is "italian_season". Kometa does not compare the queue
# position of an overlay. It updates the posters after a position change only
# if the name or the style changes. Give a new name if you change the position.
$season = @"
# GENERATED by stacks/kometa/New-ItaOverlay.ps1 - do not edit by hand.
# Use with template_variables: {builder_level: season}.
$seasonBase
templates:
  ita_full_episodes:
    ignore_blank_results: true
    plex_all: true
    filters:
      episodes:
        audio_language.regex: '$LanguageRegex'
        percentage: 100

overlays:
  italian_season:
    variables: {key: it, text: IT, weight: 510}
    template: [name: ita_full_episodes, name: standard]
"@

# --- ita-movies.yml: replaces the default `languages` on the movie libraries --
# The position depends on the badges above the pill, and the default cannot do
# that. suppress_overlays works only between overlays of the same file.
$topMovies = Get-ChartIds 'top_movies'
$chartTmdb = [System.Collections.Generic.SortedSet[int]]::new()
foreach ($libName in $MovieLibraries) {
    $sec = $sections | Where-Object { $_.title -eq $libName -and $_.type -eq 'movie' }
    if (-not $sec) { throw "library '$libName' non trovata in Plex" }
    foreach ($v in @((Get-PlexXml "/library/sections/$($sec.key)/all?type=1&includeGuids=1").MediaContainer.Video)) {
        $ids = @($v.Guid | ForEach-Object { $_.id })
        $imdb = ($ids | Where-Object { $_ -like 'imdb://*' } | Select-Object -First 1) -replace '^imdb://'
        $tmdb = ($ids | Where-Object { $_ -like 'tmdb://*' } | Select-Object -First 1) -replace '^tmdb://'
        if ($imdb -and $tmdb -and $topMovies.Contains($imdb)) { [void]$chartTmdb.Add([int]$tmdb) }
    }
}

$twoLineScript = Join-Path $PSScriptRoot 'overlays\Get-TwoLineFilter.ps1'
$movieBase = (New-FlagBase $base @($MovieTop, $MovieTopTwoLine, $MovieTopTwoLineChart)) -replace '(?m)^(      label_width: 190)[ \t]*(?=\r?$)', "`$1`n      flag_queue: flags_p$MovieTop"
$mb = [System.Text.StringBuilder]::new()
[void]$mb.AppendLine('# GENERATED by stacks/kometa/New-ItaOverlay.ps1 - do not edit by hand.')
[void]$mb.Append($movieBase)
[void]$mb.AppendLine('templates:')
[void]$mb.AppendLine('  two_line:')
[void]$mb.AppendLine('    filters:')
foreach ($line in (& $twoLineScript -Indent 6)) { [void]$mb.AppendLine($line) }
[void]$mb.AppendLine('  two_line_italian:')
[void]$mb.AppendLine('    filters:')
foreach ($line in (& $twoLineScript -Indent 6 -AndAudioRegex $LanguageRegex)) { [void]$mb.AppendLine($line) }
[void]$mb.AppendLine('overlays:')
$movieOverlays = @(
    @{ Top = $MovieTop;        Template = '[name: standard]';                      Suppress = $null }
    @{ Top = $MovieTopTwoLine; Template = '[name: two_line, name: standard]';      Suppress = "italian_p$MovieTop" }
)
foreach ($o in $movieOverlays) {
    [void]$mb.AppendLine("  italian_p$($o.Top):")
    [void]$mb.AppendLine("    variables: {key: it, text: IT, weight: 510, flag_queue: flags_p$($o.Top)}")
    [void]$mb.AppendLine("    template: $($o.Template)")
    [void]$mb.AppendLine('    ignore_blank_results: true')
    if ($o.Suppress) { [void]$mb.AppendLine("    suppress_overlays: $($o.Suppress)") }
    # The same builder as the default `languages`: audio language of the movie.
    [void]$mb.AppendLine('    plex_search:')
    [void]$mb.AppendLine('      any:')
    [void]$mb.AppendLine("        audio_language: $LanguageKey")
}
if ($chartTmdb.Count -gt 0) {
    [void]$mb.AppendLine("  italian_p${MovieTopTwoLineChart}:")
    [void]$mb.AppendLine("    variables: {key: it, text: IT, weight: 510, flag_queue: flags_p$MovieTopTwoLineChart}")
    [void]$mb.AppendLine('    template: [name: two_line_italian, name: standard]')
    [void]$mb.AppendLine('    ignore_blank_results: true')
    [void]$mb.AppendLine("    suppress_overlays: [italian_p$MovieTop, italian_p$MovieTopTwoLine]")
    [void]$mb.AppendLine("    tmdb_movie: $($chartTmdb -join ', ')")
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
foreach ($f in @(@{ Name = 'ita-show.yml'; Text = $(if ($n -gt 0) { $sb.ToString() } else { "# No series with complete seasons in Italian.`n" }) },
                 @{ Name = 'ita-season.yml'; Text = $season },
                 @{ Name = 'ita-movies.yml'; Text = $mb.ToString() })) {
    $final = Join-Path $OutDir $f.Name
    $tmp = "$final.tmp"
    Set-Content -LiteralPath $tmp -Value $f.Text -NoNewline -Encoding utf8NoBOM
    Move-Item -LiteralPath $tmp -Destination $final -Force
}

$shows | Sort-Object Library, Label, Title
