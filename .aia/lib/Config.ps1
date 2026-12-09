# .aia/config.json validation (PowerShell side of lib/config.mjs; same verdicts, shared case table
# tools/test/fixtures/config-cases.json). PS 5.1 + 7, ASCII only.

function Get-AiaDefaults {
    if (-not $script:AiaDefaults) {
        $raw = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'defaults.json'), (New-Object Text.UTF8Encoding($false)))
        $script:AiaDefaults = $raw.TrimStart([char]0xFEFF) | ConvertFrom-Json
    }
    return $script:AiaDefaults
}

function Get-AiaProp($o, [string]$name) {
    if ($null -eq $o) { return $null }
    $p = $o.PSObject.Properties[$name]
    if ($null -eq $p) { return $null }
    return , $p.Value
}

function Test-AiaObject($v) { return ($v -is [System.Management.Automation.PSCustomObject]) }
function Test-AiaArray($v) { return (($v -is [System.Array]) -and -not ($v -is [string])) }
function Test-AiaStringArray($v) {
    if (-not (Test-AiaArray $v)) { return $false }
    foreach ($x in $v) { if (-not ($x -is [string])) { return $false } }
    return $true
}

function Get-AiaFamily([string]$stack) {
    if ($stack -and $stack.StartsWith('dotnet')) { return 'dotnet' }
    return 'node'
}

# Returns an array of [pscustomobject]@{ rule; detail }.
function Test-AiaConfig($cfg) {
    $d = Get-AiaDefaults
    $out = New-Object System.Collections.Generic.List[object]
    $add = { param($rule, $detail) $out.Add([pscustomobject]@{ rule = $rule; detail = $detail }) }
    if (-not (Test-AiaObject $cfg)) { & $add 'schema' 'config must be an object'; return , @($out.ToArray()) }
    foreach ($k in $cfg.PSObject.Properties.Name) { if (@($d.configKeys) -cnotcontains $k) { & $add 'unknown-key' $k } }
    if ((Get-AiaProp $cfg 'schemaVersion') -ne 1) { & $add 'schema-version' 'schemaVersion must be 1' }
    $stack = Get-AiaProp $cfg 'stack'
    if (-not ($stack -is [string]) -or @($d.stacks) -cnotcontains $stack) { & $add 'stack-enum' 'stack enum' }
    $scope = Get-AiaProp $cfg 'scope'
    if (-not ($scope -is [string]) -or @($d.scopes) -cnotcontains $scope) { & $add 'scope-enum' 'scope enum' }
    $platform = Get-AiaProp $cfg 'platform'
    if ($null -ne $platform -and @($d.platforms) -cnotcontains $platform) { & $add 'platform-enum' 'platform enum' }
    $family = Get-AiaFamily ([string]$stack)
    $std = @($d.stepFamilies.$family)
    $allStd = @($d.stepFamilies.node) + @($d.stepFamilies.dotnet)

    $docs = Get-AiaProp $cfg 'docsOnlyPatterns'
    if ($null -ne $docs) {
        if (-not (Test-AiaStringArray $docs)) { & $add 'docs-pattern' 'docsOnlyPatterns must be string array' }
        else {
            foreach ($p in $docs) {
                $dirDocs = ($p -cmatch '^\^[A-Za-z0-9_.\-/]+/$') -and ($p.Substring(0, $p.Length - 1).Split('/')[-1] -ceq 'docs')
                if (@($d.docsOnlyPatterns) -cnotcontains $p -and -not $dirDocs) { & $add 'docs-pattern' "$p is not allowed" }
            }
        }
    }
    $full = Get-AiaProp $cfg 'fullRunPatterns'
    if ($null -ne $full) {
        if (-not (Test-AiaStringArray $full)) { & $add 'full-pattern' 'fullRunPatterns must be string array' }
        else {
            foreach ($p in $full) {
                if ($p.Length -gt 200) { & $add 'full-pattern' 'pattern longer than 200' }
                try { [void][regex]::new($p) } catch { & $add 'full-pattern' "does not compile: $p" }
            }
        }
    }

    $extra = Get-AiaProp $cfg 'extraSteps'
    $extraNames = @()
    if (Test-AiaArray $extra) { foreach ($s in $extra) { if (Test-AiaObject $s) { $extraNames += [string](Get-AiaProp $s 'name') } } }
    $steps = Get-AiaProp $cfg 'steps'
    if ($null -ne $steps) {
        if (-not (Test-AiaArray $steps)) { & $add 'steps-shape' 'steps must be an array' }
        else {
            $seenSteps = @{}
            foreach ($s in $steps) {
                $n = Get-AiaProp $s 'name'
                if (-not (Test-AiaObject $s) -or -not ($n -is [string])) { & $add 'steps-shape' 'step needs name'; continue }
                if ($std -cnotcontains $n -and $extraNames -cnotcontains $n) { & $add 'step-unknown' $n }
                if ($seenSteps.ContainsKey($n)) { & $add 'step-dup' $n }
                $seenSteps[$n] = $true
                $m = Get-AiaProp $s 'modes'
                if ($null -ne $m -and (-not (Test-AiaStringArray $m) -or @($m | Where-Object { @($d.modes) -cnotcontains $_ }).Count -gt 0)) { & $add 'steps-shape' "${n}: modes" }
            }
        }
    }
    if ($null -ne $extra) {
        if (-not (Test-AiaArray $extra)) { & $add 'steps-shape' 'extraSteps must be an array' }
        else {
            $seen = @{}
            foreach ($s in $extra) {
                $n = Get-AiaProp $s 'name'
                if (-not (Test-AiaObject $s) -or -not ($n -is [string])) { & $add 'steps-shape' 'extra step needs name'; continue }
                if ($allStd -ccontains $n) { & $add 'extra-name' "$n equals a standard step name" }
                if ($seen.ContainsKey($n)) { & $add 'extra-name' "$n duplicated" }
                $seen[$n] = $true
                $run = Get-AiaProp $s 'run'
                $cmds = @()
                if ((Test-AiaArray $run) -and $run.Count -gt 0 -and (Test-AiaArray $run[0])) { foreach ($c in $run) { $cmds += , $c } } else { $cmds = @(, $run) }
                foreach ($argv in $cmds) {
                    if (-not (Test-AiaStringArray $argv) -or $argv.Count -eq 0) { & $add 'extra-run' "${n}: run must be a non-empty array of strings"; continue }
                    $name = ([IO.Path]::GetFileName([string]$argv[0])).ToLowerInvariant() -replace '\.(exe|cmd|bat)$', ''
                    $isWrapper = (@($d.shellWrappers) -contains $name)
                    $prefixes = Get-AiaProp $d.evalPrefixes $name
                    if ($prefixes) {
                        for ($i = 1; $i -lt $argv.Count; $i++) { foreach ($px in @($prefixes)) { if (([string]$argv[$i]).StartsWith($px, [StringComparison]::Ordinal)) { $isWrapper = $true } } }
                    }
                    if (@($d.psHosts) -contains $name) {
                        for ($i = 1; $i -lt $argv.Count; $i++) {
                            $a = [string]$argv[$i]
                            if (-not $a.StartsWith('-')) { $isWrapper = $true; break }   # positional before -File: PS 5.1 runs it as -Command
                            $low = $a.ToLowerInvariant()
                            if (@($d.psAllowedFlags) -notcontains $low) { $isWrapper = $true; break }
                            if ($low -eq '-file') { break }
                        }
                    }
                    $flags = Get-AiaProp $d.evalFlags $name
                    if ($flags) {
                        for ($i = 1; $i -lt $argv.Count; $i++) { if (@($flags) -contains ([string]$argv[$i]).ToLowerInvariant()) { $isWrapper = $true } }
                    }
                    if ($isWrapper) { & $add 'extra-shell' "${n}: shell or eval wrapper not allowed" }
                    $op = $false
                    foreach ($a in $argv) { if (($a -cmatch '^(&&|\|\||;|\||>|>>|<)$') -or $a.Contains('&&') -or $a.Contains('||')) { $op = $true } }
                    if ($op) { & $add 'extra-shell' "${n}: shell operator in argv" }
                    if ($family -eq 'dotnet') {
                        $nm = ([IO.Path]::GetFileName([string]$argv[0])).ToLowerInvariant() -replace '\.exe$', ''
                        if (@($d.dotnetArgv0Allow) -cnotcontains $nm) { & $add 'extra-allowlist' "${n}: argv[0] not allowed" }
                    }
                }
                $m = Get-AiaProp $s 'modes'
                if ($null -ne $m -and (-not (Test-AiaStringArray $m) -or @($m | Where-Object { @($d.modes) -cnotcontains $_ }).Count -gt 0)) { & $add 'steps-shape' "${n}: modes" }
            }
        }
    }
    $exc = Get-AiaProp $cfg 'exceptions'
    if ($null -ne $exc) {
        if (-not (Test-AiaArray $exc)) { & $add 'exception-shape' 'exceptions must be an array' }
        else {
            $names = $std + $extraNames
            foreach ($e in $exc) {
                $reason = Get-AiaProp $e 'reason'
                if (-not (Test-AiaObject $e) -or -not ($reason -is [string]) -or $reason.Trim() -eq '') { & $add 'exception-reason' 'every exception needs a non-empty reason' }
                if (-not (Test-AiaObject $e) -or $names -cnotcontains (Get-AiaProp $e 'step')) { & $add 'exception-step' 'unknown step' }
            }
        }
    }
    $cm = Get-AiaProp $cfg 'commitMsg'
    if ($null -ne $cm -and $cm -cne $d.commitMsgPath) { & $add 'commit-msg-path' "commitMsg must equal $($d.commitMsgPath)" }
    $tests = Get-AiaProp $cfg 'tests'
    if ($null -ne $tests) {
        $bad = -not (Test-AiaArray $tests)
        if (-not $bad) { foreach ($t in $tests) { if (-not (Test-AiaObject $t) -or -not ((Get-AiaProp $t 'project') -is [string])) { $bad = $true } } }
        if ($bad) { & $add 'tests-shape' 'tests entries need project' }
    }
    $dc = Get-AiaProp $cfg 'docComments'
    if ($null -ne $dc) {
        $bad = -not (Test-AiaObject $dc)
        if (-not $bad) {
            $pd = Get-AiaProp $dc 'projectDirs'
            $mode = Get-AiaProp $dc 'mode'
            if ($null -ne $pd -and -not (Test-AiaStringArray $pd)) { $bad = $true }
            if ($null -ne $mode -and @('diff', 'all') -cnotcontains $mode) { $bad = $true }
            $ex = Get-AiaProp $dc 'excludeDirs'
            if ($null -ne $ex -and -not (Test-AiaStringArray $ex)) { $bad = $true }
            $dco = Get-AiaProp $dc 'docsOnly'
            if ($null -ne $dco -and $dco -isnot [bool]) { $bad = $true }
        }
        if ($bad) { & $add 'doc-comments-shape' 'docComments: projectDirs string[], mode diff|all, excludeDirs string[], docsOnly bool' }
    }
    $pk = Get-AiaProp $cfg 'pack'
    if ($null -ne $pk) {
        $badPk = -not (Test-AiaObject $pk)
        if (-not $badPk) {
            $pp = Get-AiaProp $pk 'project'
            $tv = Get-AiaProp $pk 'tokenVariable'
            if (-not ($pp -is [string]) -or $pp.Trim() -eq '') { $badPk = $true }
            if ($null -ne $tv -and (-not ($tv -is [string]) -or $tv -cnotmatch '^[A-Z][A-Z0-9_]*$')) { $badPk = $true }
            foreach ($k in $pk.PSObject.Properties.Name) { if (@('project', 'tokenVariable') -cnotcontains $k) { $badPk = $true } }
        }
        if ($badPk) { & $add 'pack-shape' 'pack: { project: string, tokenVariable?: UPPER_SNAKE variable name }' }
    }
    $wa = Get-AiaProp $cfg 'warnAsError'
    if ($null -ne $wa -and -not ($wa -is [bool])) { & $add 'warnaserror-shape' 'warnAsError must be a boolean' }
    $cs = Get-AiaProp $cfg 'changedScope'
    if ($null -ne $cs -and -not (Test-AiaObject $cs)) { & $add 'scope-shape' 'changedScope must be an object' }
    $nv = Get-AiaProp $cfg 'nodeVersion'
    if ($null -ne $nv -and -not ($nv -is [string])) { & $add 'node-version' 'nodeVersion must be a string' }
    return , @($out.ToArray())
}

# Config with defaults merged: ordered step list [{name; standard; modes; docsSkip; changedOnly; heavy; run}].
function Get-AiaEffectiveSteps($cfg) {
    $d = Get-AiaDefaults
    $family = Get-AiaFamily ([string](Get-AiaProp $cfg 'stack'))
    $wanted = @()
    $steps = Get-AiaProp $cfg 'steps'
    if ($null -ne $steps) { foreach ($s in $steps) { $wanted += [string]$s.name } }
    elseif ($family -eq 'dotnet') { $wanted = @($d.stepFamilies.dotnet) } else { $wanted = @('format', 'lint', 'type-check') }
    $extra = @{}
    $extraCfg = Get-AiaProp $cfg 'extraSteps'
    if ($null -ne $extraCfg) { foreach ($x in $extraCfg) { $extra[[string]$x.name] = $x } }
    $result = New-Object System.Collections.Generic.List[object]
    $stepOverrides = @{}
    if ($null -ne $steps) { foreach ($s in $steps) { $stepOverrides[[string]$s.name] = $s } }
    $make = {
        param($name, $x)
        $def = Get-AiaProp $d.stepDefaults $(if ($x) { 'extra' } else { $name })
        $ov = $stepOverrides[$name]
        $pick = { param($key, $fallback) $v = Get-AiaProp $ov $key; if ($null -eq $v) { $v = Get-AiaProp $x $key }; if ($null -eq $v) { $v = Get-AiaProp $def $key }; if ($null -eq $v) { $v = $fallback }; $v }
        [pscustomobject]@{
            name = $name; standard = (-not $x)
            modes = @(& $pick 'modes' @('push', 'ci', 'full'))
            docsSkip = [bool](& $pick 'docsSkip' $true)
            changedOnly = [bool](& $pick 'changedOnly' $false)
            heavy = [bool](& $pick 'heavy' $false)
            run = $(if ($x) { Get-AiaProp $x 'run' } else { $null })
        }
    }
    foreach ($n in $wanted) {
        $result.Add((& $make $n $extra[$n]))
        $extra.Remove($n)
    }
    foreach ($n in @($extra.Keys)) { $result.Add((& $make $n $extra[$n])) }
    return , @($result.ToArray())
}
