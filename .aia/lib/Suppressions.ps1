# Suppression guard (port of build/check-suppressions.ps1; function Invoke-SuppressionGuard). Scans the working tree for analyzer
# suppressions and severity downgrades and compares them with the allowlist (build/analyzer-exceptions.json by default).
# PS 5.1 + 7, no node. Result: { Code 0|1|2; Lines (stdout); Err (stderr) }. Same scan, allowlist, required, -List and -Report semantics.
$script:Utf8 = New-Object Text.UTF8Encoding($false)
$script:Findings = New-Object System.Collections.Generic.List[string]
$script:Infos = New-Object System.Collections.Generic.List[string]
$script:Occ = New-Object System.Collections.Generic.List[object]

$SkipFiles = @(
    'build/check-suppressions.ps1',
    'build/analyzer-exceptions.json',
    'tests/Backend.Core.Tests/Infrastructure/SuppressionGuardTests.cs'
)

$PragmaRx = New-Object Text.RegularExpressions.Regex('^\s*#\s*pragma\s+warning\s+disable\b(.*)$')
$SuppressRx = New-Object Text.RegularExpressions.Regex('(?:Unconditional)?SuppressMessage(?:Attribute)?\b')
$AnalyzerIdRx = New-Object Text.RegularExpressions.Regex('\b((?:CA|SA|IDE)\d{4})\b')
$NullableRx = New-Object Text.RegularExpressions.Regex('^\s*#\s*nullable\s+(?:disable|annotations|enable\s+annotations)\b')
$MsbuildOpenRx = New-Object Text.RegularExpressions.Regex('<(NoWarn|WarningsNotAsErrors|WarningLevel|NuGetAuditSuppress)\b|\b(NoWarn|WarningsNotAsErrors|WarningLevel)\s*=', 'IgnoreCase')
$MsbuildValueRx = New-Object Text.RegularExpressions.Regex('<(Nullable)\b[^>]*>\s*(?:disable|annotations)\b|<(EnableNETAnalyzers|EnforceCodeStyleInBuild|NuGetAudit|RunAnalyzers|RunAnalyzersDuringBuild|TreatWarningsAsErrors)\b[^>]*>\s*(?:false|off|no|!(?:true|on|yes))\b', 'IgnoreCase')
$MsbuildEmptyRx = New-Object Text.RegularExpressions.Regex('<(TreatWarningsAsErrors|EnforceCodeStyleInBuild|Nullable|AnalysisMode)\b[^>]*?(?:/>|>\s*</\1\s*>)', 'IgnoreCase')
$MsbuildAuditRx = New-Object Text.RegularExpressions.Regex('<(NuGetAuditLevel)\b[^>]*>\s*(?:moderate|high|critical)\b|<(NuGetAuditMode)\b[^>]*>\s*direct\b', 'IgnoreCase')
$MsbuildAnalysisModeRx = New-Object Text.RegularExpressions.Regex('<AnalysisMode\b[^>]*>\s*(None|Minimum|Default)\s*<', 'IgnoreCase')
$MsbuildAnalysisLevelRx = New-Object Text.RegularExpressions.Regex('<AnalysisLevel\b[^>]*>[^<]*none', 'IgnoreCase')
$MsbuildTagRx = New-Object Text.RegularExpressions.Regex('<(CodeAnalysisRuleSet|GlobalAnalyzerConfigFiles|EditorConfigFiles)\b', 'IgnoreCase')
$CiCliPrefix = '(?<![\w-])[-/]-?(?:p|property)(?::|\s+)\S*?(?<!\w)'
$CiCliValue = '(?:RunAnalyzers|RunAnalyzersDuringBuild|EnableNETAnalyzers|EnforceCodeStyleInBuild|NuGetAudit|TreatWarningsAsErrors)\s*=\s*["'']?(?:false|off|no|!(?:true|on|yes))\b' +
    '|Nullable\s*=\s*["'']?(?:disable|annotations)\b' +
    '|AnalysisMode\s*=\s*["'']?(?:None|Minimum|Default)\b' +
    '|NuGetAuditLevel\s*=\s*["'']?(?:moderate|high|critical)\b' +
    '|NuGetAuditMode\s*=\s*["'']?direct\b'
$CiPattern = 'NoWarn|[-/]nowarn|/p:WarningLevel|[-/]warnaserror-|WarningsNotAsErrors|' + $CiCliPrefix + '(?:' + $CiCliValue + ')'
$CiRx = New-Object Text.RegularExpressions.Regex($CiPattern, 'IgnoreCase')
$CiAllowFailureRx = New-Object Text.RegularExpressions.Regex('\ballow_failure\s*:')
$CiWhenManualRx = New-Object Text.RegularExpressions.Regex('\bwhen\s*:\s*manual\b', 'IgnoreCase')
$CiOrTrueRx = New-Object Text.RegularExpressions.Regex('^(?=.*\|\|\s*true\b)(?=.*(?:dotnet\s+(?:build|test|format)\b|check-[\w.\-]*\.ps1|semgrep\b)).*$', 'IgnoreCase')
$EditorSevKeyRx = New-Object Text.RegularExpressions.Regex('^((?:dotnet_diagnostic|dotnet_analyzer_diagnostic|dotnet_naming_rule)(?:\.[^=:]*?)?)\.severity\s*[=:]\s*(none|silent|suggestion|hidden|default)\s*$', 'IgnoreCase')
$EditorOptionRx = New-Object Text.RegularExpressions.Regex('^([^=:]+?)\s*=\s*[^:]*:\s*(none|silent|suggestion|hidden)\s*$', 'IgnoreCase')
$EditorCommentRx = New-Object Text.RegularExpressions.Regex('\s[#;].*$')
$RulesetActionRx = New-Object Text.RegularExpressions.Regex('Action\s*=\s*"(None|Hidden|Info)"', 'IgnoreCase')
$RulesetIdRx = New-Object Text.RegularExpressions.Regex('Id\s*=\s*"([^"]+)"', 'IgnoreCase')
$StyleCopFalseRx = New-Object Text.RegularExpressions.Regex('"([^"]+)"\s*:\s*false\b')

function New-OrdinalDictionary {
    return , (New-Object 'System.Collections.Generic.Dictionary[string,object]' -ArgumentList ([StringComparer]::Ordinal))
}

function Get-Prop($o, [string]$name) {
    if ($null -eq $o) { return $null }
    $p = $o.PSObject.Properties[$name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function Test-NonEmptyString($v) {
    return (($v -is [string]) -and ($v.Trim() -ne ''))
}

function Get-RelPath([string]$full) {
    $prefix = $script:RootFull + '\'
    if ($full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return ($full.Substring($prefix.Length) -replace '\\', '/') }
    return $full
}

function Invoke-Git([string[]]$GitArgs) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    $quoted = foreach ($a in $GitArgs) { if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a } }
    $psi.Arguments = ($quoted -join ' ')
    $psi.WorkingDirectory = $script:RootFull
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEnd()
    $null = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return [pscustomobject]@{ Code = $p.ExitCode; Out = $out }
}

function Get-RepoFiles {
    $rels = New-Object System.Collections.Generic.List[string]
    $isRepoRoot = $false
    try {
        $top = Invoke-Git @('rev-parse', '--show-toplevel')
        if ($top.Code -eq 0) {
            $t = [IO.Path]::GetFullPath($top.Out.Trim()).TrimEnd('\', '/')
            $isRepoRoot = ($t -ieq $script:RootFull)
        }
    } catch {
        $isRepoRoot = $false
    }
    if ($isRepoRoot) {
        $ls = Invoke-Git @('-c', 'core.quotepath=off', 'ls-files', '--cached', '--others', '--exclude-standard', '-z')
        if ($ls.Code -ne 0) { throw 'git ls-files failed' }
        foreach ($p in ($ls.Out -split "`0")) {
            if ($p -eq '') { continue }
            if (Test-Path -LiteralPath (Join-Path $script:RootFull ($p -replace '/', '\')) -PathType Leaf) { $rels.Add($p) }
        }
    } else {
        $prefix = $script:RootFull + '\'
        foreach ($f in (Get-ChildItem -LiteralPath $script:RootFull -Recurse -File -Force)) {
            if ($f.FullName -match '[\\/](bin|obj|node_modules|\.git|\.nuget)[\\/]') { continue }
            $rel = $f.FullName.Substring($prefix.Length) -replace '\\', '/'
            $rels.Add($rel)
        }
    }
    $arr = New-Object System.Collections.Generic.List[string]
    foreach ($r in $rels) {
        if ($SkipFiles -ccontains $r) { continue }
        if ($script:SkipExtra -ccontains $r) { continue }
        if ($r.StartsWith('.aia/', [StringComparison]::Ordinal) -and -not $r.StartsWith('.aia/ci/', [StringComparison]::Ordinal)) { continue }
        $arr.Add($r)
    }
    $sorted = [string[]]$arr.ToArray()
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    return , $sorted
}

function Get-FileKind([string]$rel) {
    $leaf = $rel.Substring($rel.LastIndexOf('/') + 1)
    $ext = [IO.Path]::GetExtension($leaf).ToLowerInvariant()
    if ($ext -eq '.cs') { return 'cs' }
    if ($ext -eq '.csproj' -or $ext -eq '.props' -or $ext -eq '.targets') { return 'msbuild' }
    if ($ext -eq '.rsp') { return 'ci' }
    if ($rel -ceq '.gitlab-ci.yml' -or $rel -ceq 'local.yml' -or $rel -like '.aia/ci/*.yml' -or $rel -like '.aia/ci/*.yaml' -or $rel -ceq '.gitlab-ci.yaml' -or $rel -like '.gitlab/*.yml' -or $rel -like '.gitlab/*.yaml' -or $leaf -like 'Dockerfile*') { return 'ci' }
    if ($leaf -ceq '.editorconfig' -or $ext -eq '.globalconfig') { return 'editorconfig' }
    if ($ext -eq '.ruleset') { return 'ruleset' }
    if ($leaf -ceq 'stylecop.json') { return 'stylecop' }
    return ''
}

function Add-Occurrence([string]$category, [string]$file, [int]$line, [string]$rule, [string]$text, [string]$kind) {
    if ($kind -eq 'pragma' -or $kind -eq 'suppressmessage') { $key = "$kind|$file|$rule" }
    else { $key = "config|$file|$text" }
    $script:Occ.Add([pscustomobject]@{ Category = $category; Kind = $kind; File = $file; Line = $line; Rule = $rule; Text = $text; Key = $key })
}

function Get-CsOccurrences([string]$rel, [string[]]$lines) {
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $ln = $lines[$i]
        $n = $i + 1
        $t = $ln.Trim()
        $m = $PragmaRx.Match($ln)
        if ($m.Success) {
            $rest = $m.Groups[1].Value
            $ci = $rest.IndexOf('//')
            if ($ci -ge 0) { $rest = $rest.Substring(0, $ci) }
            $codes = @($rest -split '[,\s]+' | Where-Object { $_ -ne '' })
            if ($codes.Count -eq 0) { $codes = @('*') }
            foreach ($c in $codes) { Add-Occurrence 'pragma' $rel $n $c $t 'pragma' }
            continue
        }
        if ($SuppressRx.IsMatch($ln)) {
            $sm = $SuppressRx.Match($ln)
            $rule = '*'
            $idm = $AnalyzerIdRx.Match($ln.Substring($sm.Index))
            if ($idm.Success) { $rule = $idm.Groups[1].Value }
            Add-Occurrence 'suppressmessage' $rel $n $rule $t 'suppressmessage'
        }
        if ($NullableRx.IsMatch($ln)) { Add-Occurrence 'nullable' $rel $n 'nullable' $t 'config' }
    }
    if ([IO.Path]::GetFileName($rel) -ceq 'GlobalSuppressions.cs') {
        Add-Occurrence 'global-suppressions' $rel 1 'GlobalSuppressions.cs' 'GlobalSuppressions.cs' 'config'
    }
}

function Get-MsbuildOccurrences([string]$rel, [string[]]$lines) {
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $ln = $lines[$i]
        $t = $ln.Trim()
        $n = $i + 1
        $m = $MsbuildOpenRx.Match($ln)
        if ($m.Success) { Add-Occurrence 'msbuild' $rel $n (($m.Groups[1].Value + $m.Groups[2].Value).ToLowerInvariant()) $t 'config' }
        $m = $MsbuildValueRx.Match($ln)
        if ($m.Success) { Add-Occurrence 'msbuild' $rel $n (($m.Groups[1].Value + $m.Groups[2].Value).ToLowerInvariant()) $t 'config' }
        $m = $MsbuildEmptyRx.Match($ln)
        if ($m.Success) { Add-Occurrence 'msbuild' $rel $n ($m.Groups[1].Value.ToLowerInvariant() + '-empty') $t 'config' }
        $m = $MsbuildAuditRx.Match($ln)
        if ($m.Success) { Add-Occurrence 'msbuild' $rel $n (($m.Groups[1].Value + $m.Groups[2].Value).ToLowerInvariant()) $t 'config' }
        if ($MsbuildAnalysisModeRx.IsMatch($ln)) { Add-Occurrence 'msbuild' $rel $n 'analysismode' $t 'config' }
        if ($MsbuildAnalysisLevelRx.IsMatch($ln)) { Add-Occurrence 'msbuild' $rel $n 'analysislevel' $t 'config' }
        $m = $MsbuildTagRx.Match($ln)
        if ($m.Success) { Add-Occurrence 'msbuild' $rel $n $m.Groups[1].Value.ToLowerInvariant() $t 'config' }
    }
}

function Get-CiOccurrences([string]$rel, [string[]]$lines) {
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $ln = $lines[$i]
        $t = $ln.Trim()
        $n = $i + 1
        $m = $CiRx.Match($ln)
        if ($m.Success) { Add-Occurrence 'ci' $rel $n $m.Value.ToLowerInvariant() $t 'config' }
        if ($CiAllowFailureRx.IsMatch($ln)) { Add-Occurrence 'ci' $rel $n 'allow_failure' $t 'config' }
        if ($CiWhenManualRx.IsMatch($ln)) { Add-Occurrence 'ci' $rel $n 'when-manual' $t 'config' }
        if ($CiOrTrueRx.IsMatch($ln)) { Add-Occurrence 'ci' $rel $n '|| true' $t 'config' }
    }
}

function Get-EditorconfigOccurrences([string]$rel, [string[]]$lines) {
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $raw = $lines[$i].Trim()
        if ($raw -eq '' -or $raw.StartsWith('#') -or $raw.StartsWith(';') -or $raw.StartsWith('[')) { continue }
        $core = $EditorCommentRx.Replace($raw, '').Trim()
        $m = $EditorSevKeyRx.Match($core)
        if ($m.Success) {
            $prefix = $m.Groups[1].Value
            $value = $m.Groups[2].Value.ToLowerInvariant()
            if (-not ($value -eq 'default' -and $prefix -imatch '^dotnet_naming_rule')) {
                $rule = $prefix -ireplace '^dotnet_(analyzer_)?diagnostic\.?', ''
                if ($rule -eq '') { $rule = '*' }
                Add-Occurrence 'severity' $rel ($i + 1) $rule $raw 'config'
            }
            continue
        }
        $m = $EditorOptionRx.Match($core)
        if ($m.Success) { Add-Occurrence 'severity' $rel ($i + 1) $m.Groups[1].Value.Trim() $raw 'config' }
    }
}

function Get-RulesetOccurrences([string]$rel, [string[]]$lines) {
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $raw = $lines[$i].Trim()
        if (-not $RulesetActionRx.IsMatch($raw)) { continue }
        $rule = '*'
        $idm = $RulesetIdRx.Match($raw)
        if ($idm.Success) { $rule = $idm.Groups[1].Value }
        Add-Occurrence 'severity' $rel ($i + 1) $rule $raw 'config'
    }
}

function Get-StyleCopOccurrences([string]$rel, [string[]]$lines) {
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $raw = $lines[$i].Trim()
        foreach ($m in $StyleCopFalseRx.Matches($lines[$i])) { Add-Occurrence 'stylecop' $rel ($i + 1) $m.Groups[1].Value $raw 'config' }
    }
}

function Get-AllOccurrences([string[]]$files) {
    foreach ($rel in $files) {
        $kind = Get-FileKind $rel
        if ($kind -eq '') { continue }
        $full = Join-Path $script:RootFull ($rel -replace '/', '\')
        $text = [IO.File]::ReadAllText($full, $script:Utf8)
        $lines = [string[]]@($text -split "\r?\n")
        switch ($kind) {
            'cs' { Get-CsOccurrences $rel $lines }
            'msbuild' { Get-MsbuildOccurrences $rel $lines }
            'ci' { Get-CiOccurrences $rel $lines }
            'editorconfig' { Get-EditorconfigOccurrences $rel $lines }
            'ruleset' { Get-RulesetOccurrences $rel $lines }
            'stylecop' { Get-StyleCopOccurrences $rel $lines }
        }
    }
}

function Get-Count($e) {
    $c = Get-Prop $e 'count'
    if ($null -eq $c) { return 1 }
    if (($c -is [bool]) -or (-not ($c -is [ValueType])) -or ([double]$c -lt 1) -or ([Math]::Floor([double]$c) -ne [double]$c)) {
        throw 'allowlist count must be a positive integer'
    }
    return [int]$c
}

function Read-Allowlist {
    if (-not (Test-Path -LiteralPath $script:AllowPath -PathType Leaf)) { throw "allowlist not found: $script:AllowPath" }
    try {
        $json = [IO.File]::ReadAllText($script:AllowPath, $script:Utf8) | ConvertFrom-Json
    } catch {
        throw "allowlist is not valid JSON: $($_.Exception.Message)"
    }
    $map = New-OrdinalDictionary
    $exc = @()
    if ($json.PSObject.Properties['exceptions'] -and $null -ne $json.exceptions) { $exc = @($json.exceptions) }
    foreach ($e in $exc) {
        $kind = Get-Prop $e 'kind'
        if (-not ($kind -is [string]) -or @('pragma', 'suppressmessage', 'config') -notcontains $kind) { throw "allowlist entry kind invalid: $kind" }
        $file = Get-Prop $e 'file'
        if (-not (Test-NonEmptyString $file)) { throw 'allowlist entry without file' }
        if ($kind -eq 'config') {
            $line = Get-Prop $e 'line'
            if (-not (Test-NonEmptyString $line)) { throw "allowlist config entry without line: $file" }
            $key = "config|$file|$($line.Trim())"
        } else {
            $rule = Get-Prop $e 'rule'
            if (-not (Test-NonEmptyString $rule)) { throw "allowlist $kind entry without rule: $file" }
            $key = "$kind|$file|$rule"
        }
        if ($map.ContainsKey($key)) { throw "allowlist duplicate entry: $key" }
        $temp = Get-Prop $e 'temporary'
        $map[$key] = [pscustomobject]@{ Key = $key; Count = (Get-Count $e); Temporary = ($temp -eq $true) }
    }
    $req = @()
    if ($json.PSObject.Properties['required'] -and $null -ne $json.required) { $req = @($json.required) }
    foreach ($r in $req) {
        if (-not (Test-NonEmptyString (Get-Prop $r 'file'))) { throw 'allowlist required entry without file' }
        if (-not (Test-NonEmptyString (Get-Prop $r 'text'))) { throw 'allowlist required entry without text' }
        [void](Get-Count $r)
    }
    return [pscustomobject]@{ Map = $map; Required = $req }
}

function Add-OccFinding($o, [string]$reason) {
    $script:Findings.Add("$($o.File)($($o.Line)): $($o.Category): ${reason}: $($o.Text)")
}

function Test-Required($req) {
    foreach ($r in $req) {
        $file = Get-Prop $r 'file'
        $text = Get-Prop $r 'text'
        $count = Get-Count $r
        $full = Join-Path $script:RootFull ($file -replace '/', '\')
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            $script:Findings.Add("${file}(0): required: file missing: $text")
            continue
        }
        $content = [IO.File]::ReadAllText($full, $script:Utf8)
        $n = 0
        $idx = 0
        while (($idx = $content.IndexOf($text, $idx, [StringComparison]::Ordinal)) -ge 0) { $n++; $idx += $text.Length }
        if ($n -lt $count) { $script:Findings.Add("${file}(0): required: found $n time(s), need ${count}: $text") }
    }
}

function Test-Allowlist($allow) {
    $groups = New-OrdinalDictionary
    foreach ($o in $script:Occ) {
        if (-not $groups.ContainsKey($o.Key)) { $groups[$o.Key] = New-Object System.Collections.Generic.List[object] }
        $groups[$o.Key].Add($o)
    }
    $keySet = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::Ordinal)
    foreach ($gk in $groups.Keys) { [void]$keySet.Add([string]$gk) }
    foreach ($ak in $allow.Map.Keys) { [void]$keySet.Add([string]$ak) }
    $keyList = New-Object System.Collections.Generic.List[string]
    foreach ($kk in $keySet) { $keyList.Add($kk) }
    $keys = [string[]]$keyList.ToArray()
    [Array]::Sort($keys, [StringComparer]::Ordinal)
    $allowRel = Get-RelPath $script:AllowPath
    foreach ($k in $keys) {
        $occs = @()
        if ($groups.ContainsKey($k)) { $occs = $groups[$k].ToArray() }
        $actual = $occs.Count
        $approved = 0
        $entry = $null
        if ($allow.Map.ContainsKey($k)) { $entry = $allow.Map[$k]; $approved = $entry.Count }
        if ($approved -eq 0) {
            foreach ($o in $occs) { Add-OccFinding $o 'not in allowlist' }
        } elseif ($actual -gt $approved) {
            for ($j = $approved; $j -lt $actual; $j++) { Add-OccFinding $occs[$j] "more than approved count $approved" }
        } elseif ($actual -lt $approved) {
            $script:Findings.Add("${allowRel}(0): stale: approved $approved, found $actual for $k; remove or lower the entry")
        }
        if ($null -ne $entry -and $entry.Temporary -and $actual -gt 0) {
            $script:Infos.Add("info: TEMPORARY exception $k ($actual occurrence(s), not a failure)")
        }
    }
    Test-Required $allow.Required
}

function Get-InventoryJson {
    $groups = New-OrdinalDictionary
    foreach ($o in $script:Occ) {
        if (-not $groups.ContainsKey($o.Key)) { $groups[$o.Key] = New-Object System.Collections.Generic.List[object] }
        $groups[$o.Key].Add($o)
    }
    $keys = [string[]]@($groups.Keys)
    [Array]::Sort($keys, [StringComparer]::Ordinal)
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($k in $keys) {
        $g = $groups[$k].ToArray()
        $o = $g[0]
        if ($o.Kind -eq 'pragma' -or $o.Kind -eq 'suppressmessage') {
            $items.Add([ordered]@{ kind = $o.Kind; file = $o.File; rule = $o.Rule; count = $g.Count })
        } else {
            $items.Add([ordered]@{ kind = 'config'; file = $o.File; line = $o.Text; count = $g.Count })
        }
    }
    $doc = [ordered]@{
        version = 1
        note = 'Generated by check-suppressions.ps1 -List. Review each entry, add reason and approval (user) before it goes into analyzer-exceptions.json.'
        exceptions = $items.ToArray()
        required = @()
    }
    return ($doc | ConvertTo-Json -Depth 6)
}


function New-GuardResult([int]$Code) {
    return [pscustomobject]@{ Code = $Code; Lines = @($script:Lines.ToArray()); Err = $script:ErrText }
}

# Returns { Code (0 ok, 1 findings, 2 tool error); Lines (stdout text); Err (stderr text) }.
# Extra paths relative to Root that are never scanned (e.g. the allowlist file itself) go in -SkipExtra.
function Invoke-SuppressionGuard {
    param(
        [string]$Root,
        [string]$AllowlistPath,
        [switch]$List,
        [switch]$Report,
        [string[]]$SkipExtra = @()
    )
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version 2.0
    $script:Findings = New-Object System.Collections.Generic.List[string]
    $script:Infos = New-Object System.Collections.Generic.List[string]
    $script:Occ = New-Object System.Collections.Generic.List[object]
    $script:Lines = New-Object System.Collections.Generic.List[string]
    $script:ErrText = ''
    $script:SkipExtra = $SkipExtra
    try {
        if ([string]::IsNullOrEmpty($Root)) { $Root = Split-Path -Parent $PSScriptRoot }
        $script:RootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
        if ([string]::IsNullOrEmpty($AllowlistPath)) {
            $script:AllowPath = Join-Path $script:RootFull 'build\analyzer-exceptions.json'
        } else {
            $script:AllowPath = [IO.Path]::GetFullPath($AllowlistPath)
        }
        $files = Get-RepoFiles
        Get-AllOccurrences $files

        if ($List) {
            $script:Lines.Add((Get-InventoryJson))
            return (New-GuardResult 0)
        }

        $allow = Read-Allowlist
        Test-Allowlist $allow

        foreach ($i in $script:Infos) { $script:Lines.Add([string]$i) }
        foreach ($f in $script:Findings) { $script:Lines.Add([string]$f) }
        $summary = "$($files.Count) file(s) scanned, $($script:Occ.Count) occurrence(s)"
        if ($Report) {
            $byCat = @($script:Findings | ForEach-Object { if ($_ -match '^[^:]+\(\d+\): ([^:]+):') { $Matches[1] } } | Group-Object | Sort-Object Name)
            foreach ($g in $byCat) { $script:Lines.Add("REPORT: $($g.Name): $($g.Count)") }
            $script:Lines.Add("REPORT: $($script:Findings.Count) finding(s) ($summary); not failing (-Report)")
            return (New-GuardResult 0)
        }
        if ($script:Findings.Count -gt 0) {
            $script:Lines.Add("FAIL: $($script:Findings.Count) finding(s) ($summary)")
            return (New-GuardResult 1)
        }
        $script:Lines.Add("OK: no findings ($summary)")
        return (New-GuardResult 0)
    } catch {
        $script:ErrText = "check-suppressions: tool error (line $($_.InvocationInfo.ScriptLineNumber), $($_.Exception.GetType().Name)): $($_.Exception.Message)"
        return (New-GuardResult 2)
    }

}
