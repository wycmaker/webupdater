# Command builders for the dotnet standard steps format, build, test (verify never mutates; fix writes). PS 5.1 + 7, ASCII only.
# Each builder returns an array of command objects (New-AiaCommand) or $null when nothing has to run.

function Get-CfgStr($cfg, [string]$name) {
    $v = Get-AiaProp $cfg $name
    if ($v -is [string] -and $v.Trim()) { return $v }
    return $null
}

function Get-MsbuildPropArgs($cfg) {
    $p = Get-AiaProp $cfg 'msbuildProps'
    $out = @()
    if ($p) { foreach ($k in $p.PSObject.Properties.Name) { $out += ('-p:' + $k + '=' + $p.$k) } }
    return $out
}

function Get-FormatCommands($cfg, [string]$Mode, [string]$Root, $Entries, [bool]$FullRun = $false) {
    $sln = Get-CfgStr $cfg 'solution'
    if (-not $sln) { $sln = Get-CfgStr $cfg 'project' }
    if (-not $sln) { throw 'config.solution (or project) is required for the format step' }
    if ($Mode -eq 'staged') {
        $mh = Invoke-AiaGit $Root @('rev-parse', '-q', '--verify', 'MERGE_HEAD')
        if ($mh.Code -eq 0 -and $mh.Out.Trim()) { Write-Say 'format: merge commit (MERGE_HEAD present), skipped'; return $null }
    }
    $files = @()
    if ($Mode -ne 'ci' -and $Mode -ne 'full' -and $null -ne $Entries -and -not $FullRun) {
        foreach ($e in $Entries) { if ($e.Status -ne 'D' -and $e.Path -match '\.cs$') { $files += $e.Path } }
        if ($files.Count -eq 0) { return $null }
    }
    if ($Mode -eq 'fix') {
        $a = @('format', $sln)
        if ($files.Count -gt 0) { $a += '--include'; $a += $files }
        return , @(New-AiaCommand 'dotnet' $a $false)
    }
    $a = @('format', 'whitespace', $sln, '--verify-no-changes')
    if ($files.Count -gt 0) { $a += '--include'; $a += $files }
    return , @(New-AiaCommand 'dotnet' $a $false)
}

function Get-BuildCommands($cfg, [bool]$NoRestore) {
    $sln = Get-CfgStr $cfg 'solution'
    if (-not $sln) { $sln = Get-CfgStr $cfg 'project' }
    if (-not $sln) { throw 'config.solution (or project) is required for the build step' }
    $a = @('build', $sln)
    if ((Get-AiaProp $cfg 'warnAsError') -ne $false) { $a += '-warnaserror' }
    $a += (Get-MsbuildPropArgs $cfg)
    if ($NoRestore) {
        $a += '--no-restore'
        # --no-restore needs an assets file: restore the same target first as its own command
        $ra = @('restore', $sln)
        if ((Get-AiaProp $cfg 'warnAsError') -ne $false) { $ra += '-warnaserror' }
        $ra += (Get-MsbuildPropArgs $cfg)
        return , @((New-AiaCommand 'dotnet' $ra $true), (New-AiaCommand 'dotnet' $a $true))
    }
    return , @(New-AiaCommand 'dotnet' $a $true)
}

function Get-TestCommands($cfg, [string]$Mode, [bool]$AfterBuild, [bool]$NoRestore) {
    $tests = Get-AiaProp $cfg 'tests'
    $out = @()
    if ($tests) {
        foreach ($t in $tests) {
            $modes = Get-AiaProp $t 'modes'
            if (-not $modes) { $modes = @('ci', 'full') }
            if (@($modes) -cnotcontains $Mode) { continue }
            $a = @('test', [string]$t.project)
            if ($AfterBuild) { $a += '--no-build' } elseif ($NoRestore) {
                $ra = @('restore', [string]$t.project)
                if ((Get-AiaProp $cfg 'warnAsError') -ne $false) { $ra += '-warnaserror' }
                $ra += (Get-MsbuildPropArgs $cfg)
                $out += (New-AiaCommand 'dotnet' $ra $true)
                $a += '--no-restore'
            }
            $f = Get-AiaProp $t 'filter'
            if ($f) { $a += '--filter'; $a += [string]$f }
            $out += (New-AiaCommand 'dotnet' $a $true)
        }
    }
    if ($out.Count -eq 0) { return $null }
    return , @($out)
}
