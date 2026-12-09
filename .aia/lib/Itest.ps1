# Related integration-test filter (port of gate-lib.cjs mapItests as Get-ItestFilter). PS 5.1 + 7, ASCII only.
# Returns @{ mode: none|filter|full; filter; reason; stems; smoke }.

function Get-ItestStem([string]$File) {
    $parts = ($File -replace '\\', '/').Split('/')
    $dirs = @()
    if ($parts.Count -gt 1) { $dirs = @($parts[0..($parts.Count - 2)] | ForEach-Object { $_.ToLowerInvariant() }) }
    $base = $parts[$parts.Count - 1] -ireplace '\.cs$', ''
    if (($dirs -contains 'migrations') -or ($dirs -contains 'models') -or ($base -imatch '^Db165DbContext')) { return $null }
    $s = $base -creplace '(Controllers|Controller|Services|Service|Repositories|Repository|Jobs|Job|Mapper|Validator|Dto|Request|Response|Query|Command|Handler)$', ''
    if ($s.Length -lt 4) { return $null }
    if ($s.Length -ge 5 -and $s.EndsWith('s')) { $s = $s.Substring(0, $s.Length - 1) }
    return $s
}

function Read-ItestListFile([string]$File) {
    if (-not $File -or -not (Test-Path -LiteralPath $File -PathType Leaf)) { return @() }
    $text = [IO.File]::ReadAllText($File, (New-Object Text.UTF8Encoding($false))).TrimStart([char]0xFEFF)
    return @($text -split "\r?\n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
}

function New-ItestResult([string]$Mode, [string]$Filter, [string]$Reason, $Stems, [bool]$Smoke = $false) {
    return [ordered]@{ mode = $Mode; filter = $Filter; reason = $Reason; stems = @($Stems); smoke = $Smoke }
}

function Get-ItestFilter {
    param([string[]]$Files, [switch]$Full, [string]$SmokeFile, [int]$MaxProd = 150, [int]$MaxStems = 40)
    $list = @($Files | ForEach-Object { ($_ -replace '\\', '/').Trim() } | Where-Object { $_ })
    if ($Full) { return (New-ItestResult 'full' '' '-Full' @()) }
    $global = '(^|/)(Directory\.(Build|Packages)\.(props|targets)|\.editorconfig|stylecop\.json|global\.json|Backend\.slnx)$|^build/analyzer-'
    foreach ($f in $list) {
        if ($f -imatch $global) { return (New-ItestResult 'full' '' "global config changed: $f" @()) }
    }
    $prod = @($list | Where-Object { $_ -imatch '\.cs$' -and $_ -inotmatch '^tests/' })
    if ($prod.Count -gt $MaxProd) { return (New-ItestResult 'full' '' "large refactor ($($prod.Count) production files)" @()) }
    $stems = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::Ordinal)
    foreach ($f in $prod) { $s = Get-ItestStem $f; if ($s) { [void]$stems.Add($s) } }
    $unmapped = $false
    $testClasses = 0
    foreach ($f in $list) {
        if ($f -inotmatch '^tests/(.*/)?backend\.tests/') { continue }
        $m = [regex]::Match($f, '([^/]*Tests)\.cs$')
        if ($m.Success) { [void]$stems.Add($m.Groups[1].Value); $testClasses++ } else { $unmapped = $true }
    }
    $sorted = [string[]]@($stems)
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    if ($sorted.Count -gt $MaxStems) { return (New-ItestResult 'full' '' "more than $MaxStems stems ($($sorted.Count))" $sorted) }
    if ($prod.Count -eq 0 -and $testClasses -eq 0 -and -not $unmapped) { return (New-ItestResult 'none' '' 'no backend code change' @()) }
    $fq = { param($arr) (@($arr | ForEach-Object { "FullyQualifiedName~$_" })) -join '|' }
    if ($sorted.Count -gt 0 -and -not $unmapped) { return (New-ItestResult 'filter' (& $fq $sorted) "$($sorted.Count) stem(s) from changed files" $sorted) }
    $smoke = Read-ItestListFile $SmokeFile
    $all = New-Object System.Collections.Generic.List[string]
    foreach ($x in @($sorted) + @($smoke)) { if (-not $all.Contains($x)) { $all.Add($x) } }
    if ($all.Count -eq 0) { return (New-ItestResult 'full' '' 'no mapping and empty smoke set' $sorted) }
    $reason = 'no mapping, smoke set'
    if ($unmapped) { $reason = 'shared test infrastructure changed, smoke set' }
    return (New-ItestResult 'filter' (& $fq @($all)) $reason $sorted $true)
}
