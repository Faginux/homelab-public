# Which movies have the two-line "resolution + edition" badge.
# New-ItaOverlay.ps1 and New-ImdbRankOverlay.ps1 use this file.
#
# Source: defaults/overlays/resolution.yml of Kometa v2.5.5 (template "edition"
# and the "-Dovetail" edition overlays). Kometa shows the second line if one of
# these edition values or one of these file path patterns matches. If you update
# the Kometa major, or if the number of two-line posters in the run log is not
# the same as the number of posters with the lower rating badge, compare again.
@{
    # "search" values of the edition overlays (Plex edition field).
    Editions = @(
        'Extend', 'Uncut', 'Unrated', 'Special', 'Anniversary', 'Collector', 'Diamond', 'Platinum',
        'Director', 'Final', 'International', 'Theatrical', 'Ultimate', 'Alternate', 'Coda',
        'IMAX Enhanced', 'IMAX', 'Remaster', 'Criterion', 'Rich', 'Black', 'Definitive',
        'Open Matte', 'Ulysses', 'Producer'
    )
    # Patterns that Kometa builds from each "search" value. {0} is the list of
    # values. The first pattern ignores case. The second one does not, as in Kometa.
    NamePatterns = @(
        '(?i)edition-\b(4k )?(?:{0})(s|ed)?\b'
        '(?<=[0-9]{4}[)}>\]]\s)\b(4k )?(?:{0})(s|ed)?\b'
    )
    # Special patterns of four editions, copied without changes.
    ExtraPatterns = @(
        '(?i)\bIMAX Enhanced\b|^(?=.*(DSNP|Disney\+|CORE(?=[ ._-]web[ ._-]?(dl|rip)\b)|\bBC(?=[ ._-]web[ ._-]?(dl|rip)\b)|IMAX[- .]Enhanced)\b)(?=.*\b(IMAX|IMAX[- .]Enhanced)\b).*'
        '(?i)\bIMAX\b'
        '(?i)Criterion|\[CC\]'
        '(?i)\b(Open[ ._-]?Matte)\b'
    )
}
