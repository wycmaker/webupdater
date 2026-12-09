# One check engine for dotnet stacks (delivered as .aia/verify-dotnet.ps1). PS 5.1 + 7, no node needed (node only wraps the heavy slot).
# Usage: verify-dotnet.ps1 <staged|push|ci|full|fix|docs-only|itest-filter|list> [-Only a,b] [-Skip a,b] [-Base ref] [-Json]
#        [-WaitSec N] [-Worktree p] [-Project p] [-DryRun] [-List] [-Report] [-All] [-ConfigFile f] [-Files a,b] [-AllowMainCheckout] [-Help]
# Exit: 0 ok, 1 step failed, 2 usage/config/precondition, 75 no heavy slot. -Json: last stdout line
# {"tool":"check","mode","base","docsOnly","steps":[{name,ok,ms,skipped}],"exit"}; human text goes to stderr.
param(
    [Parameter(Position = 0)][string]$Mode,
    [string[]]$Only,
    [string[]]$Skip,
    [string]$Base,
    [switch]$Json,
    [int]$WaitSec = -1,
    [string]$Worktree,
    [string]$Project,
    [switch]$DryRun,
    [switch]$List,
    [switch]$Report,
    [switch]$All,
    [string]$ConfigFile,
    [string[]]$Files,
    [switch]$AllowMainCheckout,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }
$libDir = Join-Path $PSScriptRoot 'lib'
. (Join-Path $libDir 'Common.ps1')
. (Join-Path $libDir 'Config.ps1')
. (Join-Path $libDir 'Suppressions.ps1')
. (Join-Path $libDir 'DotnetSteps.ps1')
foreach ($opt in @('DocComments.ps1', 'Itest.ps1')) {
    $f = Join-Path $libDir $opt
    if (Test-Path -LiteralPath $f -PathType Leaf) { . $f }
}

$usage = 'usage: verify-dotnet.ps1 <staged|push|ci|full|fix|docs-only|itest-filter|list> [-Only a,b] [-Skip a,b] [-Base ref] [-Json] [-WaitSec N] [-Worktree p] [-Project p] [-DryRun] [-List] [-Report] [-All] [-ConfigFile f] [-Files a,b] [-AllowMainCheckout] [-Help]'
if ($Help) { Write-Output $usage; exit 0 }
$validModes = @('staged', 'push', 'ci', 'full', 'fix', 'docs-only', 'itest-filter', 'list')
if (-not $Mode -or $validModes -cnotcontains $Mode) { [Console]::Error.WriteLine($usage); exit 2 }

function Split-Names([string[]]$v) {
    $o = @()
    foreach ($x in @($v)) { if ($x) { $o += @($x -split ',' | Where-Object { $_ }) } }
    return , @($o)
}
$OnlyNames = Split-Names $Only
$SkipNames = Split-Names $Skip
$isCi = [bool]$env:CI

# ---- root + config ----
$startDir = (Get-Location).Path
if ($Worktree) { $startDir = $Worktree } elseif ($Project) { $startDir = $Project }
if (-not (Test-Path -LiteralPath $startDir -PathType Container)) { Stop-Tool "directory not found: $startDir" }
$startDir = (Resolve-Path -LiteralPath $startDir).ProviderPath
$top = Invoke-AiaGit $startDir @('rev-parse', '--show-toplevel')
$Root = $startDir
if ($top.Code -eq 0 -and $top.Out.Trim()) { $Root = [IO.Path]::GetFullPath($top.Out.Trim()) }
$isGit = ($top.Code -eq 0)

$cfgPath = $ConfigFile
if (-not $cfgPath) { $cfgPath = Join-Path $Root '.aia/config.json' }
if (-not (Test-Path -LiteralPath $cfgPath -PathType Leaf)) { Stop-Tool "missing $cfgPath" }
try {
    $cfgText = [IO.File]::ReadAllText($cfgPath, (New-Object Text.UTF8Encoding($false))).TrimStart([char]0xFEFF)
    $cfg = $cfgText | ConvertFrom-Json
} catch { Stop-Tool "invalid JSON in ${cfgPath}: $($_.Exception.Message)" }
$problems = Test-AiaConfig $cfg
if ($problems.Count -gt 0) {
    foreach ($p in $problems) { Write-Say "verify-dotnet: config: $($p.rule): $($p.detail)" }
    exit 2
}
$defaults = Get-AiaDefaults

# ---- itest-filter (no steps) ----
if ($Mode -eq 'itest-filter') {
    if (-not (Get-Command Get-ItestFilter -ErrorAction SilentlyContinue)) { Stop-Tool 'itest-filter is not available in this delivery' }
    $itest = Get-AiaProp $cfg 'itest'
    $smoke = 'build/itest-smoke.txt'
    if ($itest -and (Get-AiaProp $itest 'smokeFile')) { $smoke = [string]$itest.smokeFile }
    $paths = @()
    if ($Files) { $paths = Split-Names $Files } else { $in = [Console]::In.ReadToEnd(); $paths = @($in -split "\r?\n" | Where-Object { $_.Trim() }) }
    $maxProd = 150; $maxStems = 40
    if ($itest -and (Get-AiaProp $itest 'maxProd')) { $maxProd = [int]$itest.maxProd }
    if ($itest -and (Get-AiaProp $itest 'maxStems')) { $maxStems = [int]$itest.maxStems }
    $res = Get-ItestFilter -Files $paths -Full:$All -SmokeFile (Join-Path $Root $smoke) -MaxProd $maxProd -MaxStems $maxStems
    Write-Output ($res | ConvertTo-Json -Compress -Depth 5)
    exit 0
}

# ---- --Skip rule ----
if ($SkipNames.Count -gt 0) {
    if ([Console]::IsInputRedirected -or $env:CI -or $env:AIA_HOOK) {
        Stop-Tool '-Skip is only allowed interactively (needs a terminal, CI and AIA_HOOK unset)'
    }
}

# ---- main checkout refusal (ci/full only; CI exempt) ----
$refuse = Get-AiaProp $cfg 'refuseMainCheckout'
if ($null -eq $refuse) { $refuse = ([string]$cfg.stack -eq 'dotnet-app') }
if (($Mode -eq 'ci' -or $Mode -eq 'full') -and $refuse -and -not $isCi -and -not $AllowMainCheckout -and $isGit) {
    $gd = Invoke-AiaGit $Root @('rev-parse', '--path-format=absolute', '--git-dir')
    $cd = Invoke-AiaGit $Root @('rev-parse', '--path-format=absolute', '--git-common-dir')
    if ($gd.Code -eq 0 -and $cd.Code -eq 0 -and ([IO.Path]::GetFullPath($gd.Out.Trim()).TrimEnd('\', '/') -ieq [IO.Path]::GetFullPath($cd.Out.Trim()).TrimEnd('\', '/'))) {
        Stop-Tool 'refusing to run in the main checkout; use a worktree or pass -AllowMainCheckout'
    }
}

# ---- base, changed files, docs-only ----
$effectiveMode = $Mode
if ($Mode -eq 'list') { $effectiveMode = 'push' }
$baseRef = $null
$entries = $null
if ($isGit) {
    if ($effectiveMode -eq 'staged') { $entries = Get-ChangedEntries $Root 'staged' $null }
    else {
        $baseRef = Resolve-AiaBase $Root $Base
        if ($baseRef) { $entries = Get-ChangedEntries $Root $effectiveMode $baseRef }
        else { Write-Say 'verify-dotnet: merge-base origin/main HEAD failed (no base): changed-only steps run in full. Pass -Base <sha>.' }
    }
}
$patterns = @($defaults.docsOnlyPatterns)
$cfgDocs = Get-AiaProp $cfg 'docsOnlyPatterns'
if ($cfgDocs) { $patterns = @($cfgDocs) }
$docsOnly = $false
if ($effectiveMode -ne 'full' -and $null -ne $entries -and $entries.Count -gt 0) {
    $docsOnly = $true
    foreach ($e in $entries) {
        foreach ($pth in @($e.Path, $e.OldPath)) {
            if (-not $pth) { continue }
            $hit = $false
            foreach ($p in $patterns) { if ($pth -cmatch $p) { $hit = $true; break } }
            if (-not $hit) { $docsOnly = $false }
        }
    }
}
if ($Mode -eq 'docs-only') { if ($docsOnly) { exit 0 } else { exit 1 } }

# ---- full-run upgrade for the format scope (config-ish file, delete/rename, > threshold) ----
$fullPatterns = @($defaults.fullRunPatterns)
$cfgFull = Get-AiaProp $cfg 'fullRunPatterns'
if ($cfgFull) { $fullPatterns += @($cfgFull) }
$fullRun = Test-NeedsFullRun $entries $fullPatterns ([int]$defaults.fullRunThreshold)

# ---- step selection ----
$allSteps = Get-AiaEffectiveSteps $cfg
$known = @($allSteps | ForEach-Object { $_.name })
foreach ($n in @($OnlyNames) + @($SkipNames)) { if ($known -cnotcontains $n) { Stop-Tool "unknown step: $n (known: $($known -join ', '))" } }
$selected = New-Object System.Collections.Generic.List[object]
$skippedDocs = New-Object System.Collections.Generic.List[string]
foreach ($s in $allSteps) {
    if ($effectiveMode -eq 'fix') { if (-not ($s.standard -and $s.name -ceq 'format')) { continue } }
    elseif (@($s.modes) -cnotcontains $effectiveMode) { continue }
    if ($OnlyNames.Count -gt 0 -and $OnlyNames -cnotcontains $s.name) { continue }
    if ($SkipNames -ccontains $s.name) { continue }
    if ($docsOnly -and $s.docsSkip) { $skippedDocs.Add($s.name); continue }
    $selected.Add($s)
}
if ($Mode -eq 'list') { foreach ($s in $selected) { Write-Output $s.name }; exit 0 }
if ($docsOnly -and $skippedDocs.Count -gt 0) { Write-Say "verify-dotnet: docs-only change, skipped: $($skippedDocs -join ', ')" }

# ---- execution ----
$heavyRoot = Get-AiaHeavyRoot
$wait = 45
if ($WaitSec -ge 0) { $wait = $WaitSec } elseif ($env:AIA_HEAVY_WAIT_SEC -match '^\d+$') { $wait = [int]$env:AIA_HEAVY_WAIT_SEC }
$repoName = Split-Path -Leaf $Root
$noRestore = $isCi
$buildSelected = (@($selected | ForEach-Object { $_.name }) -ccontains 'build')
$results = New-Object System.Collections.Generic.List[object]
foreach ($n in $skippedDocs) { $results.Add([ordered]@{ name = $n; ok = $true; ms = 0; skipped = $true }) }
$exitCode = 0
$docCfg = Get-AiaProp $cfg 'docComments'
$suppCfg = Get-AiaProp $cfg 'suppressions'
foreach ($step in $selected) {
    if ($step.standard -and $step.name -ceq 'test') {
        $tcfg = Get-AiaProp $cfg 'tests'
        if ($null -ne $tcfg -and (Test-AiaArray $tcfg) -and $tcfg.Count -eq 0) {
            Write-Say 'verify-dotnet: tests is an empty list: test step skipped (explicitly no tests)'
            $results.Add([ordered]@{ name = 'test'; ok = $true; ms = 0; skipped = $true; reason = 'tests: [] (explicitly no tests)' })
            continue
        }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Write-Step "verify step: $($step.name)"
    $ok = $true
    $cmds = $null
    $record = $null
    try {
        if ($step.standard) {
            switch ($step.name) {
                'suppressions' {
                    $allow = 'build/analyzer-exceptions.json'
                    if ($suppCfg -and (Get-AiaProp $suppCfg 'allowlist')) { $allow = [string]$suppCfg.allowlist }
                    $record = 'in-process: suppressions'
                    if (-not $DryRun) {
                        $r = Invoke-SuppressionGuard -Root $Root -AllowlistPath (Join-Path $Root $allow) -List:$List -Report:$Report -SkipExtra @($allow -replace '\\', '/')
                        foreach ($l in $r.Lines) { Write-Output $l }
                        if ($r.Err) { Write-Say $r.Err }
                        if ($r.Code -eq 2) { $exitCode = 2; $ok = $false }
                        elseif ($r.Code -ne 0) { $ok = $false }
                    }
                }
                'doc-comments' {
                    if (-not (Get-Command Invoke-DocCommentsStep -ErrorAction SilentlyContinue)) { throw 'doc-comments step is not available in this delivery' }
                    $record = 'in-process: doc-comments'
                    if (-not $DryRun) {
                        $r = Invoke-DocCommentsStep -Root $Root -Cfg $cfg -Base $baseRef -All:$All -Mode $effectiveMode
                        foreach ($l in $r.Lines) { Write-Output $l }
                        if ($r.Err) { Write-Say $r.Err }
                        if ($r.Code -eq 2) { $exitCode = 2; $ok = $false } elseif ($r.Code -ne 0) { $ok = $false }
                    }
                }
                'format' { $cmds = Get-FormatCommands $cfg $effectiveMode $Root $entries $fullRun }
                'build' { $cmds = Get-BuildCommands $cfg $noRestore }
                'test' {
                    $cmds = Get-TestCommands $cfg $effectiveMode $buildSelected $noRestore
                    if (-not $cmds) { throw "config error: the test step is selected but config.tests has no entry for mode $effectiveMode; nothing would be tested" }
                }
            }
        } else {
            $cmds = @()
            $run = $step.run
            $argvList = @()
            if ((Test-AiaArray $run) -and $run.Count -gt 0 -and (Test-AiaArray $run[0])) { foreach ($c in $run) { $argvList += , $c } } else { $argvList = @(, $run) }
            foreach ($argv in $argvList) { $cmds += (New-AiaCommand ([string]$argv[0]) @($argv | Select-Object -Skip 1) $step.heavy) }
        }
    } catch {
        Stop-Tool $_.Exception.Message
    }
    $cmdLines = @()
    if ($record) { $cmdLines += $record }
    if ($cmds) {
        foreach ($c in @($cmds)) {
            $w = Get-AiaCommandLine $c $heavyRoot $wait $repoName
            $cmdLines += ($w.Cmd + ' ' + ($w.Args -join ' '))
            if ($DryRun) { Write-Say ("> " + $w.Cmd + ' ' + ($w.Args -join ' ')); continue }
            if (-not (Get-Command $c.Cmd -ErrorAction SilentlyContinue)) {
                Write-Say "verify-dotnet: required executable not found on PATH: $($c.Cmd)"
                $exitCode = 2; $ok = $false; break
            }
            $code = Invoke-AiaCommand $c $heavyRoot $wait $repoName $Root
            if ($code -eq 75) {
                Write-Say "verify-dotnet: no heavy slot after ${wait}s (exit 75); retry later or pass -WaitSec N"
                $exitCode = 75; $ok = $false; break
            }
            if ($code -ne 0) { $ok = $false; break }
        }
    }
    $sw.Stop()
    $entry = [ordered]@{ name = $step.name; ok = $ok; ms = [int]$sw.ElapsedMilliseconds; skipped = $false }
    if ($DryRun) { $entry['commands'] = @($cmdLines) }
    $results.Add($entry)
    if ($exitCode -eq 75 -or $exitCode -eq 2) { break }
}
$failed = @($results | Where-Object { -not $_.ok -and -not $_.skipped } | ForEach-Object { $_.name })
if ($exitCode -eq 0 -and $failed.Count -gt 0) { $exitCode = 1 }
if ($Json) {
    $obj = [ordered]@{ tool = 'check'; mode = $effectiveMode; base = $baseRef; docsOnly = $docsOnly; steps = @($results.ToArray()); exit = $exitCode }
    Write-Output ($obj | ConvertTo-Json -Compress -Depth 6)
}
if ($failed.Count -gt 0) { Write-Say "x verify $effectiveMode FAILED: $($failed -join ', ')" } else { Write-Say "ok verify $effectiveMode passed" }
exit $exitCode
